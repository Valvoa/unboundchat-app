// SPDX-License-Identifier: MIT
import 'features/hermes/drift_hermes_messenger_repository.dart'
    show HermesE2eNavigationLookup;
import 'features/e2e/data/e2e_runtime_provider.dart';
import 'features/e2e/data/e2e_gateway_providers.dart';
import 'services/security/app_lock_service.dart';
import 'services/hermes/hermes_android_fcm.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'l10n/app_localizations.dart';
import 'dart:async';
import 'dart:io' as io;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
import 'package:go_router/go_router.dart';
import 'package:window_manager/window_manager.dart';

import 'core/errors/exceptions.dart';
import 'core/config/app_chroma.dart';
import 'home_shell_notification_initialization.dart';
import 'home_shell_startup_update.dart';
import 'home_shell_subscription_status.dart';
import 'home_shell_telemetry_choice.dart';
import 'home_shell_hermes_recovery.dart';
export 'home_shell_hermes_recovery.dart' show synchronizeHermesRelayOnResume;
export 'home_shell_notification_initialization.dart';
import 'home_shell_backup_preparation.dart';
export 'home_shell_backup_preparation.dart';

import 'features/chat/domain/repositories/message_repository.dart'
    show SearchNavigationTarget;
import 'core/async/bounded.dart';
import 'core/config/interaction_budgets.dart';
import 'core/navigation/app_routes.dart';
import 'core/navigation/notification_route_admission.dart';
import 'core/navigation/update_flow_admission.dart';
import 'core/navigation/chat_notification_navigation.dart';
export 'core/navigation/chat_notification_navigation.dart';
import 'core/local_data/local_data_identity.dart';
import 'core/local_data/local_data_partition_controller.dart';
import 'core/navigation/navigator_keys.dart';
import 'features/agent/data/repositories/agent_run_repository.dart';
import 'features/agent/data/providers/agent_run_state_provider.dart';
import 'features/agent/data/providers/agent_runtime_provider.dart';
import 'features/agent/presentation/widgets/agent_run_detail_sheet.dart';
import 'features/onboarding/presentation/screens/onboarding_screen.dart';
import 'features/onboarding/presentation/widgets/startup_retry_boundary.dart';
import 'features/settings/data/providers/settings_backup_controller.dart';
import 'features/settings/data/providers/password_recovery_provider.dart';
import 'features/settings/presentation/screens/password_recovery_screen.dart';
import 'features/settings/presentation/widgets/update_dialog.dart';
import 'features/settings/presentation/widgets/legacy_guest_workspace_offer.dart';
import 'features/models/data/repositories/model_repository.dart';
import 'features/chat/presentation/providers/chat_providers.dart';
import 'features/hermes/hermes_messenger_provider.dart';
import 'features/settings/data/providers/budget_provider.dart';
import 'services/analytics/engagement_analytics_service.dart';
import 'services/app_lifecycle_service.dart';
import 'services/agent/agent_run_lifecycle.dart';
import 'services/agent/agent_run_notification_service.dart';
import 'services/agent/runtime/schedule/schedule_engine.dart';
import 'services/agent/runtime/schedule/schedule_provider.dart';
import 'services/agent/agent_orchestrator_service.dart';
import 'services/hermes/hermes_e2e_push_wake.dart';
import 'services/hermes/hermes_push_coordinator.dart';
import 'services/hermes/desktop/hermes_desktop_notification_provider.dart';
import 'services/hermes/hermes_relay_providers.dart';
import 'services/logging/app_logger.dart';
import 'services/logging/log_events.dart';
import 'services/logging/log_fields.dart';
import 'services/retention/chat_retention_service.dart';
import 'services/subscription/downgrade_handler.dart';
import 'services/subscription/subscription_providers.dart';
import 'services/sync/sync_scheduler.dart';
import 'services/sync/sync_unlock_nudge_service.dart';
import 'services/sync/sync_unlock_state.dart';
import 'services/system_tray/system_tray_service.dart';
import 'shared/widgets/upgrade_launch_prompt.dart';
import 'shared/widgets/pending_identity_action_resumer.dart';
import 'shared/widgets/backup_restore_completion_host.dart';
import 'services/update/update_provider.dart';
import 'core/config/page_transitions.dart';
import 'features/hermes/presentation/screens/hermes_management_screen.dart';

/// Preserves pending cost settlement before expiry and orphan reconciliation.
@visibleForTesting
Future<({int costs, int interrupted})> reconcileHomeShellAgentRuns({
  required AgentRunRepository repository,
  required Future<int> Function() reconcileCosts,
  required bool Function() isCurrent,
  Future<void> Function()? reconcileRuntimeV2,
}) async {
  if (!isCurrent()) return (costs: 0, interrupted: 0);
  final costs = await reconcileCosts();
  if (!isCurrent()) return (costs: costs, interrupted: 0);
  await reconcileRuntimeV2?.call();
  if (!isCurrent()) return (costs: costs, interrupted: 0);
  // reconcileInterruptedActiveRuns expires due waits first, in the same
  // repository call that then marks the survivors interrupted.
  final interrupted = await repository.reconcileInterruptedActiveRuns(
    safeMessage: AgentRunLifecycle.interruptedSafeMessage,
  );
  return (costs: costs, interrupted: interrupted);
}

/// How long startup waits for the legacy-data migrations before starting sync
/// and runtime background work anyway. The pass keeps running; later passes
/// queue behind it.
const homeShellRuntimeMigrationBudget = Duration(minutes: 2);

/// Join the current build directly. Budget state changes during initialization.
@visibleForTesting
Future<void> initializeHomeShellBudget(
  T Function<T>(ProviderListenable<T>) read,
) async {
  await read(budgetProvider.notifier).initialization;
  AppLogger.instance.event(
    LogEvents.settingsBudgetInitializationOk,
    fields: {
      'operation': LogValue.token('history_initialization'),
      'entityKind': LogValue.token('budget'),
    },
  );
}

/// Give local reads a head start without waiting for network retries.
/// This only limits startup. Paid admission still waits for the full budget.
const homeShellWarmupBudget = Duration(seconds: 3);

