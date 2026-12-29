// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;

import '../../../../core/database/tables.dart' show ConversationKind;
import '../../../../core/errors/exceptions.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../hermes/hermes_conversation_repository.dart';
import '../../../hermes/hermes_chat_lifecycle.dart';
import '../../../hermes/hermes_send_provider.dart';
import '../../../hermes/hermes_conversation_gateway_mode_provider.dart';
import '../../../e2e/data/e2e_runtime_provider.dart';
import '../../../e2e/data/e2e_gateway_providers.dart';
import '../../../e2e/data/agent_profile_provider.dart';
import '../../../e2e/data/verified_engine_snapshot_diagnostics.dart';
import '../../data/providers/conversation_list_provider.dart' as data;
import '../../domain/conversation_list_item.dart';
import '../../domain/engine_ref.dart';
import 'chat_engine_ports.dart';
import '../../../models/data/providers/recent_agents_provider.dart';
import 'chat_providers.dart';
import 'conversation_list_ports.dart';

/// Bridges Riverpod's one data projection without starting a second query.
Stream<T> _values<T>(Ref ref, ProviderListenable<AsyncValue<T>> provider) {
  late ProviderSubscription<AsyncValue<T>> subscription;
  late void Function() removeDisposal;
  late final StreamController<T> controller;
  Timer? resumeTimer;
  var upstreamPaused = false;
  controller = StreamController<T>(
    onPause: () {
      resumeTimer?.cancel();
      resumeTimer = null;
      if (!upstreamPaused) {
        upstreamPaused = true;
        subscription.pause();
      }
    },
    onResume: () {
      // Paint retained rows before the dirty projection resumes. A zero timer
      // runs after the return frame when TickerMode resumes during its build.
      resumeTimer?.cancel();
      resumeTimer = Timer(Duration.zero, () {
        resumeTimer = null;
        if (!controller.isClosed && !controller.isPaused && upstreamPaused) {
          upstreamPaused = false;
          subscription.resume();
        }
      });
    },
    onCancel: () {
      resumeTimer?.cancel();
      removeDisposal();
      subscription.close();
    },
  );
  subscription = ref.listen(provider, (_, next) {
    if (controller.isClosed) return;
    switch (next) {
      case AsyncData(:final value):
        controller.add(value);
      case AsyncError(:final error, :final stackTrace):
        controller.addError(error, stackTrace);
      default:
        break;
    }
  }, fireImmediately: true);
  removeDisposal = ref.onDispose(() {
    resumeTimer?.cancel();
    subscription.close();
    unawaited(controller.close());
  });
  return controller.stream;
}

ConversationMutationOutcome _outcome(
  HermesConversationOutcome value,
) => switch (value) {
  HermesConversationOutcome.accepted => ConversationMutationOutcome.confirmed,
  HermesConversationOutcome.pending => ConversationMutationOutcome.pending,
  HermesConversationOutcome.rejected => ConversationMutationOutcome.rejected,
  HermesConversationOutcome.unknown => ConversationMutationOutcome.unknown,
};

/// Every retained adapter belongs to one exact partition generation.
class _ConversationOwner {
  _ConversationOwner(this.ref)
    : identity = ref.read(localDataIdentityProvider),
      barrier = ref.read(localDataWorkAdmissionBarrierProvider) {
    generation = barrier.graphGeneration;
  }
  final Ref ref;
  final LocalDataIdentity identity;
  final LocalDataWorkAdmissionBarrier barrier;
  late final int generation;

  void requireCurrent() {
    if (!ref.mounted ||
        ref.read(localDataIdentityProvider) != identity ||
        ref.read(localDataPartitionAccessProvider) !=
            LocalDataPartitionAccess.ready) {
      throw StateError('conversation_owner_changed');
    }
    barrier.requireGeneration(identity, generation);
  }

  Future<T> admit<T>(Future<T> Function() action) async {
    requireCurrent();
    final lease = barrier.acquire(identity);
    try {
      return await action();
    } finally {
      lease.release();
    }
  }
}

