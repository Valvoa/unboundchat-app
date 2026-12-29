// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/async/bounded.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/config/supabase_providers.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../services/sync/sync_providers.dart';
import '../../../services/hermes/hermes_relay_providers.dart';
import '../../e2e/data/e2e_pairing_provider.dart';
import '../../../services/e2e/e2e_binding_removal_provider.dart';
import 'account_provisioning_store.dart';
import '../../../services/byoc/digital_ocean_client.dart';
import '../../../services/byoc/byoc_models.dart';
import '../../../services/byoc/boot_pairing_coordinator.dart';
import '../../../services/byoc/boot_admission_providers.dart';
import '../../../services/byoc/cloud_init_renderer.dart';
import '../../../services/byoc/boot_pairing_log.dart';
import '../../../services/byoc/hetzner_cloud_client.dart';
import '../../../services/byoc/provisioning_state.dart';
import '../../../services/storage/secure_storage_provider.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../domain/byoc_setup.dart';
import 'byoc_release_pins.dart';
import 'byoc_setup_controller.dart';
import 'secure_byoc_token_store.dart';
import 'model_access_evidence_provider.dart';
import '../../e2e/data/agent_credentials_provider.dart';

/// Tests can supply representative pins without enabling a production release.
final byocReleasePinsProvider = Provider<ByocReleasePins?>(
  (ref) => ByocReleasePins.current,
);

/// Observe the release gate even while setup's partition bindings are unbuilt.
final byocEntryPinsProvider = Provider<ByocReleasePins?>((ref) {
  final pins = ref.watch(byocReleasePinsProvider);
  final identity = ref.watch(localDataIdentityProvider);
  final access = ref.watch(localDataPartitionAccessProvider);
  final origin = ref.watch(hermesRelayBaseUriProvider);
  final guestAdmissionEnabled = ref.watch(guestAdmissionEnabledProvider);
  final admissionReady =
      identity.isAuthenticated ||
      guestAdmissionEnabled &&
          ref.watch(bootAdmissionKeyAvailableProvider).asData?.value == true;
  final available =
      pins != null &&
      admissionReady &&
      access == LocalDataPartitionAccess.ready &&
      origin != null;
  AppLogger.instance.event(
    LogEvents.apiHermesPathObserved,
    fields: {
      'operation': LogValue.token('byoc_entry_visibility'),
      'state': LogValue.token(available ? 'shown' : 'hidden'),
      'pinsPresent': LogValue.flag(pins != null),
      'partitionReady': LogValue.flag(access == LocalDataPartitionAccess.ready),
      'accountPresent': LogValue.flag(identity.isAuthenticated),
      'guestAdmissionEnabled': LogValue.flag(guestAdmissionEnabled),
      'admissionKeyReady': LogValue.flag(admissionReady),
      'mailboxConfigured': LogValue.flag(origin != null),
    },
  );
  return available ? pins : null;
});

/// Account host inputs that must come from trusted storage and device pairing.
/// Keep the journal lease until the controller's [ByocSetupController.settled]
/// future completes, including during account replacement or sign-out.
class ByocSetupBindings {
  const ByocSetupBindings({
    required this.store,
    required this.reachability,
    required this.bootstrap,
    this.onRetire,
  });
  factory ByocSetupBindings.bootPairing({
    required ProvisioningStore store,
    required BootPairingCoordinator coordinator,
    required CloudInitParameters release,
    required String mailboxUrl,
    void Function()? onRetire,
  }) => ByocSetupBindings(
    store: store,
    reachability: coordinator,
    onRetire: onRetire,
    bootstrap: (plan, limit) =>
        coordinator.bootstrap(plan, release, mailboxUrl, limit),
  );
  final ProvisioningStore store;
  final ConnectorReachability reachability;
  final Future<String> Function(ProvisioningPlan plan, int byteLimit) bootstrap;
  final void Function()? onRetire;
}

/// Fresh bearer access stays on the existing auth refresh path. Tests replace
/// only this port, never production device keys or protected pairing state.
final byocAccountTokenProvider = Provider<Future<String> Function()>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  return () async {
    final auth = ref.read(syncAuthProvider);
    if (!await auth.ensureValidToken()) {
      throw StateError('BYOC account token unavailable');
    }
    if (!ref.mounted ||
        ref.read(localDataIdentityProvider) != identity ||
        ref.read(localDataPartitionAccessProvider) !=
            LocalDataPartitionAccess.ready) {
      throw StateError('BYOC account owner unavailable');
    }
    final session = ref.read(supabaseClientProvider).auth.currentSession;
    if (session == null || session.user.id != identity.userId) {
      throw StateError('BYOC account token unavailable');
    }
    return session.accessToken;
  };
});

