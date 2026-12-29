// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:drift/drift.dart' show OrderingTerm, TableUpdateQuery, Variable;

import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_event.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/database/database.dart' show HermesGatewayAccount;
import '../../../../core/database/database_provider.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../core/local_data/partition_write_admission.dart';
import '../../../../services/hermes/hermes_relay_providers.dart';
import '../../../../services/hermes/hermes_relay_session.dart';
import '../../../hermes/agent_display_name_provider.dart';
import '../../../hermes/hermes_device_agents.dart';
import '../../../e2e/data/verified_engine_snapshot_diagnostics.dart';
import '../../../e2e/data/e2e_runtime_provider.dart';
import '../../../e2e/data/e2e_gateway_providers.dart';
import '../../../e2e/data/agent_profile_provider.dart';
import '../../../hermes/hermes_conversation_repository.dart';
import '../../../hermes/hermes_messenger_provider.dart';
import '../../../hermes/hermes_conversation_previews.dart';
import '../../../models/data/repositories/model_repository.dart';
import '../../domain/conversation_list_item.dart';
import '../../domain/engine_ref.dart';
import '../conversation_list_projection.dart';
import '../conversation_store_watch.dart';
import 'conversation_unread_reader_provider.dart';
import 'hermes_delete_admission_wait.dart';

final conversationListProjectionProvider = Provider<ConversationListProjection>(
  (ref) => ConversationListProjection(ref.watch(databaseProvider)),
);
final _unreadLocalProvider = StreamProvider.autoDispose(
  (ref) => ref
      .watch(conversationUnreadReaderProvider)
      .watchUnseenLocalConversationIds(),
);
final _unreadHermesProvider = StreamProvider.autoDispose(
  (ref) => ref
      .watch(conversationUnreadReaderProvider)
      .watchUnseenHermesConversationIds(),
);

/// Main, archive and search share content, unread rules and engine labels.
Stream<List<ConversationListItem>> _watchConversationList(
  Ref ref, {
  bool hideEmptyAgentChats = false,
  bool archived = false,
  bool includeArchived = false,
  String? search,
  bool favoritesOnly = false,
  int? folderId,
  int? projectId,
}) {
  final projection = ref.watch(conversationListProjectionProvider);
  final kinds = ref.watch(_conversationKindsProvider).value ?? const <String>{};
  final native = kinds.contains('local')
      ? ref.watch(_unreadLocalProvider).value ?? <int>{}
      : <int>{};
  final hermes = kinds.contains('hermesRelay')
      ? ref.watch(_unreadHermesProvider).value ?? <int>{}
      : <int>{};
  final previews = kinds.contains('hermesRelay')
      ? ref.watch(hermesConversationPreviewsProvider).value ?? <int, String?>{}
      : <int, String?>{};
  final labels = {
    if (kinds.contains('local'))
      for (final m in ref.watch(allModelsProvider))
        '${m.provider.name}:${m.id}': m.name,
  };
  return projection.watch(
    hideEmptyAgentChats: hideEmptyAgentChats,
    archived: archived,
    includeArchived: includeArchived,
    search: search,
    favoritesOnly: favoritesOnly,
    folderId: folderId,
    projectId: projectId,
    unread: {...native, ...hermes},
    modelLabels: labels,
    agentLabels: ref.watch(agentDisplayNamesProvider),
    hermesPreviews: previews,
  );
}

/// Canonical unfiltered saved rows for bookkeeping and headers.
final conversationListItemsProvider =
    StreamProvider.autoDispose<List<ConversationListItem>>(
      (ref) => _watchConversationList(ref, includeArchived: true),
    );

/// Visible lists and their counts opt into hiding agent chats without live messages.
final visibleConversationListItemsProvider =
    StreamProvider.autoDispose<List<ConversationListItem>>(
      (ref) => _watchConversationList(
        ref,
        includeArchived: true,
        hideEmptyAgentChats: true,
      ),
    );