/// Real list writes retain their persisted pending/unknown outcomes.
class BoundConversationListPort extends _ConversationOwner
    implements
        ConversationListPort,
        VisibleConversationListPort,
        ConversationMutationStatePort,
        ConversationDeleteStatePort,
        ConversationDeleteFailurePort {
  BoundConversationListPort(super.ref);

  final _deleteFailures = <int, String>{};

  @override
  String? deleteFailureReason(int id) => _deleteFailures[id];

  @override
  Stream<List<ConversationListItem>> watchItems() =>
      _values(ref, data.conversationListItemsProvider);

  @override
  Stream<List<ConversationListItem>> watchVisibleItems() =>
      _values(ref, data.visibleConversationListItemsProvider);

  @override
  Stream<bool> watchDeletePending(int id) =>
      _values(ref, data.hermesConversationDeletePendingProvider(id));

  @override
  Stream<ConversationMutationOutcome?> watchMutation(int id) => _values(
    ref,
    data.hermesConversationMutationProvider(id),
  ).map((result) => result == null ? null : _outcome(result.outcome));

  @override
  Future<ConversationMutationOutcome> setArchived(int id, bool archived) =>
      admit(() async {
        final actions = ref.read(data.conversationListActionsProvider);
        if (archived) {
          await actions.archive(id);
        } else {
          await actions.unarchive(id);
        }
        return ConversationMutationOutcome.confirmed;
      });

  @override
  Future<ConversationMutationOutcome> rename(int id, String title) =>
      _mutate(id, title: title);

  @override
  Future<ConversationMutationOutcome> delete(int id) {
    _deleteFailures.remove(id);
    return _mutate(id);
  }

  void _recordMutation(
    int id,
    String? title,
    String state,
    String mode,
    Duration elapsed, {
    Object? error,
    String? errorCode,
    String? reason,
  }) {
    AppLogger.instance.event(
      error == null
          ? LogEvents.apiHermesPathObserved
          : error is TimeoutException
          ? title == null
                ? LogEvents.uiHermesChatActionTimedOut
                : LogEvents.apiHermesConnectTimedOut
          : title == null && (state == 'pending' || state == 'unknown')
          ? LogEvents.uiHermesChatActionDegraded
          : title == null
          ? LogEvents.chatConversationDeleteFailed
          : LogEvents.chatConversationRenameFailed,
      fields: {
        'operation': LogValue.token(
          title == null ? 'conversation_delete' : 'conversation_rename',
        ),
        'state': LogValue.token(state),
        'mode': LogValue.token(mode),
        'authenticated': LogValue.flag(identity.isAuthenticated),
        'conversationId': LogValue.ref(LogRef.rowId(id)),
        'elapsedMs': LogValue.elapsed(elapsed),
        if (reason != null) 'reason': LogValue.token(reason),
        if (error is HermesConversationDeleteException) ...{
          if (error.stage case final stage?)
            'stage': LogValue.token(stage.token),
          if (error.routeCondition case final condition?)
            'routeCondition': LogValue.token(condition.token),
        },
        if (error != null) 'errorRuntimeType': LogValue.errorType(error),
        if (errorCode != null) 'errorCode': LogValue.errorCode(errorCode),
      },
      error: error,
    );
  }

  Future<ConversationMutationOutcome> _mutate(int id, {String? title}) async {
    final elapsed = Stopwatch()..start();
    var mode = 'unresolved';
    void record(
      String state, {
      Object? error,
      String? errorCode,
      String? reason,
    }) {
      _recordMutation(
        id,
        title,
        state,
        mode,
        elapsed.elapsed,
        error: error,
        errorCode: errorCode,
        reason: reason,
      );
    }

    record('started');
    try {
      final outcome = await admit(() async {
        final repository = ref.read(conversationRepositoryProvider);
        final row = await repository.getConversation(id);
        requireCurrent();
        if (row == null || row.isDeleted) {
          record(
            'blocked',
            error: StateError('conversation_unavailable'),
            errorCode: AppErrorCode.conversationListRowInvalid,
            reason: 'conversation_unavailable',
          );
          return ConversationMutationOutcome.rejected;
        }
        if (row.kind == ConversationKind.local) {
          mode = 'local';
          if (title == null) {
            await ref
                .read(conversationCommandsProvider)
                .delete(id, kind: ConversationKind.local);
          } else {
            await ref
                .read(conversationCommandsProvider)
                .rename(id, title, kind: ConversationKind.local);
          }
          return ConversationMutationOutcome.confirmed;
        }
        if (title == null) {
          mode = 'hermes';
          record('selected');
          await ref
              .read(conversationCommandsProvider)
              .delete(id, kind: row.kind);
          return ConversationMutationOutcome.confirmed;
        }
        final encrypted = await ref.read(hermesConversationUsesE2eProvider)(id);
        requireCurrent();
        mode = encrypted ? 'e2e_v1' : 'legacy';
        if (!encrypted && !identity.isAuthenticated) {
          record(
            'blocked',
            error: StateError('conversation_sign_in_required'),
            errorCode: AppErrorCode.syncAuthenticatedSessionMissing,
            reason: 'legacy_sign_in_required',
          );
          return ConversationMutationOutcome.rejected;
        }
        final actions = ref.read(data.conversationListActionsProvider);
        final result = await actions.rename(id, title);
        if (result.outcome == HermesConversationOutcome.rejected) {
          record(
            'blocked',
            error: StateError('conversation_mutation_rejected'),
            errorCode: AppErrorCode.conversationListRowInvalid,
            reason: result.code,
          );
        }
        return _outcome(result.outcome);
      });
      if (outcome != ConversationMutationOutcome.rejected) {
        record(
          switch (outcome) {
            ConversationMutationOutcome.confirmed => 'ok',
            ConversationMutationOutcome.pending => 'pending',
            _ => 'unknown',
          },
          error: outcome == ConversationMutationOutcome.unknown
              ? StateError('conversation_mutation_unconfirmed')
              : null,
          errorCode: outcome == ConversationMutationOutcome.unknown
              ? AppErrorCode.remoteOperationOutcomeUnknownUnclassified
              : null,
        );
      }
      return outcome;
    } on Object catch (error) {
      if (error is AsyncOperationCancelledException) rethrow;
      final result = error is HermesConversationDeleteException
          ? _outcome(error.outcome)
          : error is HermesChatActionException
          ? isHermesChatActionUnknown(error)
                ? ConversationMutationOutcome.unknown
                : ConversationMutationOutcome.rejected
          : null;
      if (result != null) {
        if (error is HermesConversationDeleteException &&
            error.reason != null) {
          _deleteFailures[id] = error.reason!;
        }
        record(
          result.name,
          error: error,
          reason: error is HermesConversationDeleteException
              ? error.reason
              : null,
          errorCode: error is LoggableError
              ? error.errorCode
              : AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
        );
        return result;
      }
      record(
        error is TimeoutException ? 'timed_out' : 'failed',
        error: error,
        errorCode: title == null
            ? AppErrorCode.hermesDeleteLocalFailed
            : AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
      );
      rethrow;
    }
  }
}

