// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../../core/async/bounded.dart';
import '../../../core/config/interaction_budgets.dart';
import '../../../services/byoc/byoc_models.dart';
import '../../../services/byoc/boot_admission.dart';
import '../../../services/storage/secure_storage_service.dart'
    show SecureStorageException;
import '../../../services/byoc/boot_pairing_log.dart';
import '../../../services/byoc/provisioning_orchestrator.dart';
import '../../../services/byoc/provisioning_state.dart';
import '../domain/byoc_setup.dart';
import '../domain/model_access_choice.dart';
import '../../e2e/data/agent_credentials_provider.dart';
import 'model_access_delivery.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';

/// Account-scoped owner retained across route exits and app lifecycle changes.
/// The host must retire it on account replacement, alongside the journal lease.
class ByocSetupController extends ChangeNotifier {
  ByocSetupController({
    required ProvisioningStore store,
    required this.clients,
    required this.tokens,
    required this.reachability,
    required this.bootstrap,
    this.onRetire,
    this.removeEncryptedBinding,
    this.modelStore,
    this.credentialsForGateway,
    this.onModelEvidenceChanged,
  }) : _store = store;

  final ProvisioningStore _store;
  final Map<CloudChoice, CloudProviderClient> clients;
  final ByocTokenStore tokens;
  final ConnectorReachability reachability;
  final void Function()? onRetire;
  final Future<void> Function(String binding)? removeEncryptedBinding;
  final ByocModelAccessStore? modelStore;
  final HermesAgentCredentialsClient Function(String)? credentialsForGateway;
  final void Function(String gatewayId)? onModelEvidenceChanged;
  ModelAccessChoice? modelChoice;
  ModelAccessDelivery? modelDelivery;
  String _pendingModelKey = '';
  String? get operationId => _saved?.plan.operationId;

  Future<void> selectModelAccess({
    required ModelAccessKind kind,
    required String providerId,
    String key = '',
    String? modelId,
  }) => _run('byoc_model_choice', () async {
    if ((stage != SetupStage.model &&
            !(needsModelAccess && modelDelivery?.failure != null)) ||
        (providerId == 'openrouter' && modelId == null) ||
        ((kind == ModelAccessKind.openRouterKey ||
                kind == ModelAccessKind.apiKey) &&
            key.trim().isEmpty)) {
      return;
    }
    validateAgentCredentialsRequest({
      'command': 'set_default',
      'provider': providerId,
      'model': ?modelId,
    });
    await modelDelivery?.cancel();
    if (_disposed) return;
    _clearModelOutcome();
    final choice = ModelAccessChoice(
      keyVersion: needsModelAccess ? newAgentCredentialsRequestId() : null,
      kind: kind,
      provider: providerId,
      modelId: modelId,
      verifyRequestId: newAgentCredentialsRequestId(),
      requestId: newAgentCredentialsRequestId(),
      defaultRequestId: newAgentCredentialsRequestId(),
    );
    _pendingModelKey = key.trim();
    if (needsModelAccess) {
      final id = operationId!;
      // Publish only after this choice's exact key version has settled. Keep
      // the old version for reconciliation if either acknowledgement is lost.
      await modelStore!.saveKey(
        id,
        _pendingModelKey,
        version: choice.keyVersion,
      );
      try {
        await modelStore!.save(id, choice);
      } on Object {
        // A lost acknowledgement may have published the new pointer. Resume
        // only the durable choice; _guard reports the original storage error.
        modelChoice = await modelStore!.read(id);
        rethrow;
      }
      modelChoice = choice;
      _pendingModelKey = '';
      stage = SetupStage.create;
      await _deliverModel();
    } else {
      modelChoice = choice;
      stage = SetupStage.plan;
    }
  });