final archivedConversationListItemsProvider =
    StreamProvider.autoDispose<List<ConversationListItem>>(
      (ref) => _watchConversationList(
        ref,
        archived: true,
        hideEmptyAgentChats: true,
      ),
    );
final conversationListSearchProvider = StreamProvider.autoDispose
    .family<List<ConversationListItem>, String>(
      (ref, query) =>
          _watchConversationList(ref, search: query, hideEmptyAgentChats: true),
    );

/// Store filters retain Favorites, folders and native-only Projects.
final class ConversationListFilter {
  const ConversationListFilter({
    this.archived = false,
    this.search,
    this.favoritesOnly = false,
    this.folderId,
    this.projectId,
  });
  final bool archived;
  final String? search;
  final bool favoritesOnly;
  final int? folderId;
  final int? projectId;
  @override
  bool operator ==(Object other) =>
      other is ConversationListFilter &&
      archived == other.archived &&
      search == other.search &&
      favoritesOnly == other.favoritesOnly &&
      folderId == other.folderId &&
      projectId == other.projectId;
  @override
  int get hashCode =>
      Object.hash(archived, search, favoritesOnly, folderId, projectId);
}

final filteredConversationListItemsProvider = StreamProvider.autoDispose
    .family<List<ConversationListItem>, ConversationListFilter>(
      (ref, filter) => _watchConversationList(
        ref,
        hideEmptyAgentChats: true,
        archived: filter.archived,
        search: filter.search,
        favoritesOnly: filter.favoritesOnly,
        folderId: filter.folderId,
        projectId: filter.projectId,
      ),
    );

/// The typed repository aliases the existing messenger's database owner.
final hermesConversationRepositoryProvider =
    Provider<HermesConversationRepository>(
      (ref) =>
          ref.watch(hermesMessengerRepositoryProvider)
              as HermesConversationRepository,
    );

/// Null only while the session is starting; false preserves the legacy UI
/// ports and also means there is no session to negotiate with.
final hermesConversationThreadsNegotiatedProvider = Provider<bool?>((ref) {
  final session = ref.watch(hermesRelaySessionProvider);
  if (!session.hasValue && !session.hasError) return null;
  return session.value?.usesConversationThreads ?? false;
});

final conversationListActionsProvider = Provider<ConversationListActions>(
  (ref) => ConversationListActions(
    ref.watch(conversationListProjectionProvider),
    ref.watch(hermesConversationRepositoryProvider),
    (gatewayId) async {
      final pins = await ref.read(hermesE2eGatewayStoreProvider).gateways();
      if (pins.containsKey(gatewayId)) {
        await (await ref.read(
          hermesE2eRuntimeProvider.future,
        )).flushConversationMutations(gatewayId);
        return;
      }
      if (!ref.mounted || !ref.exists(hermesRelaySessionProvider)) return;
      final state = ref.read(hermesRelaySessionProvider);
      final session = state.isLoading
          ? await ref.read(hermesRelaySessionProvider.future)
          : state.value;
      await session?.flushConversationMutations(gatewayId);
    },
    deleteWriteAdmission: PartitionWriteAdmission(
      identity: ref.watch(localDataIdentityProvider),
      barrier: ref.watch(localDataWorkAdmissionBarrierProvider),
    ),
    canWaitForDeleteAdmission: () {
      if (!ref.mounted || !ref.exists(hermesRelaySessionProvider)) return false;
      final state = ref.read(hermesRelaySessionProvider);
      final session = state.value;
      return state.isLoading ||
          session != null &&
              session.isActive &&
              session.usesConversationThreads;
    },
  ),
);

/// UI operations use local IDs and never expose database rows.
final class ConversationListActions {
  const ConversationListActions(
    this._projection,
    this._hermes,
    this._wake, {
    bool Function()? canWaitForDeleteAdmission,
    PartitionWriteAdmission? deleteWriteAdmission,
    DateTime Function()? now,
  }) : _canWaitForDeleteAdmission = canWaitForDeleteAdmission,
       _deleteWriteAdmission = deleteWriteAdmission,
       _now = now;