/// Warms models and budget, attempts legacy migrations, then starts sync and
/// the runtime background work whatever the migrations did.
///
/// Migrations still go first so a pull lands on migrated data, but a failed,
/// throwing or slow migration is logged and must never keep sync off.
@visibleForTesting
Future<void> startHomeShellRuntimeServices({
  required Future<void> Function() refreshModels,
  required Future<void> Function() initializeBudget,
  required Future<void> Function() migrate,
  required bool Function() isCurrent,
  required Future<void> Function() startSync,
  required Future<void> Function() startBackground,
  Duration migrationBudget = homeShellRuntimeMigrationBudget,
}) async {
  await Future.wait([
    boundedOr<void>(
      Future<void>.sync(refreshModels),
      fallback: null,
      within: homeShellWarmupBudget,
      onFailure: LogEvents.modelCatalogRefreshFailed,
      fields: {
        'operation': LogValue.token('startup_refresh'),
        'entityKind': LogValue.token('model_catalog'),
      },
    ),
    boundedOr<void>(
      Future<void>.sync(initializeBudget),
      fallback: null,
      within: homeShellWarmupBudget,
      onFailure: LogEvents.settingsBudgetInitializationFailed,
      fields: {
        'operation': LogValue.token('history_initialization'),
        'entityKind': LogValue.token('budget'),
      },
    ),
  ]);
  if (!isCurrent()) return;
  await boundedOr<void>(
    Future<void>.sync(migrate),
    fallback: null,
    within: migrationBudget,
    onFailure: LogEvents.agentRuntimeLegacyMigrationFailed,
    fields: {'trigger': LogValue.token('startup')},
  );
  if (!isCurrent()) return;
  await startSync();
  if (!isCurrent()) return;
  await startBackground();
}

/// Coordinates startup claims across local-data partition transitions.
///
/// A claim is valid only while both public partition gates are ready for the
/// same identity. Leaving that boundary invalidates delayed work immediately;
/// returning to readiness permits exactly one fresh claim.
@visibleForTesting
final class HomeShellStartupGeneration {
  int _generation = 0;
  LocalDataIdentity? _claimedIdentity;
  bool _boundaryReady = false;

  int get generation => _generation;

  bool observeBoundary({
    required LocalDataIdentity identity,
    required LocalDataPartitionState partition,
    required LocalDataPartitionAccess access,
  }) {
    final isReady =
        access == LocalDataPartitionAccess.ready &&
        partition.isReady &&
        partition.activeIdentity == identity;
    if (isReady) {
      _boundaryReady = true;
      return false;
    }

    final invalidated = _boundaryReady || _claimedIdentity != null;
    if (invalidated) _generation++;
    _boundaryReady = false;
    _claimedIdentity = null;
    return invalidated;
  }

  int? claim(LocalDataIdentity identity) {
    if (!_boundaryReady || _claimedIdentity == identity) return null;
    _claimedIdentity = identity;
    return ++_generation;
  }

  bool isCurrent(int generation, LocalDataIdentity identity) {
    return _boundaryReady &&
        generation == _generation &&
        _claimedIdentity == identity;
  }
}

/// Home gate: decides between onboarding and the platform home shell, and
/// owns the once-per-session startup hook pipeline (P112: extracted verbatim
/// from app.dart's private `_HomeScreen` so the router can address it).
class HomeShellGate extends ConsumerStatefulWidget {
  const HomeShellGate({super.key, required this.child, required this.location});

  final Widget child;
  final Uri location;

  @override
  ConsumerState<HomeShellGate> createState() => _HomeShellGateState();
}

class _HomeShellGateState extends ConsumerState<HomeShellGate> {
  int _onboardingAttempts = 1;
  bool _onboardingRetryPending = false;
  final _onboardingRetryWatch = Stopwatch();
  final HomeShellStartupGeneration _startup = HomeShellStartupGeneration();
  final HomeShellBackupDispatchAuthority _backupDispatch =
      HomeShellBackupDispatchAuthority();
  final _backupLifetime = BackupCallerLifetime();
  final _backupEngine = BackupJobEngine();
  StreamSubscription<String>? _agentRunTapSubscription;
  StreamSubscription<SearchNavigationTarget>? _chatTapSubscription;
  StreamSubscription<int>? _taskTapSubscription;
  ScheduleEngine? _runtimeScheduleEngine;
  ProviderSubscription<AsyncValue<ScheduleEngine>>?
  _runtimeScheduleSubscription;
  ProviderSubscription<void>? _hermesIconBackfillSubscription;
  Timer? _runtimeCuratorTimer;
  Timer? _startupTimer;
  late NotificationRouteAdmission _notificationAdmission;
  late final UpdateHomeReturn _returnUpdates;
  late final HomeShellStartupUpdate _startupUpdate;
  Future<void> _nativeNotificationAdmission = Future<void>.value();
  Timer? _upgradeNudgeTimer;
  HermesPushCoordinator? _hermesPushCoordinator;
  void Function()? _stopBackupScheduler;
  LifecycleCallback? _pauseCallback;
  LifecycleCallback? _resumeCallback;

  @override
  void initState() {
    super.initState();
    // Initialize app lifecycle observer for notification management and app lock.
    // The provider owns disposal via ref.onDispose, so we don't need
    // to tear it down ourselves in this widget's dispose().
    //
    // The pause/resume callbacks themselves are registered once, further down,
    // where the sync and analytics work is wired: the setters replace rather
    // than append, so registering here too would simply be overwritten.
    ref.read(appLifecycleServiceProvider).initialize();
    _notificationAdmission = ref.read(notificationRouteAdmissionProvider);
    _notificationAdmission.addListener(_notificationAdmissionChanged);
    _returnUpdates = UpdateHomeReturn(
      ref,
      partitionRevision: () => _startup.generation,
      observeOffer: _observeReturnOffer,
    );
    ref.listenManual(
      appUpdateServiceProvider,
      (_, service) => _returnUpdates.prime(service.readReturnEligibility()),
      fireImmediately: true,
    );
    _startupUpdate = HomeShellStartupUpdate(
      context,
      ref,
      canPresentOnHome: _returnUpdates.canPresentOnHome,
    );
    _initializeHermesPush();
  }