  Future<void> _deliverModel() async {
    // Boot can settle after retirement has already disposed the controller.
    // No new credential owner may start after the account's quiesce fence.
    if (_disposed) {
      bootPairingLog(
        'byoc_model_delivery',
        'cancelled',
        operationId: operationId,
      );
      return;
    }
    final choice = modelChoice;
    final id = operationId;
    if (needsModelAccess && (choice == null || choice.needsModel)) {
      stage = SetupStage.model;
      bootPairingLog('byoc_model_access', 'needed', operationId: id);
      _publish();
      return;
    }
    if (needsModelAccess &&
        choice?.delivered == true &&
        const {
          ModelAccessState.verified,
          ModelAccessState.savedRestartFailed,
          ModelAccessState.savedUnverified,
        }.contains(choice?.deliveryState)) {
      stage = SetupStage.done;
      bootPairingLog(
        'byoc_model_restored',
        choice!.deliveryState.name,
        problem: choice.verificationReasonToken,
        operationId: id,
      );
      _publish();
      return;
    }
    if (deleting ||
        !needsModelAccess ||
        choice == null ||
        id == null ||
        (choice.delivered &&
            const {
              ModelAccessState.verified,
              ModelAccessState.savedRestartFailed,
              ModelAccessState.savedUnverified,
            }.contains(choice.deliveryState))) {
      return;
    }
    final clientFor = credentialsForGateway;
    final storage = modelStore;
    if (clientFor == null || storage == null) {
      throw StateError('Model access bindings unavailable');
    }
    modelDelivery ??= ModelAccessDelivery(
      client: clientFor('gw-byoc-$id'),
      choice: choice,
      readKey: () => storage.readKey(id, version: choice.keyVersion),
      onProgress: (state) async {
        final progress = modelChoice!.progress(state);
        await storage.save(id, progress);
        modelChoice = progress;
      },
      onVerifyRequestId: (requestId) async {
        modelChoice = modelChoice!.withVerifyRequestId(requestId);
        await storage.save(id, modelChoice!);
      },
      onNewCode: (requestId) async {
        modelChoice = modelChoice!.withRequestId(requestId);
        await storage.save(id, modelChoice!);
      },
      onOutcome: (state, reason) async {
        final completed = modelChoice!.complete(
          state: state,
          reason: reason?.wire,
          effectiveProvider: modelDelivery?.verification?.provider,
          effectiveModel: modelDelivery?.verification?.model,
          revision: modelDelivery?.verification?.credentialRevision,
        );
        await storage.save(id, completed);
        modelChoice = completed;
        onModelEvidenceChanged?.call('gw-byoc-$id');
      },
      onDelivered: () async {
        await storage.deleteKey(id);
      },
    )..addListener(_modelChanged);
    await modelDelivery!.settled;
    if (_disposed) return;
    await modelDelivery!.deliver(
      newCode:
          modelDelivery!.expired ||
          modelDelivery!.failure == AgentCredentialsFailure.oauthFailed,
    );
    _modelChanged();
  }

  void _modelChanged() {
    if (modelDelivery?.connected == true) {
      stage = SetupStage.done;
    }
    if (modelDelivery?.connected != true &&
        (modelDelivery?.failure == AgentCredentialsFailure.keyRejected ||
            modelDelivery?.failure == AgentCredentialsFailure.keyMissing ||
            modelDelivery?.failure == AgentCredentialsFailure.modelRequired)) {
      stage = SetupStage.model;
    }
    _publish();
  }

  /// Must render a fresh, trusted release and device-bound pairing envelope.
  final Future<String> Function(ProvisioningPlan plan, int byteLimit) bootstrap;

  SetupStage stage = SetupStage.loading;
  SetupProgress progress = SetupProgress.creating;
  SetupProblem? failure;
  SetupBootstrapFailure? bootstrapFailure;
  final _creationClock = Stopwatch();
  // An unread journal or missing acknowledgement can hide a completed cloud
  // write. Only a loaded pre-write checkpoint proves no setup resources exist.
  bool get resourceCreated =>
      !_journalLoaded ||
      serverId != null ||
      firewallId != null ||
      _saved != null && _saved!.phase != ProvisioningPhase.planned;
  Object? _failureCause;
  CloudChoice provider = CloudChoice.hetzner;
  List<ByocOffer> offers = const [];
  ByocOffer? selected;
  bool busy = false;
  bool needsToken = true;
  bool deleting = false;
  ProvisioningState? _saved;
  bool _journalLoaded = false;
  String _token = '';
  bool _tokenMayBeRemembered = false;
  ({CloudChoice provider, String token})? _rejectedCloudToken;
  bool _disposed = false;
  Future<void>? _active;

  /// The host joins this before releasing the account's journal ownership.
  Future<void> get settled async {
    try {
      await _active;
    } finally {
      // _guard has reported the UI result; erasure joins native settlement.
      await modelDelivery?.storageSettled;
    }
  }

  String get providerName => switch (provider) {
    CloudChoice.hetzner => 'Hetzner',
    CloudChoice.digitalOcean => 'DigitalOcean',
  };
  String get tokenUrl => switch (provider) {
    CloudChoice.hetzner => 'https://console.hetzner.cloud/projects',
    CloudChoice.digitalOcean =>
      'https://cloud.digitalocean.com/account/api/tokens',
  };
  String get consoleUrl => switch (provider) {
    CloudChoice.hetzner => 'https://console.hetzner.cloud/projects',
    CloudChoice.digitalOcean => 'https://cloud.digitalocean.com/droplets',
  };
  String? get resource =>
      _saved == null ? null : resourceName(_saved!.plan.operationId);
  String? get serverId => _saved?.serverId;
  String? get firewallId => _saved?.firewallId;
  bool get awaitingConnector =>
      _saved?.phase == ProvisioningPhase.waitingConnector;

  /// Pairing done means the verified binding is pinned. A fresh stock server
  /// still needs a model credential; UI may now offer that separate next step.
  bool get needsModelAccess => _saved?.phase == ProvisioningPhase.done;

  ModelAccessState get modelState =>
      modelDelivery?.state ??
      modelChoice?.deliveryState ??
      ModelAccessState.idle;
  bool get readyWithModelWarning => {
    ModelAccessState.savedRestartFailed,
    ModelAccessState.savedUnverified,
  }.contains(modelState);