  final bool Function()? _canWaitForDeleteAdmission;
  final PartitionWriteAdmission? _deleteWriteAdmission;
  final DateTime Function()? _now;
  final ConversationListProjection _projection;
  final HermesConversationRepository _hermes;
  final Future<void> Function(String) _wake;
  Future<HermesQueuedText> requestAgentModelOverride(
    int localConversationId, {
    required String modelId,
    String? providerId,
  }) => _hermes.queueModelOverride(
    localConversationId,
    modelId: modelId,
    providerId: providerId,
  );

  Future<void> archive(int localConversationId) =>
      _projection.setArchived(localConversationId, archived: true);
  Future<void> unarchive(int localConversationId) =>
      _projection.setArchived(localConversationId, archived: false);
  Future<HermesConversationResult<HermesConversationDraft>>
  createConversationDraft(String gatewayId) =>
      _hermes.createConversationDraft(gatewayId);
  Future<HermesConversationResult<HermesConversationDraft>>
  createConversationWithText(String gatewayId, String text) =>
      _hermes.createConversationWithText(gatewayId, text);
  Future<HermesConversationResult<HermesConversationMutation>> rename(
    int id,
    String title,
  ) async {
    final repository = _hermes;
    final address = repository is HermesMessengerRepository
        ? await repository.conversationMutationAddress(id)
        : (await repository.loadConversationAddress(id)).value;
    final result = await _hermes.renameConversation(id, title: title);
    if (address != null) await _wake(address.gatewayId);
    return _currentMutationResult(result);
  }

  Future<HermesConversationResult<HermesConversationMutation>> delete(
    int id, {
    bool allowAdmissionWait = false,
    bool Function()? ownerIsCurrent,
    Future<void>? ownerCancelled,
    void Function()? onWaiting,
    void Function()? onSubmitting,
  }) async {
    bool current() => ownerIsCurrent?.call() ?? true;
    void requireCurrent() {
      if (!current()) {
        throw const AsyncOperationCancelledException(
          'conversation_owner_changed',
        );
      }
    }

    final repository = _hermes;
    final address = await bounded(
      repository is HermesMessengerRepository
          ? repository.conversationMutationAddress(id)
          : repository
                .loadConversationAddress(id)
                .then((result) => result.value),
      within: InteractionBudgets.storage,
      onTimeout: LogEvents.uiHermesChatActionTimedOut,
    );
    requireCurrent();
    final mutationClock = Stopwatch()..start();
    final now = _now;
    final start = now?.call();
    Duration elapsed() =>
        now == null ? mutationClock.elapsed : now().difference(start!);
    // Network timing can restart after admission, but the fence keeps its
    // original deadline through persistence and dispatch.
    final networkClock = Stopwatch()..start();
    final guarded = repository is HermesGuardedConversationDelete
        ? repository as HermesGuardedConversationDelete
        : null;
    final expected = allowAdmissionWait && address != null && guarded != null
        ? (
            address: address,
            admission: guarded.deleteAdmissions.current(address.gatewayId),
          )
        : null;
    var result = await _persistDelete(
      id,
      expected == null
          ? current
          : () => current() && elapsed() < hermesDeleteAdmissionWaitLimit,
      expected: expected,
    );
    requireCurrent();
    if (result.code == hermesThreadsUnavailable &&
        !result.committedRefusal &&
        address != null &&
        allowAdmissionWait &&
        ownerCancelled != null &&
        guarded != null &&
        _canWaitForDeleteAdmission?.call() == true) {
      onWaiting?.call();
      result = await waitForHermesDeleteAdmission(
        id: id,
        admissions: guarded.deleteAdmissions,
        persistDelete: (id, {required canWrite, expected}) =>
            _saveGuardedDelete(
              guarded,
              id,
              canWrite: canWrite,
              expected: expected,
            ),
        address: address,
        original: result,
        ownerIsCurrent: current,
        ownerCancelled: ownerCancelled,
        onHandoff: networkClock.reset,
        elapsed: elapsed,
      );
    }
    requireCurrent();
    if (address == null ||
        result.outcome == HermesConversationOutcome.accepted ||
        result.outcome == HermesConversationOutcome.rejected) {
      return result;
    }
    onSubmitting?.call();
    final remaining = InteractionBudgets.network - networkClock.elapsed;
    final settled = await bounded(
      _wake(address.gatewayId).then((_) => _currentMutationResult(result)),
      within: remaining > Duration.zero ? remaining : Duration.zero,
      onTimeout: LogEvents.uiHermesChatActionTimedOut,
    );
    requireCurrent();
    return settled;
  }