/// One retained setup owner per ready local partition. Keys and completed pairing
/// use the existing E2E authority; route exits never replace the journal owner.
final byocSetupBindingsProvider = Provider<ByocSetupBindings>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  final access = ref.watch(localDataPartitionAccessProvider);
  final pins = ref.watch(byocReleasePinsProvider);
  final guestAdmissionEnabled = ref.watch(guestAdmissionEnabledProvider);
  var active = true;
  ref.onDispose(() => active = false);
  void requireCurrent() {
    if (!active ||
        !ref.mounted ||
        ref.read(localDataIdentityProvider) != identity ||
        ref.read(localDataPartitionAccessProvider) !=
            LocalDataPartitionAccess.ready) {
      throw StateError('BYOC account owner unavailable');
    }
  }

  try {
    requireCurrent();
    if (identity.isGuest && !guestAdmissionEnabled) {
      throw const ByocException(
        ByocFailure.unknown,
        relayError: BootRelayError.guestAdmissionDisabled,
      );
    }
    if (pins == null || access != LocalDataPartitionAccess.ready) {
      throw StateError('BYOC release unavailable');
    }
    final origin = ref.watch(hermesRelayBaseUriProvider);
    if (origin == null) throw StateError('BYOC mailbox unavailable');
    final mailboxUrl = origin.replace(path: '/e2e/v1').toString();
    final accountToken = identity.isAuthenticated
        ? ref.watch(byocAccountTokenProvider)
        : null;
    final admission = identity.isGuest
        ? ref.watch(bootAdmissionProvider)
        : null;
    final mailbox = ref.watch(bootMailboxFactoryProvider)(() async {
      requireCurrent();
      if (identity.isGuest) return null;
      final token = await accountToken!();
      requireCurrent();
      return token;
    }, admission);
    final coordinator = ref.watch(e2eByocCoordinatorProvider(mailbox.request));
    ref.onDispose(() {
      coordinator.cancelPendingWait();
      mailbox.retire();
    });
    return ByocSetupBindings.bootPairing(
      store: AccountProvisioningStore(
        identity: identity,
        requireCurrent: requireCurrent,
      ),
      coordinator: coordinator,
      release: CloudInitParameters(
        connectorVersion: pins.connectorVersion,
        connectorSha256: pins.connectorSha256,
        hermesCommit: pins.hermesCommit,
        profileName: 'default',
      ),
      mailboxUrl: mailboxUrl,
      onRetire: mailbox.retire,
    );
  } on Object catch (error) {
    bootPairingLog('byoc_bindings', 'failed', error: error);
    rethrow;
  }
});

/// Outlives dependency disposal so partition cleanup can still join late writes.
final byocSetupRetirementProvider = Provider<ByocSetupRetirement>(
  (_) => ByocSetupRetirement(),
);

class ByocSetupRetirement {
  final _owners = <ByocSetupController>{};
  bool _closed = false;

  void retain(ByocSetupController controller) {
    _owners.add(controller);
    if (_closed) controller.retire();
  }

  Future<void> release(ByocSetupController controller) async {
    controller.dispose();
    await controller.settled;
    _owners.remove(controller);
  }

  Future<void> quiesce() async {
    _closed = true;
    final watch = Stopwatch()..start();
    final owners = _owners.toList();
    bootPairingLog('byoc_retire', 'started', count: owners.length);
    for (final controller in owners) {
      controller.retire();
    }
    try {
      // A deadline stops cleanup, not the native write. Retain every owner so
      // an explicit retry still joins the original write before any erasure.
      await bounded(
        Future.wait(owners.map((controller) => controller.settled)),
        within: const Duration(seconds: 30),
        onTimeout: LogEvents.apiHermesConnectTimedOut,
        fields: {
          'operation': LogValue.token('byoc_retire'),
          'state': LogValue.token('timed_out'),
          'count': LogValue.count(owners.length),
          'retryable': LogValue.flag(true),
          'errorCode': LogValue.errorCode(AppErrorCode.byocUnknown),
        },
      );
    } on TimeoutException {
      throw const ByocException(ByocFailure.unknown, timedOut: true);
    }
    bootPairingLog(
      'byoc_retire',
      'ok',
      count: owners.length,
      elapsed: watch.elapsed,
    );
  }
}

/// A retained owner lets route exit and re-entry join the same operation.
final byocSetupControllerProvider = Provider<ByocSetupController>((ref) {
  final retirement = ref.watch(byocSetupRetirementProvider);
  final bindings = ref.watch(byocSetupBindingsProvider);
  final storage = ref.watch(secureStorageProvider);
  final hetzner = HetznerCloudClient();
  final ocean = DigitalOceanClient();
  final bindingRemoval = ref.watch(e2eBindingRemovalProvider);
  final controller = ByocSetupController(
    store: bindings.store,
    removeEncryptedBinding: (binding) async {
      await bindingRemoval.removeHostedBinding(binding);
    },
    clients: {CloudChoice.hetzner: hetzner, CloudChoice.digitalOcean: ocean},
    tokens: SecureByocTokenStore(storage),
    modelStore: ref.watch(modelAccessEvidenceStoreProvider),
    onModelEvidenceChanged: (gatewayId) =>
        ref.invalidate(modelAccessEvidenceProvider(gatewayId)),
    credentialsForGateway: (id) {
      ref.listen(agentCredentialsClientProvider(id), (previous, next) {});
      return ref.read(agentCredentialsClientProvider(id));
    },
    reachability: bindings.reachability,
    bootstrap: bindings.bootstrap,
    onRetire: bindings.onRetire,
  );
  retirement.retain(controller);
  ref.onDispose(() {
    unawaited(
      retirement.release(controller).then((_) {
        hetzner.close();
        ocean.close();
      }),
    );
  });
  return controller;
});