  bool get hasSavedPlan => _saved != null;
  bool get canDelete => _saved != null && stage != SetupStage.cancelled;

  SetupStage? _loggedStage;
  SetupProgress? _loggedProgress;
  SetupProblem? _loggedProblem;
  final _lifetime = Stopwatch()..start();

  void _publish() {
    if (_disposed) return;
    final stageChanged = _loggedStage != stage;
    final problemChanged = _loggedProblem != failure;
    if (stageChanged && needsModelAccess) {
      bootPairingLog('byoc_model_access', 'needed');
    }
    if (stageChanged) {
      bootPairingLog('byoc_stage', stage.name, problem: failure?.name);
    }
    if (_loggedProgress != progress && stage == SetupStage.create) {
      bootPairingLog('byoc_progress', progress.name);
    }
    if ((stageChanged || problemChanged) &&
        (failure != null ||
            stage == SetupStage.done ||
            stage == SetupStage.cancelled)) {
      bootPairingLog(
        'byoc_outcome',
        failure == SetupProblem.timedOut
            ? 'timedOut'
            : failure != null
            ? 'failed'
            : stage.name,
        problem: setupProblemToken(failure),
        resourceCreated: resourceCreated,
        error: failure == null ? null : _causeForProblem(failure!),
        elapsed: _lifetime.elapsed,
      );
    }
    _loggedStage = stage;
    _loggedProgress = progress;
    _loggedProblem = failure;
    notifyListeners();
  }

  Future<void> initialize() => _run('byoc_initialize', () async {
    await modelDelivery?.cancel();
    if (_disposed) return;
    _journalLoaded = false;
    _saved = await _store.exclusive(_store.read);
    _journalLoaded = true;
    if (_saved == null) {
      stage = SetupStage.choose;
      return;
    }
    _saved!.validate();
    if (_saved!.phase == ProvisioningPhase.cancelled) {
      // The cancelled journal also retries a local removal interrupted after
      // cloud cleanup. Never release a fresh setup over an orphaned binding.
      await _finishBindingRemoval(_saved!);
      // Keep the durable tombstone until a different operation replaces it.
      // Only confirmed cleanup releases the UI to start a fresh paid setup.
      _clearModelOutcome();
      modelChoice = null;
      _saved = null;
      _token = '';
      _pendingModelKey = '';
      needsToken = true;
      selected = null;
      offers = const [];
      progress = SetupProgress.creating;
      stage = SetupStage.choose;
      bootPairingLog('byoc_setup_reset', 'ok');
      return;
    }
    _clearModelOutcome();
    modelChoice = await modelStore?.read(_saved!.plan.operationId);
    provider = _saved!.plan.provider == ByocProvider.hetzner
        ? CloudChoice.hetzner
        : CloudChoice.digitalOcean;
    _checkpoint(_saved!);
    if (stage == SetupStage.cancelled) return;
    final token = await tokens.read(provider);
    if (_disposed) return;
    if (token != null && token.isNotEmpty) {
      _token = token;
      _tokenMayBeRemembered = true;
      needsToken = false;
    }
    if (needsModelAccess) {
      if (modelChoice?.delivered == true) {
        await modelStore?.deleteKey(_saved!.plan.operationId);
      }
      await _deliverModel();
      return;
    }
    if (!needsToken || awaitingConnector) {
      if ({
        ProvisioningPhase.planned,
        ProvisioningPhase.firewallReady,
      }.contains(_saved!.phase)) {
        offers = List.unmodifiable(await _withSetupToken(_loadCatalog));
      }
      await _continueSaved();
      await _deliverModel();
    }
  });

  void choose(CloudChoice choice) {
    if (_disposed || busy || _saved != null || stage != SetupStage.choose) {
      return;
    }
    provider = choice;
    stage = SetupStage.token;
    failure = null;
    _publish();
  }

  void back() {
    if (_disposed || busy || _saved != null) return;
    if (stage == SetupStage.plan) {
      stage = SetupStage.model;
    } else if (stage == SetupStage.model) {
      stage = SetupStage.token;
    } else {
      _token = '';
      needsToken = true;
      stage = SetupStage.choose;
    }
    failure = null;
    _publish();
  }