  Future<HermesConversationResult<HermesConversationMutation>> _persistDelete(
    int id,
    bool Function() current, {
    HermesDeleteExpectation? expected,
  }) async {
    final repository = _hermes;
    final clock = Stopwatch()..start();
    return bounded(
      repository is HermesGuardedConversationDelete
          ? _saveGuardedDelete(
              repository as HermesGuardedConversationDelete,
              id,
              canWrite: () =>
                  clock.elapsed < InteractionBudgets.network && current(),
              expected: expected,
              allowLocalDraft: true,
            )
          : repository.deleteConversation(id),
      within: InteractionBudgets.network,
      onTimeout: LogEvents.uiHermesChatActionTimedOut,
      reportedElsewhere: hermesDeleteFailureReported,
    );
  }

  Future<HermesConversationResult<HermesConversationMutation>>
  _saveGuardedDelete(
    HermesGuardedConversationDelete repository,
    int id, {
    required bool Function() canWrite,
    HermesDeleteExpectation? expected,
    bool allowLocalDraft = false,
  }) {
    Future<HermesConversationResult<HermesConversationMutation>> save() =>
        repository.persistGuardedConversationDelete(
          id,
          canWrite: canWrite,
          expected: expected,
          allowLocalDraft: allowLocalDraft,
        );
    final admission = _deleteWriteAdmission;
    return expected == null || admission == null ? save() : admission.run(save);
  }

  Future<HermesConversationResult<HermesConversationMutation>>
  _currentMutationResult(
    HermesConversationResult<HermesConversationMutation> initial,
  ) async {
    final repository = _hermes;
    final mutation = initial.value;
    if (repository is! HermesMessengerRepository || mutation == null) {
      return initial;
    }
    // The wake may settle before the list ever paints its pending snapshot.
    // Return stored admission truth for this action, never agent execution.
    return await repository.loadConversationMutation(mutation.clientActionId) ??
        initial;
  }
}

final hermesConversationMutationProvider = StreamProvider.autoDispose
    .family<HermesConversationResult<HermesConversationMutation>?, int>(
      (ref, id) => ref
          .watch(hermesConversationRepositoryProvider)
          .watchConversationMutation(id),
    );

/// Labels and availability belong beside engine identity, never inside it.
final class AvailableConversationEngine {
  const AvailableConversationEngine({
    required this.engine,
    required this.label,
    required this.available,
    this.usesE2e = false,
    this.availability = ConversationListAvailability.unknown,
  });
  final EngineRef engine;
  final String label;
  final bool available;
  final bool usesE2e;
  final ConversationListAvailability availability;
}

/// The picker reuses its loading presentation while an encrypted pairing has
/// no authenticated engine identity. BYOK catalog rows remain independent.
final pendingAgentEngineProfilesProvider = Provider<bool>((ref) {
  final bindings = ref.watch(hermesE2eGatewaysProvider).asData?.value;
  final observed = ref.watch(agentProfilesProvider);
  if (observed.error case final error?) {
    AppLogger.instance.event(
      LogEvents.modelEngineCatalogLoadFailed,
      fields: {
        'stage': LogValue.token('verified_identity'),
        'reason': LogValue.token('profile_read_failed'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.agentProfileReadFailed),
      },
    );
    // The main catalog preserves this error for the existing error view.
    return false;
  }
  final profiles = ref.watch(cachedAgentProfilesProvider);
  final count =
      bindings?.keys.where((id) => !profiles.containsKey(id)).length ?? 0;
  if (count > 0) {
    AppLogger.instance.event(
      LogEvents.modelEngineCatalogLoadDegraded,
      fields: {
        'stage': LogValue.token('verified_identity'),
        'reason': LogValue.token('profile_pending'),
        'count': LogValue.count(count),
        'errorRuntimeType': LogValue.errorType(StateError('profile_pending')),
        'errorCode': LogValue.errorCode(
          AppErrorCode.agentEngineSnapshotMissing,
        ),
      },
    );
  }
  return count > 0;
});