  void _notificationAdmissionChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final push = platformPush;
    final copy = AppLocalizations.of(context);
    if (push is PushLifecyclePort && copy != null) {
      push.setUnavailableMessage(copy.hermesPushDistributorMissing);
    }
  }

  @override
  void dispose() {
    _startupUpdate.dispose();
    _returnUpdates.dispose();
    _notificationAdmission.removeListener(_notificationAdmissionChanged);
    _cancelStartupTimers();
    _backupLifetime.invalidate();
    detachHomeShellLifecycleCallbacks(
      readLifecycle: () => ref.read(appLifecycleServiceProvider),
      pauseCallback: _pauseCallback,
      resumeCallback: _resumeCallback,
    );
    _pauseCallback = null;
    _resumeCallback = null;
    final agentRunTapSubscription = _agentRunTapSubscription;
    if (agentRunTapSubscription != null) {
      runDetachedAction(
        event: LogEvents.agentRunNotificationCleanupDegraded,
        within: InteractionBudgets.storage,
        action: agentRunTapSubscription.cancel,
      );
    }
    final chatTapSubscription = _chatTapSubscription;
    if (chatTapSubscription != null) {
      runDetachedAction(
        event: LogEvents.agentRunNotificationCleanupDegraded,
        within: InteractionBudgets.storage,
        action: chatTapSubscription.cancel,
      );
    }
    final taskTapSubscription = _taskTapSubscription;
    if (taskTapSubscription != null) {
      runDetachedAction(
        event: LogEvents.agentRunNotificationCleanupDegraded,
        within: InteractionBudgets.storage,
        action: taskTapSubscription.cancel,
      );
    }
    _stopBackupScheduler?.call();
    _stopBackupScheduler = null;
    _stopRuntimeV2Background();
    final hermesFcmCoordinator = _hermesPushCoordinator;
    _hermesPushCoordinator = null;
    if (hermesFcmCoordinator != null) {
      unawaited(hermesFcmCoordinator.dispose());
    }
    super.dispose();
  }

  void _initializeHermesPush() {
    final bridge = ref.read(hermesAndroidFcmBridgeProvider);
    final apple = ref.read(hermesIosApnsBridgeProvider);
    if (bridge == null && apple == null) return;

    bool pushPartitionCurrent(LocalDataIdentity identity, int generation) =>
        mounted &&
        _isReadyPartition(identity) &&
        _startup.isCurrent(generation, identity) &&
        ref.read(isAppLockResolvedProvider) &&
        !ref.read(isAppLockedProvider);

    final coordinator = HermesPushCoordinator(
      signalStream: bridge?.signals ?? apple!.signals,
      loadPendingSignals: bridge?.pendingSignals ?? apple!.pendingSignals,
      acknowledgeSignal: bridge?.acknowledge ?? apple!.acknowledge,
      // Only the iOS journal holds captured encrypted wakes for this owner.
      catchUpE2eWake: bridge != null
          ? null
          : (signal, released) async {
              if (!mounted) return null;
              final identity = ref.read(localDataIdentityProvider);
              final generation = _startup.generation;
              return catchUpHermesE2eWake(
                signal,
                released: released,
                currentRuntime: () {
                  if (!pushPartitionCurrent(identity, generation)) return null;
                  final runtime = ref.read(hermesE2eRuntimeProvider);
                  return runtime.isLoading ? null : runtime.asData?.value;
                },
              );
            },
      openLocalConversation: (conversationId, messageId, isCurrent) =>
          openNotificationChat(
            context,
            SearchNavigationTarget(
              conversationId: conversationId,
              messageId: messageId,
            ),
            isCurrent: isCurrent,
          ),
      resolveLocalNavigation: (signal) async {
        if (!mounted) return null;
        final identity = ref.read(localDataIdentityProvider);
        final generation = _startup.generation;
        bool current() =>
            identity.isAuthenticated &&
            pushPartitionCurrent(identity, generation);
        if (!current()) return null;
        final repository = ref.read(hermesMessengerRepositoryProvider);
        if (repository is! HermesConversationBindingLookup) return null;
        final conversation =
            await (repository as HermesConversationBindingLookup)
                .findConversationId(
                  gatewayId: signal.gatewayId!,
                  channelId: signal.channelId!,
                );
        if (!current() || conversation == null) return null;
        return (
          conversationId: conversation,
          desktopAttention: false,
          failureCode: null,
          isCurrent: current,
        );
      },
      resolveLocalE2eNavigation: (signal) async {
        if (!mounted) return null;
        final identity = ref.read(localDataIdentityProvider);
        final generation = _startup.generation;
        bool current() => pushPartitionCurrent(identity, generation);
        if (!current()) return null;
        final repository = ref.read(hermesE2eRepositoryProvider);
        final conversation = await repository.findLatestE2eConversationId(
          signal.gatewayId!,
        );
        if (!current() || conversation == null) return null;
        return (
          conversationId: conversation,
          desktopAttention: false,
          failureCode: null,
          isCurrent: current,
        );
      },
      resolveE2eNavigation: (signal) async {
        if (!mounted) return null;
        final identity = ref.read(localDataIdentityProvider);
        final generation = _startup.generation;
        bool partitionCurrent() => pushPartitionCurrent(identity, generation);
        if (!partitionCurrent()) return null;
        final routes = await ref.read(hermesE2eGatewaysProvider.future);
        final runtime = await ref.read(hermesE2eRuntimeProvider.future);
        if (!partitionCurrent()) return null;
        final binding = signal.gatewayId!;
        if (!routes.containsKey(binding)) {
          return (
            conversationId: null,
            desktopAttention: false,
            failureCode: AppErrorCode.agentNotificationBindingRemoved,
            isCurrent: partitionCurrent,
          );
        }
        if (!runtime.ownsGateway(binding)) return null;
        bool current() =>
            partitionCurrent() &&
            identical(
              ref.read(hermesE2eRuntimeProvider).asData?.value,
              runtime,
            ) &&
            runtime.ownsGateway(binding);
        final actor = await runtime.gateway(binding);
        if (!current()) return null;
        final repository = ref.read(hermesE2eRepositoryProvider);
        final connect = ref.read(hermesE2eMailboxConnectorProvider);
        final route = routes[binding] as Map;
        return resolveHermesE2eNotification(
          signal: signal,
          protocol: actor.transport.protocol,
          catchUp: runtime.tick,
          latestConversation: () =>
              repository.findLatestE2eConversationId(binding),
          isCurrent: current,
          isDesktopAttention: () async {
            final protocol = actor.transport.protocol;
            final state = await protocol.store.readSnapshot();
            final mailbox = await connect(
              url: route['url'] as String,
              binding: binding,
              endpoint: protocol.endpoint,
              sign: protocol.sign,
              epoch: state['list']['body']['epoch'] as int,
              routing: route['routing'] as String,
            );
            try {
              return await authenticatedDesktopNotification(
                signal: signal,
                protocol: protocol,
                mailbox: mailbox,
              );
            } finally {
              await mailbox.close();
            }
          },
        );
      },
      activeSession: _activeHermesPushSession,
      identityIsCurrent: (identity, generation) {
        if (!mounted || identity is! LocalDataIdentity) return false;
        return _startup.isCurrent(generation, identity) &&
            _isReadyPartition(identity) &&
            ref.read(hermesRelaySessionProvider).asData?.value != null;
      },
      findConversationId: ({required gatewayId, required channelId}) async {
        final repository = ref.read(hermesMessengerRepositoryProvider);
        if (repository is! HermesConversationBindingLookup) return null;
        final lookup = repository as HermesConversationBindingLookup;
        return lookup.findConversationId(
          gatewayId: gatewayId,
          channelId: channelId,
        );
      },
      findNotificationMessage:
          ({required gatewayId, required channelId, required eventId}) async {
            final repository = ref.read(hermesMessengerRepositoryProvider);
            if (repository is! HermesConversationBindingLookup) return null;
            return (repository as HermesConversationBindingLookup)
                .findNotificationMessage(
                  gatewayId: gatewayId,
                  channelId: channelId,
                  eventId: eventId,
                );
          },
      showPreview: bridge?.showPreview,
      previewsEnabled: () async =>
          mounted &&
          (ref.read(hermesPreviewRegistrationProvider)?.enabled ?? false),
      isConversationOpen: (id) =>
          !mounted ||
          ref.read(appLifecycleServiceProvider).isConversationOpen(id),
      routeNotification: _notificationAdmission.run,
      acceptNotification: _notificationAdmission.accept,
      openMessage: (conversationId, messageId) => openNotificationChat(
        context,
        SearchNavigationTarget(
          conversationId: conversationId,
          messageId: messageId,
        ),
      ),
      openConversation: (conversationId) => openNotificationChat(
        context,
        SearchNavigationTarget(conversationId: conversationId),
      ),
      // A tapped Hermes alert whose chat never bound locally lands on the
      // Hermes screen rather than disappearing.
      openHermesLanding: () {
        if (!mounted) return;
        Navigator.of(context).push(
          platformPageRoute(builder: (_) => const HermesManagementScreen()),
        );
      },
      readRelaySession: hermesRelaySessionReader(() => mounted, ref.read),
      onFailure: hermesPushFailureHandler(
        isMounted: () => mounted,
        read: ref.read,
      ),
    );
    _hermesPushCoordinator = coordinator;
    ref.listenManual(hermesRelaySessionProvider, (previous, next) {
      if (next.asData?.value != null) {
        unawaited(coordinator.retryPending());
      }
    });
    ref.listenManual(hermesE2eRuntimeProvider, (previous, next) {
      if (next.asData?.value != null) unawaited(coordinator.retryPending());
    });
    ref.listenManual(isAppLockedProvider, (previous, next) {
      if (!next) unawaited(coordinator.retryPending());
    });
    _nativeNotificationAdmission = coordinator.admitted;
    unawaited(
      initializeHomeShellAgentNotifications(
        coordinator.start,
        isCurrent: () => mounted,
      ),
    );
  }

  Future<HermesPushActiveSession?> _activeHermesPushSession() async {
    if (!mounted) return null;
    final identity = ref.read(localDataIdentityProvider);
    final generation = _startup.generation;
    if (!identity.isAuthenticated ||
        !_startup.isCurrent(generation, identity)) {
      return null;
    }
    final session = await bounded(
      ref.read(hermesRelaySessionProvider.future),
      within: InteractionBudgets.hermesRead,
      onTimeout: LogEvents.apiAgentNotificationRouteDegraded,
    );
    if (session == null) return null;
    if (!_startup.isCurrent(generation, identity)) return null;
    return HermesPushActiveSession(
      identity: identity,
      generation: generation,
      synchronizeNow: session.synchronizeNow,
      synchronizeThrough: session.synchronizeGatewayThrough,
    );
  }

  void _observeStartupBoundary({
    required LocalDataIdentity identity,
    required LocalDataPartitionState partition,
    required LocalDataPartitionAccess access,
  }) {
    final invalidated = _startup.observeBoundary(
      identity: identity,
      partition: partition,
      access: access,
    );
    if (!invalidated) return;
    _cancelStartupTimers();

    // A desktop timer is account-bound startup work too. Stop the exact
    // scheduler captured while ready; do not instantiate a target scheduler
    // merely to stop it while the partition boundary is closed.
    _stopBackupScheduler?.call();
    _stopBackupScheduler = null;
    _stopRuntimeV2Background();
  }

  void _cancelStartupTimers() {
    _hermesIconBackfillSubscription?.close();
    _hermesIconBackfillSubscription = null;
    _startupTimer?.cancel();
    _startupTimer = null;
    _upgradeNudgeTimer?.cancel();
    _upgradeNudgeTimer = null;
  }

  bool _isReadyPartition(LocalDataIdentity identity) {
    final partition = ref.read(localDataPartitionControllerProvider);
    return ref.read(localDataPartitionAccessProvider) ==
            LocalDataPartitionAccess.ready &&
        partition.isReady &&
        partition.activeIdentity == identity &&
        ref.read(localDataIdentityProvider) == identity;
  }

  /// Fire the post-onboarding startup pipeline once per local-data identity.
  ///
  /// Rebuilds within one partition are idempotent. An account cutover starts a
  /// fresh, generation-guarded pipeline so schedulers and account-scoped
  /// maintenance bind to the new partition.
  void _fireStartupHooks() {
    final identity = ref.read(localDataIdentityProvider);
    _observeStartupBoundary(
      identity: identity,
      partition: ref.read(localDataPartitionControllerProvider),
      access: ref.read(localDataPartitionAccessProvider),
    );
    final generation = _startup.claim(identity);
    if (generation == null) return;

    final hermesFcmCoordinator = _hermesPushCoordinator;
    if (hermesFcmCoordinator != null) {
      unawaited(hermesFcmCoordinator.retryPending());
    }

    unawaited(_initializeNotificationRouting(generation, identity));
    unawaited(_reconcileInterruptedMessages());
    unawaited(_reconcileInterruptedAgentRuns(generation, identity));
    // Use post-frame callback to ensure UI is fully rendered first,
    // then add a delay to let the app settle before starting background tasks.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_startup.isCurrent(generation, identity)) return;
      _hermesIconBackfillSubscription ??= ref.listenManual(
        hermesIconBackfillTriggerProvider,
        (_, _) {},
      );
      _startupTimer = Timer(const Duration(seconds: 3), () {
        _startupTimer = null;
        if (!mounted || !_startup.isCurrent(generation, identity)) return;

        runDetachedAction(
          event: LogEvents.agentOrchestratorRunFailed,
          within: const Duration(minutes: 5),
          fields: {'phase': LogValue.token('runtime_v2_startup')},
          action: () => startHomeShellRuntimeServices(
            refreshModels: () => ref
                .read(modelsNotifierProvider.notifier)
                .fetchModels(isAppStart: true),
            initializeBudget: () => initializeHomeShellBudget(ref.read),
            migrate: () => ref.read(runtimeV2DataMigrationProvider.future),
            isCurrent: () =>
                mounted &&
                _startup.isCurrent(generation, identity) &&
                _isReadyPartition(identity),
            startSync: () => _initializeSyncScheduler(generation, identity),
            startBackground: () =>
                _startRuntimeV2Background(generation, identity),
          ),
        );
        // Run retention cleanup and backup check without awaiting to avoid blocking
        _runChatRetentionCleanup();
        _checkPendingBackup();
        _startBackupScheduler(generation, identity);
        // Initialize sync scheduler for automatic cloud sync
        // Audit cached entitlement without mutating on unknown/loading state,
        // then re-check after the server subscription refresh completes.
        _runDowngradeAudit();
        _syncSubscriptionStatus().whenComplete(() {
          if (mounted && _startup.isCurrent(generation, identity)) {
            _runDowngradeAudit();
          }
        });
        // Check for app updates
        unawaited(_startupUpdate.check());
        // Record app open for upgrade nudge tracking
        _recordAppOpen();
        // Show upgrade nudge after additional delay
        // (after update dialog has had time to show)
        _upgradeNudgeTimer = Timer(const Duration(seconds: 4), () {
          _upgradeNudgeTimer = null;
          if (mounted && _startup.isCurrent(generation, identity)) {
            _checkUpgradeNudge();
          }
        });
      });
    });
  }

  Future<void> _startRuntimeV2Background(
    int generation,
    LocalDataIdentity identity,
  ) async {
    if (!mounted || !_startup.isCurrent(generation, identity)) return;
    try {
      // Keep the adapter active so dependency changes restart the cron timer
      // without needing a later job lookup or app-resume wake.
      _runtimeScheduleSubscription ??= ref.listenManual(
        runtimeScheduleEngineProvider,
        (_, _) {},
      );
      final engine = await ref.read(runtimeScheduleEngineProvider.future);
      if (!mounted || !_startup.isCurrent(generation, identity)) return;
      _runtimeScheduleEngine = engine;
      await engine.start();
      if (!mounted || !_startup.isCurrent(generation, identity)) {
        _stopRuntimeV2Background();
        return;
      }
      _runtimeCuratorTimer?.cancel();
      _runtimeCuratorTimer = Timer.periodic(const Duration(minutes: 15), (_) {
        if (!mounted || !_startup.isCurrent(generation, identity)) return;
        runDetachedAction(
          event: LogEvents.agentRuntimeCuratorRunFailed,
          within: const Duration(minutes: 5),
          action: () async => (await ref.read(
            agentLearningCoordinatorProvider.future,
          )).maybeRunCurator(now: DateTime.now()),
        );
      });
    } catch (error, stackTrace) {
      if (mounted && _startup.isCurrent(generation, identity)) {
        _stopRuntimeV2Background();
      }
      AppLogger.instance.event(
        LogEvents.agentRuntimeCronPlatformDegraded,
        fields: {'phase': LogValue.token('startup')},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  void _stopRuntimeV2Background() {
    _runtimeScheduleSubscription?.close();
    _runtimeScheduleSubscription = null;
    _runtimeCuratorTimer?.cancel();
    _runtimeCuratorTimer = null;
    final engine = _runtimeScheduleEngine;
    _runtimeScheduleEngine = null;
    if (engine != null) {
      runDetachedAction(
        event: LogEvents.agentRuntimeCronPlatformDegraded,
        action: engine.stop,
      );
    }
  }

  Future<void> _reconcileInterruptedMessages() async {
    try {
      final count = await ref
          .read(messageRepositoryProvider)
          .reconcileInterruptedStreamingMessages();
      AppLogger.instance.event(
        LogEvents.chatStreamingMessageReconciliationOk,
        fields: {'count': LogValue.count(count)},
      );
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.chatStreamingMessageReconciliationFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }

  Future<void> _reconcileInterruptedAgentRuns(
    int generation,
    LocalDataIdentity identity,
  ) async {
    try {
      final result = await reconcileHomeShellAgentRuns(
        repository: ref.read(agentRunRepositoryProvider),
        reconcileCosts: ref
            .read(agentOrchestratorServiceProvider)
            .reconcilePendingCosts,
        reconcileRuntimeV2: ref
            .read(agentRuntimeFacadeProvider)
            .reconcileAtStartup,
        isCurrent: () => mounted && _startup.isCurrent(generation, identity),
      );
      final costCount = result.costs;
      if (costCount > 0) {
        AppLogger.instance.event(
          LogEvents.agentCostReconciliationOk,
          fields: {
            'operation': LogValue.token('pending_cost_settlement'),
            'entityKind': LogValue.token('agent_cost'),
            'count': LogValue.count(costCount),
          },
        );
      }
      final count = result.interrupted;
      if (count > 0) {
        AppLogger.instance.event(
          LogEvents.agentRunReconciliationOk,
          fields: {
            'operation': LogValue.token('interrupted_run_reconciliation'),
            'entityKind': LogValue.token('agent_run'),
            'count': LogValue.count(count),
          },
        );
      }
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentRunReconciliationFailed,
        fields: {
          'operation': LogValue.token('interrupted_run_reconciliation'),
          'entityKind': LogValue.token('agent_run'),
        },
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
    // Do not attach account-bound notification work after a cutover began.
    if (!mounted || !_startup.isCurrent(generation, identity)) return;
    await initializeHomeShellAgentNotifications(() async {
      final notificationService = ref.read(agentRunNotificationServiceProvider);
      final desktop = ref.read(hermesDesktopNotificationServiceProvider);
      if (desktop == null) {
        await notificationService.initialize();
      } else {
        await desktop.start(notificationService.initialize);
      }
    }, isCurrent: () => mounted && _startup.isCurrent(generation, identity));
  }

  Future<void> _initializeNotificationRouting(
    int generation,
    LocalDataIdentity identity,
  ) async {
    try {
      await initializeHomeShellAgentNotifications(() async {
        final notificationService = ref.read(
          agentRunNotificationServiceProvider,
        );
        _agentRunTapSubscription ??= notificationService.tappedRunSyncIds
            .listen(
              (syncId) => unawaited(
                _notificationAdmission
                    .runAndRestore(
                      () => _routeAgentRunNotificationTap(syncId),
                      () async {
                        if (mounted &&
                            _startup.isCurrent(generation, identity) &&
                            (io.Platform.isWindows ||
                                io.Platform.isMacOS ||
                                io.Platform.isLinux)) {
                          await ref
                              .read(systemTrayServiceProvider)
                              .showWindow();
                        }
                      },
                    )
                    .catchError((Object error, StackTrace stackTrace) {
                      AppLogger.instance.event(
                        LogEvents.agentRunNotificationRouteFailed,
                        fields: {
                          'operation': LogValue.token('route_tap'),
                          'entityKind': LogValue.token('agent_run'),
                        },
                        error: error,
                        stackTrace: stackTrace,
                        localErrorDetail: true,
                      );
                    }),
              ),
            );
        _chatTapSubscription ??= listenForChatNotificationTaps(
          context,
          notificationService,
          restoreWindow: () async {
            // Read per tap: this subscription outlives an account cutover.
            if (!mounted ||
                !_startup.isCurrent(
                  _startup.generation,
                  ref.read(localDataIdentityProvider),
                ) ||
                !(io.Platform.isWindows ||
                    io.Platform.isMacOS ||
                    io.Platform.isLinux)) {
              return;
            }
            await ref.read(systemTrayServiceProvider).showWindow();
            if (await windowManager.isMinimized()) {
              await windowManager.restore();
            }
            await windowManager.focus();
          },
        );
        _taskTapSubscription ??= listenForTaskNotificationTaps(
          context,
          notificationService.tappedTaskIds,
        );
        await notificationService.initializeTapRouting();
        await _nativeNotificationAdmission;
      }, isCurrent: () => mounted && _startup.isCurrent(generation, identity));
    } finally {
      if (mounted) _notificationAdmission.completeStartup();
    }
  }

  Future<void> _routeAgentRunNotificationTap(String syncId) async {
    final generation = _startup.generation;
    final identity = ref.read(localDataIdentityProvider);
    try {
      if (!mounted || !_startup.isCurrent(generation, identity)) return;
      final run = await ref.read(agentRunBySyncIdProvider(syncId).future);
      if (!mounted ||
          run == null ||
          !_startup.isCurrent(generation, identity)) {
        return;
      }
      if (run.conversationId != null) {
        await openNotificationChat(
          context,
          SearchNavigationTarget(
            conversationId: run.conversationId!,
            messageId: run.assistantMessageId,
          ),
        );
        return;
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_startup.isCurrent(generation, identity)) return;
        final navigatorContext = appNavigatorKey.currentContext;
        if (navigatorContext == null) return;
        unawaited(
          AgentRunDetailSheet.show(
            context: navigatorContext,
            runId: run.id,
          ).catchError((Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              LogEvents.agentRunNotificationRouteFailed,
              fields: {
                'operation': LogValue.token('open_detail'),
                'entityKind': LogValue.token('agent_run'),
              },
              error: error,
              stackTrace: stackTrace,
              localErrorDetail: true,
            );
          }),
        );
      });
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentRunNotificationRouteFailed,
        fields: {
          'operation': LogValue.token('route_tap'),
          'entityKind': LogValue.token('agent_run'),
        },
        error: error,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }

  /// Run chat retention cleanup on app start
  Future<void> _runChatRetentionCleanup() async {
    try {
      final retentionService = ref.read(chatRetentionServiceProvider);
      final deletedCount = await retentionService.executeStartupCleanup();
      if (deletedCount > 0) {
        AppLogger.instance.event(
          LogEvents.storageStartupRetentionOk,
          fields: {
            'operation': LogValue.token('empty_chat_cleanup'),
            'entityKind': LogValue.token('empty_chat'),
            'count': LogValue.count(deletedCount),
          },
        );
      }
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.storageStartupRetentionFailed,
        fields: {
          'operation': LogValue.token('empty_chat_cleanup'),
          'entityKind': LogValue.token('empty_chat'),
        },
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }

  /// Bind platform scheduling to the active local-data identity and start the
  /// in-process scheduler on desktop.
  Future<void> _startBackupScheduler(
    int generation,
    LocalDataIdentity identity,
  ) async {
    try {
      final scheduler = ref.read(settingsBackupSchedulerProvider);
      _stopBackupScheduler = scheduler.stopScheduler;
      await scheduler.rebindActiveIdentity();
      if (!mounted || !_startup.isCurrent(generation, identity)) return;
      scheduler.startScheduler(() => _executeScheduledBackup());
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupSchedulerLifecycleFailed,
        fields: {
          'operation': LogValue.token('start'),
          'entityKind': LogValue.token('scheduled_backup'),
        },
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }

  /// Initialize sync scheduler for automatic cloud synchronization
  Future<void> _initializeSyncScheduler(
    int generation,
    LocalDataIdentity identity,
  ) async {
    try {
      final scheduler = ref.read(syncSchedulerProvider);
      await scheduler.initialize();
      if (!mounted || !_startup.isCurrent(generation, identity)) return;

      // Set up lifecycle callback for background sync
      // When app goes to background, trigger a quick push-only sync
      final lifecycle = ref.read(appLifecycleServiceProvider);
      Future<void> pauseCallback() async {
        if (!mounted || !_startup.isCurrent(generation, identity)) return;
        await scheduler.quickPushSync();
        if (!mounted || !_startup.isCurrent(generation, identity)) return;
        // Track session end for engagement analytics
        await ref.read(engagementAnalyticsServiceProvider).onSessionEnd();
      }

      _pauseCallback = pauseCallback;
      lifecycle.setOnPauseCallback(pauseCallback);

      // Set up lifecycle callback for session tracking
      // When app returns to foreground, start a new session
      Future<void> resumeServices() async {
        if (!mounted || !_startup.isCurrent(generation, identity)) return;
        await ref
            .read(agentOrchestratorServiceProvider)
            .recheckPermissionWaits();
        if (!mounted || !_startup.isCurrent(generation, identity)) return;
        final engagement = ref.read(engagementAnalyticsServiceProvider);
        runDetachedAction(
          event: LogEvents.analyticsEngagementRpcDegraded,
          action: engagement.onSessionStart,
        );
        if (!mounted || !_startup.isCurrent(generation, identity)) return;
        await _syncSubscriptionStatus();
        if (!mounted || !_startup.isCurrent(generation, identity)) return;
        await _runDowngradeAudit();
        if (!mounted || !_startup.isCurrent(generation, identity)) return;
        final relayState = ref.read(hermesRelaySessionProvider);
        final relaySession = relayState.asData?.value;
        if (relaySession != null) {
          await synchronizeHermesRelayOnResume(
            synchronize: () => relaySession.synchronizeNow(),
            sessionActive: () => relaySession.isActive,
            isCurrent: () =>
                mounted && _startup.isCurrent(generation, identity),
            invalidateSession: () => restartHermesRelayAfterFailure(ref.read),
          );
        } else if (!relayState.isLoading) {
          ref.invalidate(hermesRelayLocalDeviceIdProvider);
          ref.invalidate(hermesRelaySessionProvider);
        }
      }

      _resumeCallback = () => resumeHomeShellServices(
        isCurrent: () => mounted && _startup.isCurrent(generation, identity),
        checkPendingBackup: _checkPendingBackup,
        resumeServices: resumeServices,
      );

      lifecycle.setOnResumeCallback(_resumeCallback);

      AppLogger.instance.event(
        LogEvents.syncSchedulerLifecycleOk,
        fields: {
          'operation': LogValue.token('initialize'),
          'entityKind': LogValue.token('sync_scheduler'),
          'lifecycleHook': LogValue.flag(true),
        },
      );
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncSchedulerLifecycleFailed,
        fields: {
          'operation': LogValue.token('initialize'),
          'entityKind': LogValue.token('sync_scheduler'),
        },
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }

  Future<void> _syncSubscriptionStatus() => syncHomeShellSubscriptionStatus(
    () => ref.read(subscriptionSyncServiceProvider).syncStatus(),
  );

  Future<void> _runDowngradeAudit() async {
    try {
      await ref.read(downgradeHandlerProvider).auditCurrentEntitlement();
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.subscriptionDowngradeAuditFailed,
        fields: {
          'operation': LogValue.token('entitlement_audit'),
          'entityKind': LogValue.token('entitlement'),
        },
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }

  /// Record app open for upgrade nudge tracking
  Future<void> _recordAppOpen() async {
    try {
      final nudgeService = ref.read(upgradeNudgeServiceProvider);
      final syncUnlockNudge = ref.read(syncUnlockNudgeServiceProvider);
      await Future.wait([
        nudgeService.recordAppOpen(),
        syncUnlockNudge.recordAppOpen(),
      ]);
      ref.read(syncUnlockNudgeEpochProvider.notifier).bump();
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.settingsAppOpenRecordFailed,
        fields: {
          'operation': LogValue.token('record'),
          'entityKind': LogValue.token('app_open'),
        },
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }

  /// Show upgrade launch prompt if conditions are met.
  /// Skipped when promo is active or an update dialog is already showing.
  Future<void> _checkUpgradeNudge() async {
    try {
      if (ref.read(syncUnlockStateProvider).isUnlockRequired) return;
      // Skip if update dialog is showing
      final updateState = ref.read(updateNotifierProvider);
      if (updateState.hasUpdate) return;

      if (!mounted) return;
      await UpgradeLaunchPrompt.maybeShow(context, ref);
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.settingsUpgradeNudgeFailed,
        fields: {
          'operation': LogValue.token('eligibility_check'),
          'entityKind': LogValue.token('upgrade_prompt'),
        },
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }

  Future<VoidCallback?> _observeReturnOffer() async {
    final update = ref.read(updateNotifierProvider);
    if (update.isChecking ||
        update.isDownloading ||
        update.playAction != null ||
        update.hasUpdate) {
      return null;
    }
    final notifier = ref.read(updateNotifierProvider.notifier);
    final observation = UpdateReturnObservation(notifier);
    try {
      await observation.run(notifier.checkForUpdates);
      final offer = observation.take();
      if (offer == null) return null;
      return () {
        final live = ref.read(updateNotifierProvider);
        if (!live.isChecking &&
            !live.isDownloading &&
            identical(notifier, ref.read(updateNotifierProvider.notifier)) &&
            identical(live.lastResult, offer)) {
          showReturnUpdateDialog(context, ref);
        }
      };
    } finally {
      observation.discard();
    }
  }

  /// Execute a scheduled backup (called by the in-app scheduler)
  Future<void> _executeScheduledBackup() => _backupDispatch.run(
    () => _runForegroundBackup(BackupForegroundMode.desktopCallback),
  );

  Future<void> _checkPendingBackup() {
    final identity = ref.read(localDataIdentityProvider);
    final generation = _startup.generation;
    return checkHomeShellMobileBackup(
      dispatch: _backupDispatch,
      isCurrent: () =>
          mounted &&
          _startup.isCurrent(generation, identity) &&
          _isReadyPartition(identity),
      checkPendingBackup: () =>
          _runForegroundBackup(BackupForegroundMode.homeMobile),
    );
  }

  Future<void> _runForegroundBackup(BackupForegroundMode mode) =>
      runHomeShellForegroundBackup(
        ref: ref,
        engine: _backupEngine,
        lifetime: _backupLifetime,
        mode: mode,
      );

  void _onOnboardingComplete() {
    // OnboardingNotifier already wrote prefs + flipped its own state.
    // Invalidating the FutureProvider drops the cached `false` so our
    // ref.watch below re-reads prefs and sees `true`, which swaps to
    // the home shell and triggers _fireStartupHooks via ref.listen.
    ref.invalidate(onboardingCompletedProvider);
  }

  @override
  Widget build(BuildContext context) =>
      TelemetryChoiceHost(child: _buildScreen(context));

  Widget _buildScreen(BuildContext context) {
    final identity = ref.watch(localDataIdentityProvider);
    final partition = ref.watch(localDataPartitionControllerProvider);
    final access = ref.watch(localDataPartitionAccessProvider);
    _observeStartupBoundary(
      identity: identity,
      partition: partition,
      access: access,
    );
    _startupUpdate.listen();
    // Side-effect: when onboarding flips to completed (either at boot
    // for an already-onboarded user, or after the user finishes the
    // flow), kick off the startup hook pipeline.
    ref.listen<AsyncValue<bool>>(onboardingCompletedProvider, (previous, next) {
      if (_onboardingRetryPending && !next.isLoading) {
        _onboardingRetryPending = false;
        AppLogger.instance.event(
          next.hasError
              ? next.error is TimeoutException
                    ? LogEvents.uiStartupRetryTimedOut
                    : LogEvents.uiStartupRetryFailed
              : LogEvents.uiStartupRetryOk,
          fields: {
            'step': LogValue.token('onboarding'),
            'attempt': LogValue.count(_onboardingAttempts),
            'elapsedMs': LogValue.elapsed(_onboardingRetryWatch.elapsed),
            if (next.hasError)
              'errorCode': LogValue.errorCode(
                next.error is TimeoutException
                    ? AppErrorCode.onboardingReadTimedOut
                    : AppErrorCode.asyncReadFailed,
              ),
            if (next.hasError)
              'errorRuntimeType': LogValue.errorType(next.error),
          },
          error: next.error,
        );
      }
      if (next.whenOrNull(data: (v) => v) == true) _fireStartupHooks();
    });

    if (ref.watch(passwordRecoveryVisibleProvider)) {
      // Recovery never creates a callback route above the lock/identity hosts.
      // A new opaque authority also gets new widget-local secret controllers.
      return _buildCompletedShell(
        context,
        content: PasswordRecoveryScreen(
          key: ObjectKey(ref.watch(passwordRecoveryAuthorityProvider)),
        ),
      );
    }

    return ref
        .watch(onboardingCompletedProvider)
        .when(
          // Blank themed scaffold during initial async read — avoids a flash
          // of the wrong screen.
          loading: () => const Scaffold(),
          error: (e, st) {
            if (e is TimeoutException) {
              AppLogger.instance.event(
                LogEvents.uiOnboardingStatusTimedOut,
                fields: {
                  'entityKind': LogValue.token('onboarding_state'),
                  'errorRuntimeType': LogValue.errorType(e),
                  'errorCode': LogValue.errorCode(
                    AppErrorCode.onboardingReadTimedOut,
                  ),
                },
                error: e,
              );
            } else {
              AppLogger.instance.event(
                LogEvents.uiOnboardingStatusFailed,
                fields: {
                  'operation': LogValue.token('startup_check'),
                  'errorRuntimeType': LogValue.errorType(e),
                  'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
                  'entityKind': LogValue.token('onboarding_state'),
                },
                error: e,
                stackTrace: st,
              );
            }
            return Scaffold(
              backgroundColor: context.chroma.canvas,
              body: StartupRetryBoundary(
                failedAttempts: _onboardingAttempts,
                step: 'onboarding',
                error: e,
                onRetry: () {
                  _onboardingAttempts++;
                  _onboardingRetryPending = true;
                  _onboardingRetryWatch
                    ..reset()
                    ..start();
                  ref.invalidate(onboardingCompletedProvider);
                },
                errorCode: e is TimeoutException
                    ? AppErrorCode.onboardingReadTimedOut
                    : AppErrorCode.asyncReadFailed,
              ),
            );
          },
          data: (completed) {
            if (completed) {
              // ref.listen above fires hooks on the loading→data(true)
              // transition. Calling here too ensures coverage when the
              // initial read returns true synchronously without a transition.
              _fireStartupHooks();
              return _buildCompletedShell(context);
            }
            return OnboardingScreen(onComplete: _onOnboardingComplete);
          },
        );
  }

  Widget _buildCompletedShell(BuildContext context, {Widget? content}) {
    if (_notificationAdmission.pending) content ??= const Scaffold();
    final router = GoRouter.of(context);
    final isHome = widget.location.path == HomeRoute.path;
    final canPop = router.canPop();
    return BackupRestoreCompletionHost(
      child: PendingIdentityActionResumer(
        child: LegacyGuestWorkspaceOffer(
          onUnlockPromptClosed: _startupUpdate.onUnlockPromptClosed,
          child: PopScope<Object?>(
            canPop: content == null && (isHome || canPop),
            onPopInvokedWithResult: (didPop, result) {
              // Recovery Back belongs to its exact leased Close operation.
              if (content == null && !didPop && !isHome) {
                context.go(HomeRoute.path);
              }
            },
            child: Stack(
              fit: StackFit.expand,
              children: [
                // GoRouter still owns this Navigator while recovery covers it.
                // Retain its route stack without painting or admitting input.
                ExcludeSemantics(
                  excluding: content != null,
                  child: ExcludeFocus(
                    excluding: content != null,
                    child: IgnorePointer(
                      ignoring: content != null,
                      child: TickerMode(
                        enabled: content == null,
                        child: Offstage(
                          offstage: content != null,
                          child: widget.child,
                        ),
                      ),
                    ),
                  ),
                ),
                ?content,
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Detaches the shell's lifecycle callbacks during widget disposal.
///
/// The provider container may already be gone during app teardown; the
/// lifecycle service is disposed with it, so that case is only traced.
@visibleForTesting
void detachHomeShellLifecycleCallbacks({
  required AppLifecycleService Function() readLifecycle,
  required LifecycleCallback? pauseCallback,
  required LifecycleCallback? resumeCallback,
}) {
  try {
    final lifecycle = readLifecycle();
    if (pauseCallback != null) lifecycle.clearOnPauseCallback(pauseCallback);
    if (resumeCallback != null) {
      lifecycle.clearOnResumeCallback(resumeCallback);
    }
  } on StateError catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.performanceLifecycleCallbackCleanupTrace,
      fields: {'operation': LogValue.token('home_shell_dispose')},
      error: error,
      stackTrace: stackTrace,
    );
  }
}