  Future<void> validateToken(
    String value, {
    required bool remember,
  }) => _run('byoc_token', () async {
    if (!remember) {
      try {
        // Revoking consent must work even when the pasted token is invalid.
        await tokens.delete(provider);
      } on Object catch (error) {
        bootPairingLog('byoc_token_storage', 'failed', error: error);
        _failureCause = error is SecureStorageException
            ? error
            : SecureStorageException('BYOC token storage failed', cause: error);
        failure = SetupProblem.storage;
        return;
      }
    }
    if (_disposed) return;
    if (value.trim().isEmpty) {
      _failureCause = const ByocException(ByocFailure.invalidToken);
      failure = SetupProblem.invalidToken;
      return;
    }
    final token = value.trim();
    final catalog = await _trackCloudRejection(
      token,
      _loadCatalog,
      mayBeRemembered: remember,
    );
    if (_disposed) return;
    if (catalog.isEmpty) {
      // A typed cause keeps an empty quote apart from an unknown failure
      // in the log; it maps to the same unavailable problem.
      throw const ByocException(ByocFailure.locationUnavailable);
    }
    if (remember) {
      try {
        await tokens.save(provider, token);
      } on Object catch (error) {
        bootPairingLog('byoc_token_storage', 'failed', error: error);
        _failureCause = error is SecureStorageException
            ? error
            : SecureStorageException('BYOC token storage failed', cause: error);
        failure = SetupProblem.storage;
        return;
      }
    }
    if (_disposed) return;
    _token = token;
    _tokenMayBeRemembered = remember;
    needsToken = false;
    offers = List.unmodifiable(catalog);
    if (_saved == null) {
      selected = offers.first;
      stage = SetupStage.model;
    } else {
      await _continueSaved();
      await _deliverModel();
    }
  });

  Future<List<ByocOffer>> _loadCatalog(String token) async {
    final client = clients[provider]!;
    // Sequential calls settle before allowing another operation or cleanup.
    final locations = await client.listLocations(token);
    final types = await client.listServerTypes(token);
    final images = await client.listImages(token);
    final catalog = <ByocOffer>[];
    // Hermes documents one core and 2 GB for browser tools. Only x86 images
    // are supported by the bundled bootstrap; other architectures stay hidden.
    for (final location in locations.where((r) => r.available)) {
      for (final type in types.where(
        (t) =>
            t.available &&
            t.memoryGb >= 2 &&
            t.cores >= 1 &&
            t.architecture == 'x86' &&
            t.locations.contains(location.id),
      )) {
        final compatible = images.where(
          (i) => i.architecture == type.architecture,
        );
        if (compatible.isEmpty) continue;
        for (final price in type.prices.where(
          (p) => p.location == null || p.location == location.id,
        )) {
          final serverMonthly = double.tryParse(price.monthly);
          final ipv4Monthly = double.tryParse(price.monthlyIpv4);
          if (serverMonthly == null ||
              ipv4Monthly == null ||
              !serverMonthly.isFinite ||
              !ipv4Monthly.isFinite ||
              serverMonthly < 0 ||
              ipv4Monthly < 0) {
            continue;
          }
          final monthly = serverMonthly + ipv4Monthly;
          if (!monthly.isFinite || monthly < 0) continue;
          catalog.add(
            ByocOffer(
              region: location.id,
              regionName: location.name,
              size: type.id,
              cores: type.cores,
              memoryGb: type.memoryGb,
              image: compatible.first.id,
              monthly: monthly,
              currency: price.currency,
              sharedCpu: type.sharedCpu,
            ),
          );
        }
      }
    }
    catalog.sort((a, b) {
      final cpu = (a.sharedCpu ? 0 : 1).compareTo(b.sharedCpu ? 0 : 1);
      if (cpu != 0) return cpu;
      final price = a.monthly.compareTo(b.monthly);
      if (price != 0) return price;
      final size = a.size.compareTo(b.size);
      return size != 0 ? size : a.region.compareTo(b.region);
    });
    return catalog;
  }

  void select(ByocOffer offer) {
    if (_disposed || busy || _saved != null || !offers.contains(offer)) return;
    selected = offer;
    _publish();
  }

  Future<void> confirmCreate({required bool confirmed}) => _run(
    'byoc_create',
    () async {
      _creationClock
        ..reset()
        ..start();
      if (!confirmed ||
          stage != SetupStage.plan ||
          selected == null ||
          needsToken ||
          (modelChoice == null && _saved == null)) {
        return;
      }
      var plan = _saved?.plan;
      if (plan == null) {
        final random = Random.secure();
        final id = List.generate(
          32,
          (_) => random.nextInt(16).toRadixString(16),
        ).join();
        plan = ProvisioningPlan(
          operationId: id,
          provider: clients[provider]!.provider,
          location: selected!.region,
          serverType: selected!.size,
          image: selected!.image,
        );
        // Bootstrap validation happens before persisting a new paid operation.
        final data = await bootstrap(plan, clients[provider]!.userDataLimit);
        if (_disposed) {
          await _retireUncreated(plan);
          return;
        }
        final choice = modelChoice;
        final runner = _runner();
        try {
          if (choice != null && modelStore != null) {
            await modelStore!.saveKey(
              id,
              _pendingModelKey,
              version: choice.keyVersion,
            );
            await modelStore!.save(id, choice);
          }
          await runner.plan(plan);
        } on Object catch (error) {
          bootPairingLog('byoc_plan', 'failed', error: error);
          var keepPlan = false;
          try {
            // A failed acknowledgement may still have written the journal.
            // Keep a resumable plan's key; erase only a proven orphan.
            final observed = await _store.exclusive(_store.read);
            if (observed != null) {
              observed.validate();
              keepPlan = observed.plan.operationId == id;
              _checkpoint(observed);
            }
            if (observed?.plan.operationId != id) {
              await modelStore?.deleteKey(id);
            } else {
              _pendingModelKey = '';
            }
          } finally {
            if (!keepPlan) await _retireUncreated(plan);
          }
          rethrow;
        }
        _pendingModelKey = '';
        await _withSetupToken(
          (token) => runner.resume(token: token, userData: data),
        );
      } else {
        final data = await bootstrap(plan, clients[provider]!.userDataLimit);
        if (_disposed) {
          await _retireUncreated(plan);
          return;
        }
        await _withSetupToken(
          (token) => _runner().resume(token: token, userData: data),
        );
      }
      await _deliverModel();
    },
  );