final availableConversationEnginesProvider =
    StreamProvider.autoDispose<List<AvailableConversationEngine>>((ref) async* {
      final db = ref.watch(databaseProvider);
      final models = ref.watch(modelsProvider);
      final agents = ref.watch(hermesDeviceAgentsProvider);
      // The marks load first, so a removed agent is never listed for a frame.
      // Their arrival rebuilds this provider.
      if (!agents.marksReady) return;
      final discovered = agents.discovered;
      final names = ref.watch(agentDisplayNamesProvider);
      final profiles = ref.watch(cachedAgentProfilesProvider);
      final store = ref.watch(hermesE2eGatewayStoreProvider);
      final generationId = ++_engineCatalogGenerationSequence;
      var attempt = _EngineCatalogAttempt(generationId);
      var stage = 'binding_registry';
      String? loadingGateway;
      ref.onDispose(() {
        // async* may still be awaiting storage after Riverpod replaces it.
        // Retire diagnostics immediately, without waiting for that old future.
        attempt.finish(
          LogEvents.modelEngineCatalogLoadCancelled,
          fields: {'reason': LogValue.token('superseded')},
        );
      });
      try {
        final bindings = await ref.watch(hermesE2eGatewaysProvider.future);
        if (!ref.mounted) return;

        AgentProfile profile(String id) =>
            profiles[id] ?? AgentProfile.hermesDefaults;
        stage = 'gateway_watch';
        await for (final gateways in (db.select(
          db.hermesGatewayAccounts,
        )..orderBy([(t) => OrderingTerm.asc(t.id)])).watch()) {
          if (!ref.mounted) return;
          // Each later database projection is another load within this provider
          // generation; it must not add a second terminal to the initial attempt.
          if (attempt.finished) attempt = _EngineCatalogAttempt(generationId);
          stage = 'legacy_eligibility';
          Object? retiredError;
          final visible = <String>{};
          for (final id in {
            ...discovered.map((g) => g.gatewayId),
            ...gateways.map((g) => g.gatewayId),
          }) {
            if (!ref.mounted) return;
            if (bindings.containsKey(id)) {
              if (profiles.containsKey(id)) {
                visible.add(id);
              } else {
                AppLogger.instance.event(
                  LogEvents.modelEngineCatalogLoadDegraded,
                  fields: {
                    'stage': LogValue.token('verified_identity'),
                    'gateway': LogValue.ref(LogRef.gateway(id)),
                    'reason': LogValue.token('profile_pending'),
                    'errorRuntimeType': LogValue.errorType(
                      StateError('profile_pending'),
                    ),
                    'errorCode': LogValue.errorCode(
                      AppErrorCode.agentEngineSnapshotMissing,
                    ),
                  },
                );
              }
              continue;
            }
            loadingGateway = id;
            try {
              // Absence alone is not legacy authority: retired encrypted chats
              // and gateways migrated to another binding must remain hidden.
              await store.requireLegacy(id);
              visible.add(id);
            } on FormatException catch (error) {
              if (error.message != 'downgrade_refused') rethrow;
              retiredError = error;
              AppLogger.instance.event(
                LogEvents.apiHermesConnectDegraded,
                fields: {
                  'stage': LogValue.token('legacy_eligibility'),
                  'gateway': LogValue.ref(LogRef.gateway(id)),
                  'reason': LogValue.token('downgrade_refused'),
                  'errorRuntimeType': LogValue.errorType(error),
                  'errorCode': LogValue.errorCode(
                    AppErrorCode.agentSelectionUnavailable,
                  ),
                },
              );
            }
          }
          if (!ref.mounted) return;
          stage = 'projection';
          loadingGateway = null;
          final rows = [
            // A clean install has no recipient rows until catch-up completes.
            // Discovery supplies visibility; first Send still qualifies a session.
            for (final g in discovered.where(
              (remote) =>
                  visible.contains(remote.gatewayId) &&
                  !gateways.any(
                    (saved) => saved.gatewayId == remote.gatewayId,
                  ) &&
                  (bindings.containsKey(remote.gatewayId) ||
                      !agents.removed(remote.gatewayId)),
            ))
              AvailableConversationEngine(
                engine: HermesEngine(
                  gatewayId: g.gatewayId,
                  kind: profile(g.gatewayId).engine,
                ),
                label: names[g.gatewayId] ?? profile(g.gatewayId).label,
                usesE2e: bindings.containsKey(g.gatewayId),
                available: g.connected,
                availability: g.connected
                    ? ConversationListAvailability.available
                    : ConversationListAvailability.unavailable,
              ),
            for (final g in gateways.where(
              (g) => visible.contains(g.gatewayId),
            ))
              if (_savedAgentStatus(
                    g,
                    agents,
                    bindings.containsKey(g.gatewayId),
                  )
                  case final status?)
                AvailableConversationEngine(
                  usesE2e: bindings.containsKey(g.gatewayId),
                  engine: HermesEngine(
                    gatewayId: g.gatewayId,
                    kind: profile(g.gatewayId).engine,
                  ),
                  label:
                      names[g.gatewayId] ??
                      (profiles.containsKey(g.gatewayId)
                          ? profile(g.gatewayId).label
                          : g.displayLabel ?? profile(g.gatewayId).label),
                  availability: status.availability,
                  available: status.available,
                ),
            for (final m in models)
              AvailableConversationEngine(
                engine: ByokEngine(providerId: m.provider.name, modelId: m.id),
                label: m.name,
                available: true,
              ),
          ];
          attempt.finish(
            retiredError == null
                ? LogEvents.modelEngineCatalogLoadOk
                : LogEvents.modelEngineCatalogLoadDegraded,
            fields: {
              'count': LogValue.count(visible.length),
              'encryptedCount': LogValue.count(
                visible.where(bindings.containsKey).length,
              ),
              'legacyCount': LogValue.count(
                visible.where((id) => !bindings.containsKey(id)).length,
              ),
              if (retiredError != null) ...{
                'reason': LogValue.token('downgrade_refused'),
                'errorRuntimeType': LogValue.errorType(retiredError),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.agentSelectionUnavailable,
                ),
              },
            },
          );
          stage = 'gateway_watch';
          yield rows;
        }
      } on Object catch (error) {
        final notReady = error is HermesRuntimeNotReadyException;
        final timedOut = asyncFailureIsTimeout(error);
        final reason = notReady
            ? 'runtime_not_ready'
            : timedOut
            ? 'timeout_unknown'
            : stage == 'legacy_eligibility'
            ? 'route_unavailable'
            : 'load_failed';
        final cause = notReady ? error.cause : error;
        final errorCode = error is LoggableError
            ? error.errorCode
            : timedOut
            ? AppErrorCode.providerTimeout
            : AppErrorCode.agentSelectionUnavailable;
        final fields = {
          if (loadingGateway != null)
            'gateway': LogValue.ref(LogRef.gateway(loadingGateway)),
          'stage': LogValue.token(stage),
          'reason': LogValue.token(reason),
          'errorRuntimeType': LogValue.errorType(cause),
          'errorCode': LogValue.errorCode(errorCode),
        };
        if (!ref.mounted) {
          // onDispose owns the cancelled terminal. Keep late errors observable
          // without a duplicate terminal or an uncaught error in the old zone.
          AppLogger.instance.event(
            LogEvents.apiHermesConnectDegraded,
            fields: {
              'stage': LogValue.token('engine_catalog_superseded'),
              'gateway': LogValue.ref(LogRef.gateway(loadingGateway)),
              'reason': LogValue.token(reason),
              'errorRuntimeType': LogValue.errorType(cause),
              'errorCode': LogValue.errorCode(errorCode),
              'attemptId': LogValue.count(attempt.id),
              'generationId': LogValue.count(generationId),
            },
          );
          return;
        }
        if (attempt.finished) attempt = _EngineCatalogAttempt(generationId);
        attempt.finish(
          notReady || timedOut
              ? LogEvents.modelEngineCatalogLoadDegraded
              : LogEvents.modelEngineCatalogLoadFailed,
          fields: fields,
        );
        rethrow;
      }
    });