/// Selecting an agent only opens an unsaved composer. First send owns creation.
class BoundChatEnginePort extends _ConversationOwner implements ChatEnginePort {
  BoundChatEnginePort(super.ref);

  @override
  Stream<ChatEngineCatalog> watchCatalog() =>
      _values(ref, boundChatEngineCatalogProvider);

  @override
  Future<EngineRef?> engineForConversation(int id) async {
    requireCurrent();
    final row = await ref
        .read(conversationRepositoryProvider)
        .getConversation(id);
    requireCurrent();
    if (row == null || row.isDeleted) return null;
    if (row.kind == ConversationKind.local) {
      return ByokEngine(
        providerId: row.providerId ?? '',
        modelId: row.modelId ?? '',
      );
    }
    final address = await ref
        .read(data.hermesConversationRepositoryProvider)
        .loadConversationAddress(id);
    requireCurrent();
    return address.value == null
        ? null
        : HermesEngine(
            gatewayId: address.value!.gatewayId,
            kind:
                ref
                    .read(cachedAgentProfilesProvider)[address.value!.gatewayId]
                    ?.engine ??
                readVerifiedEngineSnapshot(row.agentSettings)?.engineKind ??
                AgentEngineKind.hermes,
          );
  }

  @override
  Future<EngineDraftResult> createDraft(EngineRef engine) async {
    requireCurrent();
    return switch (engine) {
      HermesEngine() => EngineDraftResult.agent(engine),
      ByokEngine() => const EngineDraftResult.nativeModel(),
    };
  }
}