  Future<void> _retireUncreated(ProvisioningPlan plan) async {
    final waiting = reachability;
    if (waiting is RetirableConnectorReachability) {
      await waiting.retire(plan);
    }
  }

  Future<void> resume() => _run('byoc_resume', () async {
    if (needsModelAccess) {
      await _deliverModel();
    } else {
      await _continueSaved();
      await _deliverModel();
    }
  });

  Future<void> _continueSaved() async {
    if (_disposed || _saved == null) return;
    if (_saved!.phase == ProvisioningPhase.cancelled) {
      await _finishBindingRemoval(_saved!);
      return;
    }
    // Once the server is journaled and booted, only protected pairing keys
    // are needed. An unremembered cloud token must not block restart recovery.
    if (needsToken && !awaitingConnector) return;
    if (_saved!.phase == ProvisioningPhase.cancelling) {
      final deleted = await _withSetupToken(
        (token) => _runner().cancel(token: token, confirmed: true),
      );
      await _finishBindingRemoval(deleted);
      return;
    }
    if ({
      ProvisioningPhase.planned,
      ProvisioningPhase.firewallReady,
    }.contains(_saved!.phase)) {
      final matches = offers.where(
        (o) =>
            o.region == _saved!.plan.location &&
            o.size == _saved!.plan.serverType &&
            o.image == _saved!.plan.image,
      );
      if (matches.isEmpty) {
        needsToken = true;
        failure = SetupProblem.unavailable;
      } else {
        selected = matches.first;
        stage = SetupStage.plan;
      }
      return;
    }
    // Recovery of an unknown firewall may still need fresh user-data. The core
    // first reconciles it, and will never repeat the unknown paid request.
    final data = _saved!.phase == ProvisioningPhase.creatingFirewall
        ? await bootstrap(_saved!.plan, clients[provider]!.userDataLimit)
        : null;
    if (_disposed) return;
    await _withSetupToken(
      (token) => _runner().resume(token: token, userData: data),
    );
  }

  /// A replacement credential authorizes this deletion only, never storage.
  Future<void> deleteWithToken(String value, {bool forRetry = false}) async {
    if (_disposed || busy || deleting || !canDelete || !needsToken) return;
    var validated = false;
    try {
      await _run('byoc_delete_token', () async {
        final token = value.trim();
        if (token.isEmpty) {
          throw const ByocException(ByocFailure.invalidToken);
        }
        final client = clients[provider]!;
        // Existing resource access authorizes cleanup independently of the
        // provider's creation catalog. Unknown writes remain core-owned.
        if (serverId case final id?) {
          await client.readServer(token, id);
        } else {
          await client.findFirewall(token, operationId!);
        }
        if (_disposed) return;
        if (forRetry) {
          final catalog = await _loadCatalog(token);
          _requireRetryOffer(catalog);
          offers = List.unmodifiable(catalog);
        }
        _token = token;
        _tokenMayBeRemembered = false;
        needsToken = false;
        validated = true;
      });
      // cancel joins _active; validation must settle before entering it.
      if (validated && !_disposed) await cancel(confirmed: true);
    } finally {
      if (!forRetry || stage != SetupStage.cancelled) {
        _token = '';
        needsToken = true;
      }
      _publish();
    }
  }