/// Menu status of one saved agent row, or null when the shared rule hides it.
/// Encrypted agents keep their own path: the relay list never hides them.
/// Before an applied list a Simple agent is "Unknown" and, as on master,
/// startable from its stored row.
({ConversationListAvailability availability, bool available})?
_savedAgentStatus(
  HermesGatewayAccount g,
  HermesDeviceAgents agents,
  bool usesE2e,
) {
  final ready =
      !g.restoredAwaitingRecipient &&
      g.recoveryState == HermesRecoveryState.normal;
  final connected = agents.discovered
      .where((remote) => remote.gatewayId == g.gatewayId)
      .firstOrNull
      ?.connected;
  if (usesE2e) {
    return (
      availability: switch (connected) {
        true => ConversationListAvailability.available,
        false => ConversationListAvailability.unavailable,
        null => switch (g.availability) {
          HermesGatewayAvailability.available =>
            ConversationListAvailability.available,
          HermesGatewayAvailability.unavailable =>
            ConversationListAvailability.unavailable,
          HermesGatewayAvailability.unknown =>
            ConversationListAvailability.unknown,
        },
      },
      available:
          (connected ??
              g.availability == HermesGatewayAvailability.available) &&
          ready,
    );
  }
  return switch (agents.legacyState(g.gatewayId, g.availability)) {
    HermesDeviceAgentState.hidden => null,
    HermesDeviceAgentState.unknown => (
      availability: ConversationListAvailability.unknown,
      available: g.availability == HermesGatewayAvailability.available && ready,
    ),
    HermesDeviceAgentState.online => (
      availability: ConversationListAvailability.available,
      available: ready,
    ),
    HermesDeviceAgentState.offline => (
      availability: ConversationListAvailability.unavailable,
      available: false,
    ),
  };
}