/// Cached labels survive disconnection; creation still needs qualified v3 data.
final boundChatEngineCatalogProvider =
    Provider.autoDispose<AsyncValue<ChatEngineCatalog>>((ref) {
      final identity = ref.watch(localDataIdentityProvider);
      final access = ref.watch(localDataPartitionAccessProvider);
      final encrypted = ref.watch(e2eUsableGatewayIdsProvider);
      final engines = ref.watch(data.availableConversationEnginesProvider);
      if (engines.error case final HermesRuntimeNotReadyException error) {
        AppLogger.instance.event(
          LogEvents.modelEngineCatalogLoadDegraded,
          fields: {
            'state': LogValue.token('unavailable'),
            'errorRuntimeType': LogValue.errorType(error.cause),
            'errorCode': LogValue.errorCode(error.errorCode),
          },
        );
        return const AsyncData(
          ChatEngineCatalog(
            state: ChatEngineCatalogState.unavailable,
            agents: [],
          ),
        );
      }
      return engines.whenData((rows) {
        final ready = access == LocalDataPartitionAccess.ready;
        final agents = rows.where((row) => row.engine is HermesEngine).toList();
        final profiles = ref.watch(cachedAgentProfilesProvider);
        final negotiated = agents.isEmpty
            ? null
            : ref.watch(data.hermesConversationThreadsNegotiatedProvider);
        final unavailableEncrypted = agents
            .where(
              (row) =>
                  row.usesE2e &&
                  !encrypted.contains((row.engine as HermesEngine).gatewayId),
            )
            .length;
        if (unavailableEncrypted > 0) {
          AppLogger.instance.event(
            LogEvents.modelEngineCatalogLoadDegraded,
            fields: {
              'stage': LogValue.token('encrypted_admission'),
              'count': LogValue.count(unavailableEncrypted),
              'errorRuntimeType': LogValue.errorType(
                StateError('runtime_unavailable'),
              ),
              'errorCode': LogValue.errorCode(
                AppErrorCode.agentSelectionUnavailable,
              ),
            },
          );
        }
        return ChatEngineCatalog(
          state:
              ready &&
                  (agents.isEmpty ||
                      negotiated != false ||
                      encrypted.isNotEmpty)
              ? ChatEngineCatalogState.ready
              : ChatEngineCatalogState.unavailable,
          agents: [
            for (final row in agents)
              ChatAgentEngine(
                engine: row.engine as HermesEngine,
                label: row.label.isEmpty
                    ? profiles[(row.engine as HermesEngine).gatewayId]?.label ??
                          ((row.engine as HermesEngine).kind ==
                                  AgentEngineKind.openclaw
                              ? 'OpenClaw'
                              : 'Hermes')
                    : row.label,
                availability: row.availability,
                canCreateDraft:
                    ready &&
                    row.available &&
                    (row.usesE2e
                        ? encrypted.contains(
                            (row.engine as HermesEngine).gatewayId,
                          )
                        : identity.isAuthenticated && negotiated != false),
              ),
          ],
        );
      });
    });

/// Caller retains the result even after a deadline; a late commit is never retried.
final agentConversationStarterProvider =
    Provider<Future<int> Function(HermesEngine, String)>((ref) {
      final owner = _ConversationOwner(ref);
      final actions = ref.watch(data.conversationListActionsProvider);
      return (engine, text) => owner.admit(() async {
        await ref.read(hermesPrepareConversationProvider)(engine.gatewayId);
        owner.requireCurrent();
        final watch = Stopwatch()..start();
        AppLogger.instance.event(
          LogEvents.modelAgentSelectionStarted,
          fields: {
            'stage': LogValue.token('first_send_admission'),
            'gatewayId': LogValue.ref(LogRef.gateway(engine.gatewayId)),
          },
        );
        try {
          final store = ref.read(hermesE2eGatewayStoreProvider);
          final pins = await store.gateways();
          owner.requireCurrent();
          final encrypted = pins.containsKey(engine.gatewayId);
          if (!encrypted) await store.requireLegacy(engine.gatewayId);
          owner.requireCurrent();
          final usable = encrypted
              ? ref.read(e2eUsableGatewayIdsProvider).contains(engine.gatewayId)
              : owner.identity.isAuthenticated &&
                    ref.read(
                          data.hermesConversationThreadsNegotiatedProvider,
                        ) ==
                        true;
          if (!usable) throw StateError('conversation_creation_unavailable');
          AppLogger.instance.event(
            LogEvents.modelAgentSelectionOk,
            fields: {
              'stage': LogValue.token('first_send_admission'),
              'gatewayId': LogValue.ref(LogRef.gateway(engine.gatewayId)),
              'encrypted': LogValue.flag(encrypted),
              'elapsedMs': LogValue.elapsed(watch.elapsed),
            },
          );
        } on Object catch (error) {
          AppLogger.instance.event(
            LogEvents.modelAgentSelectionBlocked,
            fields: {
              'stage': LogValue.token('first_send_admission'),
              'gatewayId': LogValue.ref(LogRef.gateway(engine.gatewayId)),
              'errorRuntimeType': LogValue.errorType(
                error is HermesRuntimeNotReadyException ? error.cause : error,
              ),
              'errorCode': LogValue.errorCode(
                error is LoggableError
                    ? error.errorCode
                    : AppErrorCode.agentSelectionUnavailable,
              ),
              'elapsedMs': LogValue.elapsed(watch.elapsed),
            },
          );
          rethrow;
        }
        final recents = ref.read(recentAgentsProvider.notifier);
        final result = await actions.createConversationWithText(
          engine.gatewayId,
          text,
        );
        if (result.value == null) {
          throw StateError(result.code ?? 'conversation_creation_unconfirmed');
        }
        await recordRecentAgent(
          recents,
          engine.gatewayId,
          isCurrent: () {
            owner.requireCurrent();
            return true;
          },
        );
        return result.value!.localConversationId;
      });
    });