  /// A successful deletion returns to a quote; it never starts a paid action.
  Future<void> deleteAndRetry({required bool bigger, String? token}) async {
    if (bootstrapFailure == null || busy || deleting) return;
    final oldPlan = _saved!.plan;
    final oldOffer = selected;
    final oldChoice = modelChoice;
    String? key;
    var prepared = false;
    await _run('byoc_retry_prepare', () async {
      key = await modelStore?.readKey(
        oldPlan.operationId,
        version: modelChoice?.keyVersion,
      );
      // cancel erases the durable credential before cloud cleanup. Keep this
      // route's retry credential in memory even if deletion needs another try.
      _pendingModelKey = key ?? _pendingModelKey;
      if (!needsToken) {
        final catalog = await _withSetupToken(_loadCatalog);
        _requireRetryOffer(catalog);
        offers = List.unmodifiable(catalog);
      }
      prepared = true;
    });
    if (!prepared || _disposed) return;
    if (needsToken) {
      if (token == null) return;
      await deleteWithToken(token, forRetry: true);
    } else {
      await cancel(confirmed: true);
    }
    if (_disposed) return;
    if (stage != SetupStage.cancelled) {
      // Cloud cleanup may finish before local binding removal fails. Keep the
      // retry's model choice even when the cancelled checkpoint cleared it.
      modelChoice ??= oldChoice;
      _publish();
      return;
    }
    _saved = null;
    bootstrapFailure = null;
    if (oldChoice != null) {
      modelChoice = ModelAccessChoice(
        kind: oldChoice.kind,
        provider: oldChoice.provider,
        modelId: oldChoice.modelId,
        requestId: newAgentCredentialsRequestId(),
        defaultRequestId: newAgentCredentialsRequestId(),
        verifyRequestId: newAgentCredentialsRequestId(),
      );
    }
    final sameRegion = offers
        .where((o) => o.region == oldPlan.location)
        .toList();
    final sameSize = sameRegion
        .where((o) => o.size == oldPlan.serverType)
        .firstOrNull;
    selected = sameSize ?? oldOffer;
    if (bigger && selected != null) {
      final larger =
          sameRegion.where((o) => o.memoryGb > selected!.memoryGb).toList()
            ..sort((a, b) {
              final memory = a.memoryGb.compareTo(b.memoryGb);
              return memory != 0 ? memory : a.cores.compareTo(b.cores);
            });
      if (larger.isNotEmpty) selected = larger.first;
    }
    progress = SetupProgress.creating;
    stage = SetupStage.plan;
    failure = null;
    _publish();
  }

  void _requireRetryOffer(List<ByocOffer> catalog) {
    // Do not delete a working billing record before a current quote can honor
    // the specified same-region/size recovery. A stale price is not a quote.
    if (!catalog.any(
      (o) =>
          o.region == _saved!.plan.location &&
          o.size == _saved!.plan.serverType,
    )) {
      throw const ByocException(ByocFailure.locationUnavailable);
    }
  }

  Future<void> cancel({required bool confirmed}) async {
    if (!confirmed || !canDelete || needsToken || deleting || _disposed) return;
    deleting = true;
    _publish();
    try {
      // The original cloud call must settle before asking the core to destroy it.
      final settling = Stopwatch()..start();
      bootPairingLog('byoc_delete_settle', 'started', operationId: operationId);
      try {
        await bounded(
          _settleBeforeDeletion(),
          within: InteractionBudgets.retryAfter,
          onTimeout: LogEvents.apiHermesConnectTimedOut,
          fields: {'operation': LogValue.token('byoc_delete_settle')},
        );
        bootPairingLog(
          'byoc_delete_settle',
          'ok',
          operationId: operationId,
          elapsed: settling.elapsed,
        );
      } on Object catch (error) {
        _failureCause = error;
        failure = error is TimeoutException
            ? SetupProblem.timedOut
            : mapByocProblem(error, resourceCreated: resourceCreated);
        bootPairingLog(
          'byoc_delete',
          error is TimeoutException ? 'timedOut' : 'failed',
          error: error is TimeoutException
              ? const ByocException(ByocFailure.unknown, timedOut: true)
              : error,
          operationId: operationId,
          elapsed: settling.elapsed,
        );
        // Keep the delivery owner: retry and account erasure must still join
        // its native writes, even after this UI deadline refuses deletion.
        return;
      }
      if (_disposed) return;
      _clearModelOutcome();
      await _run('byoc_delete', () async {
        progress = SetupProgress.deleting;
        _publish();
        if (operationId case final id?) await modelStore?.deleteKey(id);
        final deleted = await _withSetupToken(
          (token) => _runner().cancel(token: token, confirmed: true),
        );
        if (deleted.phase == ProvisioningPhase.cancelled) {
          await _finishBindingRemoval(deleted);
        }
      });
    } finally {
      deleting = false;
      _publish();
    }
  }

  Future<void> _settleBeforeDeletion() async {
    await modelDelivery?.cancel();
    await _active;
  }

  Future<void> _finishBindingRemoval(ProvisioningState deleted) async {
    // The cloud tombstone is durable, but deletion is incomplete until relay
    // acknowledgement and local erasure. Preserve the existing retry state.
    stage = SetupStage.create;
    progress = SetupProgress.deleting;
    _publish();
    try {
      await removeEncryptedBinding?.call('gw-byoc-${deleted.plan.operationId}');
    } on TimeoutException {
      throw const ByocException(ByocFailure.unknown, timedOut: true);
    }
    stage = SetupStage.cancelled;
    _publish();
  }

  ProvisioningOrchestrator _runner() => ProvisioningOrchestrator(
    client: clients[provider]!,
    store: _ObservedStore(_store, _checkpoint),
    reachability: reachability,
  );

  Future<T> _withSetupToken<T>(Future<T> Function(String) action) =>
      _trackCloudRejection(
        _token,
        action,
        mayBeRemembered: _tokenMayBeRemembered,
      );