int _engineCatalogGenerationSequence = 0;
int _engineCatalogAttemptSequence = 0;

/// The first load and subsequent projections share exactly-once settlement.
final class _EngineCatalogAttempt {
  _EngineCatalogAttempt(this.generationId)
    : id = ++_engineCatalogAttemptSequence {
    AppLogger.instance.event(
      LogEvents.modelEngineCatalogLoadStarted,
      fields: {
        'source': LogValue.token('available_conversation_engines'),
        'generationId': LogValue.count(generationId),
        'attemptId': LogValue.count(id),
      },
    );
  }

  final int generationId;
  final int id;
  final _watch = Stopwatch()..start();
  bool finished = false;

  void finish(LogEvent event, {Map<String, LogValue> fields = const {}}) {
    if (finished) return;
    finished = true;
    _watch.stop();
    AppLogger.instance.event(
      event,
      fields: {
        ...fields,
        'source': LogValue.token('available_conversation_engines'),
        'generationId': LogValue.count(generationId),
        'attemptId': LogValue.count(id),
        'elapsedMs': LogValue.elapsed(_watch.elapsed),
      },
    );
  }
}

/// Bare identities for callers that already own engine labels and availability.
final availableEnginesProvider = Provider<AsyncValue<List<EngineRef>>>(
  (ref) => ref
      .watch(availableConversationEnginesProvider)
      .whenData(
        (rows) => List<EngineRef>.unmodifiable(rows.map((row) => row.engine)),
      ),
);