  Future<T> _trackCloudRejection<T>(
    String token,
    Future<T> Function(String) action, {
    required bool mayBeRemembered,
  }) async {
    final choice = provider;
    try {
      return await action(token);
    } on ByocException catch (error) {
      if (mayBeRemembered &&
          token.isNotEmpty &&
          error.failure == ByocFailure.invalidToken &&
          error.httpStatus == 401 &&
          !error.timedOut &&
          !error.fromBootRelay &&
          error.relayError == null) {
        _rejectedCloudToken = (provider: choice, token: token);
      }
      rethrow; // _guard reports the original provider failure.
    }
  }

  void _checkpoint(ProvisioningState state) {
    bootPairingLog('byoc_checkpoint', state.phase.name);
    _saved = state;
    if (state.phase == ProvisioningPhase.cancelled) {
      failure = null;
      _clearModelOutcome();
      modelChoice = null;
    }
    stage = switch (state.phase) {
      ProvisioningPhase.done =>
        modelChoice == null || modelChoice!.needsModel
            ? SetupStage.model
            : modelChoice!.deliveryState == ModelAccessState.verified
            ? SetupStage.done
            : SetupStage.create,
      ProvisioningPhase.cancelled => SetupStage.cancelled,
      _ => SetupStage.create,
    };
    progress = switch (state.phase) {
      ProvisioningPhase.waitingBoot => SetupProgress.booting,
      ProvisioningPhase.waitingConnector => SetupProgress.waiting,
      ProvisioningPhase.cancelling => SetupProgress.deleting,
      ProvisioningPhase.done => SetupProgress.waiting,
      _ => SetupProgress.creating,
    };
    _publish();
  }

  void _clearModelOutcome() {
    modelDelivery?.removeListener(_modelChanged);
    modelDelivery?.dispose();
    modelDelivery = null;
  }

  Future<void> _run(String operationName, Future<void> Function() action) {
    if (_disposed) {
      bootPairingLog(operationName, 'blocked');
      return Future.value();
    }
    if (busy) return Future.value();
    busy = true;
    failure = null;
    _failureCause = null;
    _publish();
    bootPairingLog(operationName, 'started');
    final operation = _guard(operationName, action);
    _active = operation;
    return operation;
  }

  // Only these problems are assigned locally without throwing. Other problems
  // retain their original cause, whose details cannot be recovered from UI state.
  Object _causeForProblem(SetupProblem problem) =>
      _failureCause ??
      switch (problem) {
        SetupProblem.invalidToken => const ByocException(
          ByocFailure.invalidToken,
        ),
        SetupProblem.unavailable => const ByocException(
          ByocFailure.locationUnavailable,
        ),
        SetupProblem.storage => SecureStorageException(
          'BYOC token storage failed',
        ),
        _ => ByocException(
          ByocFailure.unknown,
          timedOut: problem == SetupProblem.timedOut,
        ),
      };

  Future<void> _guard(String operation, Future<void> Function() action) async {
    final watch = Stopwatch()..start();
    try {
      await action();
      final modelFailure = modelDelivery?.failure;
      final modelFailed =
          modelFailure != null && modelDelivery?.warning != true;
      bootPairingLog(
        operation,
        failure == null && !modelFailed ? 'ok' : 'failed',
        error: modelFailed
            ? AgentCredentialsException(modelFailure)
            : failure == null
            ? null
            : _causeForProblem(failure!),
        elapsed: watch.elapsed,
        operationId: operation == 'byoc_delete' ? operationId : null,
        count: operation == 'byoc_delete' && stage == SetupStage.cancelled
            ? (serverId == null ? 0 : 1) + (firewallId == null ? 0 : 1) + 1
            : null,
      );
    } on ByocException catch (error) {
      _failureCause = error;
      bootPairingLog(
        operation,
        error.timedOut ? 'timedOut' : 'failed',
        error: error,
        problem: setupProblemToken(
          mapByocProblem(error, resourceCreated: resourceCreated),
        ),
        resourceCreated: resourceCreated,
        elapsed: watch.elapsed,
      );
      failure = mapByocProblem(error, resourceCreated: resourceCreated);
      if (failure == SetupProblem.invalidToken) {
        _token = '';
        needsToken = true;
        if (_saved == null) stage = SetupStage.token;
        if (_rejectedCloudToken case final rejected? when !_disposed) {
          try {
            final remembered = await tokens.read(rejected.provider);
            if (!_disposed && remembered == rejected.token) {
              await tokens.delete(rejected.provider);
            }
          } on Object catch (error) {
            bootPairingLog('byoc_token_storage', 'failed', error: error);
          }
        }
      }
    } on ByocBootstrapException catch (error) {
      _failureCause = error;
      bootPairingLog(
        operation,
        error.timedOut ? 'timedOut' : 'failed',
        error: error,
        elapsed: watch.elapsed,
      );
      bootstrapFailure = SetupBootstrapFailure(error.stage, error.code);
      failure = SetupProblem.bootstrap;
      bootPairingLog(
        'byoc_bootstrap',
        error.timedOut ? 'timedOut' : 'failed',
        error: error,
        problem: 'bootstrap',
        elapsed: _creationClock.elapsed,
      );
      AppLogger.instance.event(
        error.timedOut
            ? LogEvents.uiByocBootstrapTimedOut
            : LogEvents.uiByocBootstrapFailed,
        fields: {
          'stage': LogValue.token(bootstrapStageToken(bootstrapFailure!.stage)),
          'code': LogValue.token(bootstrapCodeToken(bootstrapFailure!.code)),
          'arrival': LogValue.token('early_report'),
          'elapsedKnown': LogValue.flag(_creationClock.isRunning),
          'elapsedMs': LogValue.elapsed(_creationClock.elapsed),
          'causeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(error.errorCode),
        },
      );
    } on Object catch (error) {
      _failureCause = error;
      bootPairingLog(operation, 'failed', error: error, elapsed: watch.elapsed);
      // The UI receives only a fixed outcome; secrets in exceptions stay here.
      failure = mapByocProblem(error, resourceCreated: resourceCreated);
    } finally {
      _rejectedCloudToken = null;
      // Retain only admitted work. Re-awaiting a completed operation can also
      // pin callers to the event-loop zone that originally owned that future.
      _active = null;
      busy = false;
      _publish();
    }
  }