/// Requested state stays unconfirmed; reply prose never changes this value.
final hermesRequestedModelProvider = StreamProvider.autoDispose
    .family<HermesRequestedModel?, int>(
      (ref, id) => ref
          .watch(hermesConversationRepositoryProvider)
          .watchRequestedModel(id),
    );

/// The picker can retain cached engines while its model group is loading.
final conversationEnginesLoadingProvider = Provider<bool>(
  (ref) =>
      ref.watch(availableConversationEnginesProvider).isLoading ||
      ref.watch(modelsNotifierProvider).isLoading,
);

/// A saved v3 identity must never fall back to device-only deletion offline.
final hermesConversationHasDurableIdentityProvider =
    Provider<Future<bool> Function(int)>((ref) {
      final db = ref.watch(databaseProvider);
      return (id) async {
        final binding = await (db.select(
          db.hermesChannelBindings,
        )..where((t) => t.conversationId.equals(id))).getSingleOrNull();
        return binding != null &&
            (binding.remoteRevision > 0 ||
                binding.routeKind == HermesConversationRouteKind.thread &&
                    binding.legacyChannelId == null);
      };
    });

final _conversationKindsProvider = StreamProvider.autoDispose<Set<String>>((
  ref,
) {
  final db = ref.watch(databaseProvider);
  final query = db.customSelect(
    'SELECT DISTINCT kind FROM conversations WHERE is_deleted=0',
    readsFrom: {db.conversations},
  );
  return watchConversationStore(
        db,
        TableUpdateQuery.onTable(db.conversations),
        query.get,
      )
      .map((rows) => rows.map((row) => row.read<String>('kind')).toSet())
      .distinct(
        (previous, next) =>
            previous.length == next.length && previous.containsAll(next),
      );
});

/// Header metadata does not subscribe to the list or initialize model services.
final hermesConversationEngineLabelProvider = StreamProvider.autoDispose
    .family<String?, int>((ref, id) {
      final db = ref.watch(databaseProvider);
      final names = ref.watch(agentDisplayNamesProvider);
      final profiles = ref.watch(cachedAgentProfilesProvider);
      final query = db.customSelect(
        'SELECT g.gateway_id, g.display_label, c.agent_settings FROM conversations c LEFT JOIN hermes_channel_bindings b ON b.conversation_id=c.id LEFT JOIN hermes_gateway_accounts g ON g.id=b.gateway_account_id WHERE c.id=? LIMIT 1',
        variables: [Variable(id)],
        readsFrom: {
          db.conversations,
          db.hermesChannelBindings,
          db.hermesGatewayAccounts,
        },
      );
      return watchConversationStore(
        db,
        TableUpdateQuery.onAllTables([
          db.conversations,
          db.hermesChannelBindings,
          db.hermesGatewayAccounts,
        ]),
        query.get,
      ).map((rows) {
        final row = rows.firstOrNull;
        return row == null
            ? null
            : names[row.readNullable<String>('gateway_id')] ??
                  profiles[row.readNullable<String>('gateway_id')]?.label ??
                  readVerifiedEngineSnapshot(
                    row.readNullable<String>('agent_settings'),
                  )?.presentationProfile.label ??
                  row.readNullable<String>('display_label');
      });
    });

/// Send admission reads only the durable deletion fence, including after restart.
final hermesConversationDeletePendingProvider = StreamProvider.autoDispose
    .family<bool, int>((ref, id) {
      final db = ref.watch(databaseProvider);
      final query = db.customSelect(
        "SELECT EXISTS(SELECT 1 FROM hermes_conversation_mutations WHERE conversation_id=? AND kind='delete' AND last_outcome IN ('pending','unknown')) AS pending",
        variables: [Variable(id)],
        readsFrom: {db.hermesConversationMutations},
      );
      return watchConversationStore(
        db,
        TableUpdateQuery.onTable(db.hermesConversationMutations),
        query.get,
      ).map((rows) => rows.single.read<int>('pending') != 0).distinct();
    });