  /// Close admission synchronously; admitted writes still belong to [settled].
  void retire() {
    if (_disposed) return;
    _disposed = true;
    final waiting = reachability;
    if (waiting is CancellableConnectorReachability) {
      waiting.cancelPendingWait();
    }
    for (final client in clients.values) {
      if (client is RetirableCloudProviderClient) client.retire();
    }
    onRetire?.call();
    _token = '';
    _pendingModelKey = '';
    modelDelivery?.removeListener(_modelChanged);
    modelDelivery?.dispose();
  }

  @override
  void dispose() {
    retire();
    super.dispose();
  }
}

/// Provider quota codes take priority over 403; timeouts remain unknown.
SetupProblem mapByocProblem(Object error, {bool resourceCreated = true}) {
  if (error is BootAdmissionException) {
    return switch (error.failure) {
      BootAdmissionFailure.deviceQuota => SetupProblem.guestQuotaDevice,
      BootAdmissionFailure.networkQuota => SetupProblem.guestQuotaNetwork,
      BootAdmissionFailure.globalQuota => SetupProblem.guestQuotaGlobal,
      _ =>
        resourceCreated
            ? SetupProblem.unknown
            : SetupProblem.stoppedBeforeCreate,
    };
  }
  if (error is SecureStorageException) return SetupProblem.storage;
  if (error is! ByocException) {
    return resourceCreated
        ? SetupProblem.unknown
        : SetupProblem.stoppedBeforeCreate;
  }
  if (error.failure == ByocFailure.agentLimitReached) {
    return SetupProblem.agentLimitReached;
  }
  if (!error.timedOut && error.relayError == BootRelayError.rateLimited) {
    return SetupProblem.rateLimited;
  }
  if (error.fromBootRelay || error.relayError != null) {
    if (!resourceCreated &&
        (error.relayError == BootRelayError.quotaExceeded ||
            error.relayError == BootRelayError.limitExceeded ||
            error.httpStatus == 429)) {
      return SetupProblem.relayLimit;
    }
    if (!resourceCreated &&
        (error.timedOut ||
            error.httpStatus != null && error.httpStatus! >= 500 ||
            error.relayError == BootRelayError.temporarilyUnavailable ||
            error.httpStatus == null)) {
      return SetupProblem.relayUnavailable;
    }
  }
  if (error.timedOut) return SetupProblem.timedOut;
  if (error.httpStatus == 403 && error.failure == ByocFailure.invalidToken) {
    return SetupProblem.permissions;
  }
  return switch (error.failure) {
    ByocFailure.invalidToken => SetupProblem.invalidToken,
    ByocFailure.permissionMissing => SetupProblem.permissions,
    ByocFailure.insufficientQuota => SetupProblem.quota,
    ByocFailure.agentLimitReached => SetupProblem.agentLimitReached,
    ByocFailure.locationUnavailable => SetupProblem.unavailable,
    ByocFailure.rateLimited => SetupProblem.rateLimited,
    ByocFailure.confirmationRequired ||
    ByocFailure.stateConflict => SetupProblem.conflict,
    ByocFailure.unknown =>
      resourceCreated ? SetupProblem.unknown : SetupProblem.stoppedBeforeCreate,
  };
}

class _ObservedStore implements ProvisioningStore {
  _ObservedStore(this.inner, this.changed);
  final ProvisioningStore inner;
  final void Function(ProvisioningState) changed;
  @override
  Future<T> exclusive<T>(Future<T> Function() action) =>
      inner.exclusive(action);
  @override
  Future<ProvisioningState?> read() => inner.read();
  @override
  Future<void> save(ProvisioningState state) async {
    await inner.save(state);
    changed(state);
  }
}
