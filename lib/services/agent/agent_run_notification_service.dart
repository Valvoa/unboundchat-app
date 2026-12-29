// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import '../../core/navigation/notification_route_admission.dart';

import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:window_manager/window_manager.dart'
    show WindowListener, windowManager;

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/native_dialog_scope.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/config/locale_provider.dart';
import '../../l10n/app_localizations.dart';
import '../../core/database/database.dart';
import '../../core/database/database_provider.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../core/database/tables.dart';
import '../../features/chat/presentation/providers/chat_providers.dart'
    show messageRepositoryProvider;
import '../../features/chat/domain/repositories/message_repository.dart'
    show SearchNavigationTarget;
import '../../features/agent/data/repositories/agent_run_repository.dart';
import '../../features/agent/domain/agent_external_action_draft.dart';
import '../../features/agent/domain/runtime/runtime_run_visibility.dart';
import 'agent_run_notification_ids.dart';
import 'agent_run_notification_settings.dart';
import 'task_reminder_binding.dart';
import '../notifications/agent_notification_action_bridge.dart';
import '../notifications/agent_permission_notification.dart';
import '../notifications/android_notification_action_tokens.dart';
import '../security/app_lock_service.dart';
import 'agent_permission_service.dart';
import '../logging/app_logger.dart';
import '../notifications/notification_content_settings.dart';
import '../background/background_streaming_service.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../logging/startup_zone_errors.dart';
import '../window/window_state_service.dart';

typedef AgentRunNotificationSink =
    Future<void> Function(String title, String body, String payload);

typedef AgentRunMetadataDecoder =
    Map<String, dynamic> Function(String? metadata);

/// Withdraws a shown notification by its stable ID.
typedef AgentRunNotificationCancel = Future<void> Function(int id);

/// IDs of the agent-run notifications still shown, or null when the platform
/// cannot list them reliably.
typedef AgentRunActiveNotificationIds = Future<Iterable<int>?> Function();

/// Stable Windows toast identity. Changing it would orphan activation taps
/// from notifications already registered with Windows.
const agentRunWindowsInitializationSettings = WindowsInitializationSettings(
  appName: 'UnboundChat',
  appUserModelId: 'unboundchat.UnboundChat',
  guid: '551D1A59-7CF7-4189-8106-BA0AC59AFBAB',
);

/// Localized, content-safe copy used by agent-run notifications.
class AgentRunNotificationStrings {
  const AgentRunNotificationStrings({
    required this.finished,
    required this.needsInput,
    required this.failed,
    this.timeCapSummary,
    this.timeCapNoSummary,
    required this.channelName,
    required this.channelDescription,
    this.genericTitle = 'New activity',
    this.genericBody = 'Open UnboundChat to see it.',
  });

  final String genericTitle;
  final String genericBody;
  final String finished;
  final String needsInput;
  final String failed;

  /// Time budget ended with a saved summary.
  final String? timeCapSummary;

  /// Time budget ended without a final answer.
  final String? timeCapNoSummary;
  final String channelName;
  final String channelDescription;

  static const defaults = AgentRunNotificationStrings(
    finished: 'Finished',
    needsInput: 'Needs your input',
    failed: 'Failed',
    channelName: 'Agent runs',
    channelDescription: 'Updates when agent runs finish or need your input',
  );
}

/// Watches persisted agent-run state and notifies only on relevant transitions.
class AgentRunNotificationService with WidgetsBindingObserver {
  AgentRunNotificationService({
    required Stream<List<AgentRun>> runs,
    required AgentRunMetadataDecoder decodeMetadata,
    AgentRunNotificationSink? notify,
    FlutterLocalNotificationsPlugin? notifications,
    this.answerPermission,
    AppLocalizations Function()? localizations,
    Future<bool> Function(int id)? preparePermissionActions,
    bool Function()? permissionActionsAllowed,
    this.permissionActionLabels,
    AgentRunNotificationCancel? cancelNotification,
    AgentRunActiveNotificationIds? activeNotificationIds,
    Stream<String?>? notificationTapPayloads,
    this.resolveMessageTarget,
    this.routeNotification,
    this.resolveTaskTarget,
    this.reminderOwner,
    this.resolveConversationTitle,
    String Function()? untitledTitle,
    bool Function()? isForeground,
    bool Function()? isSupportedPlatform,
    bool Function()? notificationsEnabled,
    FutureOr<NotificationContentVisibility> Function()? contentVisibility,
  }) : _localizations = localizations,
       _preparePermissionActions =
           preparePermissionActions ??
           (Platform.isAndroid
               ? prepareAgentPermissionNotificationActions
               : (_) async => false),
       _permissionActionsAllowed = permissionActionsAllowed ?? (() => true),
       _notifications = notifications ?? FlutterLocalNotificationsPlugin(),
       _runs = runs,
       _untitledTitle =
           untitledTitle ??
           (() => lookupAppLocalizations(const Locale('en')).agentRunUntitled),
       _contentVisibility =
           contentVisibility ??
           (() => NotificationContentVisibility.showContent),
       _decodeMetadata = decodeMetadata,
       _injectedNotify = notify,
       _injectedCancel = cancelNotification,
       _injectedActiveIds = activeNotificationIds,
       _injectedNotificationTapPayloads = notificationTapPayloads,
       _injectedIsForeground = isForeground,
       _notificationsEnabled = notificationsEnabled ?? (() => true),
       _isSupportedPlatform =
           isSupportedPlatform ??
           (() =>
               Platform.isAndroid ||
               Platform.isIOS ||
               Platform.isWindows ||
               Platform.isMacOS ||
               Platform.isLinux);

  /// Resolves already-posted cron payloads that carry only a message ID.
  final Future<SearchNavigationTarget?> Function(int messageId)?
  resolveMessageTarget;

  /// Returns null while the current account graph is unavailable.
  final String? Function()? reminderOwner;

  /// Resolves an owner-bound UUID against the current graph, ignoring the
  /// local ID encoded by the device that originally scheduled the effect.
  final Future<int?> Function(TaskReminderBinding binding)? resolveTaskTarget;

  /// Reads the current title only when a notification is needed.
  final Future<String?> Function(int conversationId)? resolveConversationTitle;

  /// Runs on the live engine and rechecks the exact saved request.
  final Future<bool> Function(AgentPermissionNotificationBinding, bool)?
  answerPermission;
  final Future<bool> Function(int id) _preparePermissionActions;
  final bool Function() _permissionActionsAllowed;
  final ({String allow, String deny}) Function()? permissionActionLabels;
  AgentNotificationActionBridge? _actionBridge;
  bool _disposed = false;

  final String Function() _untitledTitle;
  final Stream<List<AgentRun>> _runs;
  final AgentRunMetadataDecoder _decodeMetadata;
  final AgentRunNotificationSink? _injectedNotify;
  final AgentRunNotificationCancel? _injectedCancel;
  final AgentRunActiveNotificationIds? _injectedActiveIds;
  final Stream<String?>? _injectedNotificationTapPayloads;
  final bool Function()? _injectedIsForeground;
  final bool Function() _notificationsEnabled;
  final FutureOr<NotificationContentVisibility> Function() _contentVisibility;
  final bool Function() _isSupportedPlatform;
  final FlutterLocalNotificationsPlugin _notifications;
  final Map<String, _AgentRunNotificationSnapshot> _snapshots = {};

  /// Runs whose "Needs your input" may still be shown. Every way a request
  /// ends withdraws it from here, wherever the user answered.
  final Set<String> _postedAttention = {};

  /// The request each run's "Needs your input" was last posted for. Leaving
  /// the app posts only requests missing here, so going back and forth does
  /// not repeat one, while the run's next request still gets its own.
  final Map<String, String> _announcedAttention = {};
  final Future<void> Function(Future<void> Function())? routeNotification;

  final StreamController<String> _tappedRunSyncIds =
      StreamController<String>.broadcast(sync: true);

  final _tappedMessageTargets =
      StreamController<SearchNavigationTarget>.broadcast(sync: true);
  Stream<SearchNavigationTarget> get tappedMessageTargets =>
      _tappedMessageTargets.stream;

  final _tappedConversationIds = StreamController<int>.broadcast();

  /// Conversation-only view of [tappedMessageTargets], kept for listeners
  /// that predate message targets. The app shell routes message targets.
  Stream<int> get tappedConversationIds => _tappedConversationIds.stream;
  final _tappedScheduleIds = StreamController<String>.broadcast();
  final _tappedTaskIds = StreamController<int>.broadcast();

  /// Valid saved-task IDs selected from local notifications.
  Stream<String> get tappedScheduleIds => _tappedScheduleIds.stream;

  /// Saved-task IDs selected from reminder notifications.
  Stream<int> get tappedTaskIds => _tappedTaskIds.stream;

  final AppLocalizations Function()? _localizations;

  AgentRunNotificationStrings _strings = AgentRunNotificationStrings.defaults;
  StreamSubscription<List<AgentRun>>? _subscription;
  StreamSubscription<String?>? _notificationTapSubscription;
  AppLifecycleState? _lifecycleState;
  _WindowBlurListener? _windowBlurListener;
  Future<void> _processing = Future<void>.value();
  bool _primed = false;
  Future<void>? _initialization;
  Future<void>? _disposal;
  final Map<int, _AttentionRetraction> _withdrawals = {};
  final Set<int> _pendingCancellations = {};
  Timer? _withdrawalRetry;
  int _withdrawalRetrySeconds = 1;

  void setLocalizedStrings(AgentRunNotificationStrings strings) {
    _strings = strings;
  }

  /// Valid run sync IDs received from local-notification taps.
  ///
  /// The service intentionally exposes IDs only and has no UI dependency.
  Stream<String> get tappedRunSyncIds => _tappedRunSyncIds.stream;

  @visibleForTesting
  Future<void> flushPendingNotifications() => _processing;

  Future<void> initialize() => _initialization ??= _initialize();

  Future<void> _initialize() async {
    if (_disposed || !_isSupportedPlatform()) {
      return;
    }
    _lifecycleState = WidgetsBinding.instance.lifecycleState;
    if (answerPermission != null) {
      _actionBridge ??= AgentNotificationActionBridge(handlePermissionAction);
      _actionBridge!.start();
    }

    await initializeTapRouting();
    if (_disposed) return;

    WidgetsBinding.instance.addObserver(this);
    if (_isDesktop) {
      // A desktop window behind another app stays `resumed`, so leaving is
      // losing focus there, as it is for [_isInForeground].
      windowManager.addListener(
        _windowBlurListener = _WindowBlurListener(_postWaitingOnLeave),
      );
    }
    _subscription = _runs.listen(
      (runs) {
        _processing = _processing.then((_) => _processRuns(runs)).catchError((
          Object error,
          StackTrace stackTrace,
        ) {
          AppLogger.instance.event(
            LogEvents.agentRunNotificationFailed,
            fields: {'phase': LogValue.token('processing')},
            error: error,
            stackTrace: stackTrace,
            localErrorDetail: true,
          );
        });
      },
      onError: (Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          LogEvents.agentRunNotificationFailed,
          fields: {'phase': LogValue.token('watcher')},
          error: error,
          stackTrace: stackTrace,
          localErrorDetail: true,
        );
      },
    );
  }

  Future<void>? _tapInitialization;
  bool _nativeInitializationRefused = false;
  bool _readingLaunchDetails = false;

  /// Capture launch/tap intent before maintenance or run reconciliation.
  Future<void> initializeTapRouting() =>
      _tapInitialization ??= _initializeTapRouting();

  Future<void> _initializeTapRouting() async {
    if (_disposed || !_isSupportedPlatform()) return;
    _notificationTapSubscription =
        (_injectedNotificationTapPayloads ??
                BackgroundStreamingService.notificationTapPayloads)
            .listen(_handleNotificationPayload);

    if (_injectedNotificationTapPayloads == null) {
      BackgroundStreamingService.replayPendingNotificationTap();
    }
    var ready = false;
    final stopwatch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.agentRunNotificationInitializationStarted,
    );
    try {
      if (_injectedNotify == null) {
        await _initializeNotificationsWithRetry();
      }
      ready = !_disposed;
      AppLogger.instance.event(
        ready
            ? LogEvents.agentRunNotificationInitializationOk
            : LogEvents.agentRunNotificationInitializationCancelled,
        fields: {'elapsedMs': LogValue.elapsed(stopwatch.elapsed)},
      );
    } catch (error, stackTrace) {
      final code = _initializationErrorCode(error);
      final timedOut = error is TimeoutException;
      AppLogger.instance.event(
        timedOut
            ? LogEvents.agentRunNotificationInitializationTimedOut
            : LogEvents.agentRunNotificationInitializationFailed,
        fields: {
          'errorCode': LogValue.errorCode(code),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
      // Callers must still disable consumers of the shared plugin. Propagate
      // only the stable cause: native errors can contain cache data or paths.
      Error.throwWithStackTrace(
        timedOut
            ? _NotificationInitializationTimeout(code)
            : _NotificationInitializationFailure(code),
        stackTrace,
      );
    } finally {
      if (!ready) {
        _actionBridge?.dispose();
        await _notificationTapSubscription?.cancel();
        _notificationTapSubscription = null;
      }
    }
  }

  String _initializationErrorCode(Object error) {
    if (error is TimeoutException) {
      return AppErrorCode.agentNotificationInitTimedOut;
    }
    if (_readingLaunchDetails) {
      return AppErrorCode.agentNotificationLaunchDetailsFailed;
    }
    if (_nativeInitializationRefused) {
      return AppErrorCode.agentNotificationInitRefused;
    }
    if (error is MissingPluginException) {
      return AppErrorCode.agentNotificationPluginMissing;
    }
    // In the pinned Linux plugin, cache decoding is the only init stage
    // that propagates these errors; install metadata decoding is swallowed.
    if (Platform.isLinux) {
      if (error is FormatException || error is TypeError) {
        return AppErrorCode.agentNotificationLinuxCacheInvalid;
      }
      if (error is FileSystemException) {
        return AppErrorCode.agentNotificationLinuxCacheUnreadable;
      }
      if (error is SocketException) {
        return AppErrorCode.agentNotificationLinuxBusConnectionFailed;
      }
    }
    return AppErrorCode.agentNotificationInitializationFailed;
  }

  /// The vendored Linux plugin is retry-safe, so one definite
  /// failure there gets a second attempt before every consumer of the shared
  /// plugin is disabled. A timeout's outcome is unknown and a refusal is the
  /// platform's answer, so neither is retried.
  Future<void> _initializeNotificationsWithRetry() async {
    try {
      await runWithErrorSource('notification_signal', _initializeNotifications);
    } catch (error) {
      if (!Platform.isLinux ||
          _disposed ||
          error is TimeoutException ||
          _nativeInitializationRefused) {
        rethrow;
      }
      AppLogger.instance.event(
        LogEvents.agentRunNotificationInitializationDegraded,
        fields: {
          'errorCode': LogValue.errorCode(_initializationErrorCode(error)),
          'errorRuntimeType': LogValue.errorType(error),
          'attempt': LogValue.count(1),
        },
      );
      _readingLaunchDetails = false;
      await runWithErrorSource('notification_signal', _initializeNotifications);
    }
  }

  Future<void> _initializeNotifications() async {
    const settings = InitializationSettings(
      android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      iOS: DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      ),
      macOS: DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      ),
      windows: agentRunWindowsInitializationSettings,
      linux: LinuxInitializationSettings(defaultActionName: 'UnboundChat'),
    );
    final initialized = await _notifications.initialize(
      settings: settings,
      onDidReceiveBackgroundNotificationResponse:
          agentNotificationActionBackground,
      onDidReceiveNotificationResponse: (response) {
        if (response.actionId?.startsWith(
              AgentPermissionNotificationBinding.prefix,
            ) ==
            true) {
          runDetachedAction(
            event: LogEvents.agentRunNotificationFailed,
            action: () =>
                handlePermissionAction(response.actionId!, response.id),
          );
          return;
        }
        BackgroundStreamingService.handleNotificationPayload(
          response.payload,
          notificationId: response.id,
        );
      },
    );

    if (_disposed) return;
    if (initialized == false) {
      _nativeInitializationRefused = true;
      throw StateError('Native notification initialization refused');
    }
    _readingLaunchDetails = true;
    NotificationAppLaunchDetails? launchDetails;
    try {
      launchDetails = await _notifications.getNotificationAppLaunchDetails();
      // log-hygiene: ignore unsupported is an answer here, not a failure.
    } on UnimplementedError {
      // The vendored Linux plugin has no launch-details read: no launch tap.
    }
    if (!_disposed && launchDetails?.didNotificationLaunchApp == true) {
      final response = launchDetails?.notificationResponse;
      if (BackgroundStreamingService.admitReminderTap(
        response?.payload,
        response?.id,
      )) {
        _handleNotificationPayload(response?.payload);
      }
    }
  }

  /// Shared by foreground callbacks and the background-isolate bridge.
  Future<void> handlePermissionAction(String actionId, int? notificationId) {
    final action = AgentPermissionNotificationBinding.parse(actionId);
    if (action == null ||
        notificationId !=
            agentRunAttentionNotificationId(action.binding.runSyncId)) {
      return Future<void>.value();
    }
    _processing = _processing
        .then((_) async {
          if (!_disposed && _permissionActionsAllowed()) {
            await answerPermission?.call(action.binding, action.allow);
          }
          // A known stale refusal also withdraws. A storage error leaves the
          // buttons available to retry instead of implying the answer landed.
          await _retractAttention([
            action.binding.runSyncId,
          ], _AttentionRetraction.resolved);
        })
        .catchError((Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            LogEvents.agentRunNotificationFailed,
            fields: {'phase': LogValue.token('permission_action')},
            error: error,
            stackTrace: stackTrace,
          );
        });
    return _processing;
  }

  void _handleNotificationPayload(String? payload) {
    if (_disposed) return;
    final route = routeNotification;
    if (route == null) {
      unawaited(_dispatchNotificationPayload(payload));
    } else {
      unawaited(route(() => _dispatchNotificationPayload(payload)));
    }
  }

  Future<void> _dispatchNotificationPayload(String? payload) async {
    if (payload?.startsWith('chatReminderV1:') == true ||
        payload?.startsWith('chatReminderV2:') == true) {
      final owner = reminderOwner?.call();
      final id = owner == null
          ? null
          : ChatReminderBinding.target(payload, owner);
      if (id == null) {
        AppLogger.instance.event(
          LogEvents.agentReminderOwnershipBlocked,
          fields: {
            'reason': LogValue.token('tap_owner_mismatch'),
            'errorCode': LogValue.errorCode(
              AppErrorCode.localDataWorkAdmissionBlocked,
            ),
          },
        );
        return;
      }
      if (ChatReminderBinding.parse(payload)!.isTask) {
        if (!_tappedTaskIds.isClosed) _tappedTaskIds.add(id);
        return;
      }
      if (!_tappedConversationIds.isClosed) {
        _tappedConversationIds.add(id);
        _tappedMessageTargets.add(SearchNavigationTarget(conversationId: id));
      }
      return;
    }
    if (payload?.startsWith('taskV2:') == true) {
      final binding = TaskReminderBinding.parse(payload);
      if (binding == null || resolveTaskTarget == null) return;
      _processing = _processing
          .then((_) async {
            if (_disposed) return;
            final id = await resolveTaskTarget!(binding);
            if (!_disposed &&
                id != null &&
                id > 0 &&
                !_tappedTaskIds.isClosed) {
              _tappedTaskIds.add(id);
            }
          })
          .catchError((Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              LogEvents.agentRunNotificationRouteFailed,
              error: error,
              stackTrace: stackTrace,
            );
          });
      await _processing;
      return;
    }
    if (payload != null && payload.startsWith('task:')) {
      final id = int.tryParse(payload.substring(5));
      if (id != null && id > 0 && !_tappedTaskIds.isClosed) {
        _tappedTaskIds.add(id);
      }
      return;
    }
    const schedulePrefix = 'agentSchedule:';
    if (payload != null && payload.startsWith(schedulePrefix)) {
      final id = payload.substring(schedulePrefix.length);
      if (RegExp(r'^[0-9a-fA-F-]{36}$').hasMatch(id) &&
          !_tappedScheduleIds.isClosed) {
        _tappedScheduleIds.add(id);
      }
      return;
    }
    final cron = payload == null
        ? null
        : RegExp(
            r'^agentCron:([A-Za-z0-9_.-]+):([1-9][0-9]*)$',
          ).firstMatch(payload);
    final messageId = cron == null ? null : int.tryParse(cron[2]!);
    if (messageId != null && resolveMessageTarget != null) {
      _processing = _processing
          .then((_) async {
            if (_disposed) return;
            final target = await resolveMessageTarget!(messageId);
            if (!_disposed &&
                target != null &&
                !_tappedMessageTargets.isClosed) {
              _tappedMessageTargets.add(target);
            }
          })
          .catchError((Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              LogEvents.agentRunNotificationRouteFailed,
              error: error,
              stackTrace: stackTrace,
            );
          });
      await _processing;
      return;
    }
    final target = BackgroundStreamingService.messageTargetFromPayload(payload);
    if (target != null && !_tappedConversationIds.isClosed) {
      _tappedConversationIds.add(target.conversationId);
      _tappedMessageTargets.add(target);
      return;
    }
    const prefix = 'agentRun:';
    if (payload == null || !payload.startsWith(prefix)) return;
    final syncId = payload.substring(prefix.length);
    if (syncId.isEmpty ||
        !RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(syncId) ||
        _tappedRunSyncIds.isClosed) {
      return;
    }
    _tappedRunSyncIds.add(syncId);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasOnScreen =
        _lifecycleState == AppLifecycleState.resumed ||
        _lifecycleState == AppLifecycleState.inactive;
    _lifecycleState = state;
    // `inactive` alone keeps the app on screen (notification shade, a call,
    // the app switcher). Returning from `paused` passes `hidden` on its way
    // up, which is not leaving.
    if (wasOnScreen &&
        (state == AppLifecycleState.hidden ||
            state == AppLifecycleState.paused)) {
      _postWaitingOnLeave();
    }
  }

  /// A request that arrived while its card was on screen changed nothing
  /// once the user leaves, so the transition path never posts it.
  void _postWaitingOnLeave() {
    if (_disposed || _ownDesktopDialogHasFocus) return;
    _processing = _processing.then((_) => _postWaitingRequests()).catchError((
      Object error,
      StackTrace stackTrace,
    ) {
      AppLogger.instance.event(
        LogEvents.agentRunNotificationFailed,
        fields: {'phase': LogValue.token('left_app')},
        error: error,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    });
  }

  Future<void> _postWaitingRequests() async {
    // Re-checked here: the user may be back before the queue reaches this.
    if (_disposed || _isInForeground || !_notificationsEnabled()) return;
    for (final MapEntry(key: syncId, value: snapshot) in [
      ..._snapshots.entries,
    ]) {
      if (!snapshot.awaitsInput ||
          _announcedAttention[syncId] == snapshot.attentionIdentity) {
        continue;
      }
      await _deliver(syncId, snapshot, (
        body: _waitingBody(snapshot),
        attention: true,
      ), trigger: 'left_app');
      if (_disposed) return;
    }
  }

  Future<void> _processRuns(List<AgentRun> runs) async {
    final current = <String, _AgentRunNotificationSnapshot>{};
    for (final run in runs) {
      final syncId = run.syncId;
      if (syncId == null || syncId.isEmpty) continue;
      final snapshot = _snapshotFor(run);
      current[syncId] = snapshot;
      // Once answered, the next request is new even if it asks the same.
      if (!snapshot.awaitsInput) _announcedAttention.remove(syncId);
      if (!_primed) continue;

      final previous = _snapshots[syncId];
      if (previous == null) continue;
      // Withdraw before posting, so a new request in the same slot is not
      // hidden by its predecessor's cancel. This also runs in the foreground
      // and with alerts off: answering in the app is the case to clear.
      final retraction = _attentionRetraction(syncId, previous, snapshot);
      if (retraction != null) {
        await _retractAttention([syncId], retraction);
        if (_disposed) return;
      }
      final notice = _noticeFor(previous, snapshot);
      if (notice == null || _isInForeground || !_notificationsEnabled()) {
        continue;
      }

      await _deliver(syncId, snapshot, notice, trigger: 'transition');
      if (_disposed) return;
    }
    if (_primed) {
      // Deleted runs and reset chat data drop out of the watched list. A run
      // can also age out of the window while still waiting; losing its
      // nudge then is the lesser harm, as its approval card remains in-app.
      final removed = [
        for (final syncId in _postedAttention)
          if (!current.containsKey(syncId)) syncId,
      ];
      if (removed.isNotEmpty) {
        await _retractAttention(removed, _AttentionRetraction.runRemoved);
      }
    } else {
      await _retractOrphanedAttention(current);
    }
    if (_disposed) return;
    _snapshots
      ..clear()
      ..addAll(current);
    _announcedAttention.removeWhere(
      (syncId, _) => !current.containsKey(syncId),
    );
    _primed = true;
  }

  /// Hands [notice] to the OS. A request posted on leaving the app shares
  /// this with one seen arriving in the background, so both use the same
  /// slot, channel, text and tap target.
  Future<void> _deliver(
    String syncId,
    _AgentRunNotificationSnapshot snapshot,
    ({String body, bool attention}) notice, {
    required String trigger,
  }) async {
    final attentionId = agentRunAttentionNotificationId(syncId);
    // A timed-out native cancel is still capable of deleting this slot.
    // Keep the new request pending until the actual operation settles.
    if (notice.attention && _pendingCancellations.contains(attentionId)) return;
    final run = snapshot.run;
    try {
      final conversationTitle = run.conversationId == null
          ? null
          : await resolveConversationTitle?.call(run.conversationId!);
      if (_disposed) return;
      final currentTitle = _sanitizedTitle(conversationTitle ?? '');
      final storedTitle = _sanitizedTitle(run.title);
      final title = currentTitle.isNotEmpty
          ? currentTitle
          : storedTitle.isNotEmpty
          ? storedTitle
          : _untitledTitle();
      final anonymous =
          await _contentVisibility() == NotificationContentVisibility.anonymous;
      if (_disposed) return;
      final payload =
          run.conversationId != null && run.assistantMessageId != null
          ? 'chat:${run.conversationId}:${run.assistantMessageId}'
          : 'agentRun:$syncId';
      final injectedNotify = _injectedNotify;
      if (injectedNotify != null) {
        await injectedNotify(
          anonymous ? _strings.genericTitle : title,
          anonymous ? _strings.genericBody : notice.body,
          payload,
        );
      } else {
        await _showNotification(
          notice.attention
              ? agentRunAttentionNotificationId(syncId)
              : agentRunOutcomeNotificationId(syncId),
          anonymous ? _strings.genericTitle : title,
          anonymous ? _strings.genericBody : notice.body,
          payload,
          permission: notice.attention ? snapshot.permissionBinding : null,
        );
      }
      if (_disposed) return;
      if (notice.attention) {
        // A confirmed replacement supersedes failed, settled cleanup debt.
        _withdrawals.remove(attentionId);
        _postedAttention.add(syncId);
        _announcedAttention[syncId] = snapshot.attentionIdentity;
      }
      AppLogger.instance.event(
        LogEvents.uiNotificationDeliveryOk,
        fields: {
          'surface': LogValue.token('agent_run'),
          'trigger': LogValue.token(trigger),
        },
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiNotificationDeliveryDegraded,
        fields: {
          'surface': LogValue.token('agent_run'),
          'trigger': LogValue.token(trigger),
        },
        error: error,
      );
      AppLogger.instance.event(
        LogEvents.agentRunNotificationFailed,
        fields: {'phase': LogValue.token('show')},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Why the run's shown "Needs your input" no longer applies, if it doesn't.
  _AttentionRetraction? _attentionRetraction(
    String syncId,
    _AgentRunNotificationSnapshot previous,
    _AgentRunNotificationSnapshot current,
  ) {
    if (!_postedAttention.contains(syncId)) return null;
    // A finished run's outcome replaces the request, even while confirmable
    // drafts outlive it.
    if (previous.isActive && !current.isActive) {
      return _AttentionRetraction.ended;
    }
    if (!current.awaitsInput) return _AttentionRetraction.resolved;
    if (previous.conversationId != null && current.conversationId == null) {
      return _AttentionRetraction.chatDeleted;
    }
    return null;
  }

  /// On the first emission, clears requests left by an earlier process or
  /// service instance for runs that no longer wait, and adopts those that
  /// still do so their resolution withdraws them.
  Future<void> _retractOrphanedAttention(
    Map<String, _AgentRunNotificationSnapshot> runs,
  ) async {
    final waiting = <int>{};
    for (final MapEntry(key: syncId, value: snapshot) in runs.entries) {
      if (!snapshot.awaitsInput) continue;
      _postedAttention.add(syncId);
      waiting.add(agentRunAttentionNotificationId(syncId));
    }
    if (_cancelNotification == null) return;
    final listActive = _activeNotificationIds;
    final shown = listActive == null
        ? null
        : await boundedOr<Iterable<int>?>(
            Future<Iterable<int>?>.sync(listActive),
            fallback: null,
            within: InteractionBudgets.storage,
            onFailure: LogEvents.agentRunNotificationCleanupDegraded,
            fields: {'phase': LogValue.token('list')},
          );
    if (_disposed) return;
    if (shown != null) {
      await _cancelAttentionIds([
        for (final id in shown.toSet())
          if (isAgentRunAttentionNotificationId(id) && !waiting.contains(id))
            id,
      ], _AttentionRetraction.orphaned);
      return;
    }
    // Unlisted platforms withdraw by run: this misses deleted runs but still
    // clears every watched run that no longer waits.
    await _cancelAttentionIds([
      for (final MapEntry(key: syncId, value: snapshot) in runs.entries)
        if (!snapshot.awaitsInput) agentRunAttentionNotificationId(syncId),
    ], _AttentionRetraction.unlistedSweep);
  }

  Future<void> _retractAttention(
    List<String> syncIds,
    _AttentionRetraction reason,
  ) async {
    if (_cancelNotification == null) {
      _postedAttention.removeAll(syncIds);
      return;
    }
    await _cancelAttentionIds([
      for (final syncId in syncIds) agentRunAttentionNotificationId(syncId),
    ], reason);
  }

  Future<void> _cancelAttentionIds(
    List<int> ids,
    _AttentionRetraction reason, {
    bool retry = false,
  }) async {
    final cancel = _cancelNotification;
    if (cancel == null || ids.isEmpty || _disposed) return;
    for (final id in ids) {
      if (_disposed) return;
      if (_pendingCancellations.contains(id) ||
          (!retry && _withdrawals.containsKey(id))) {
        continue;
      }
      _withdrawals[id] = reason;
      _pendingCancellations.add(id);
      await boundedOr<bool>(
        Future<void>.sync(() => cancel(id))
            .then((_) {
              _withdrawals.remove(id);
              _postedAttention.removeWhere(
                (syncId) => agentRunAttentionNotificationId(syncId) == id,
              );
              AppLogger.instance.event(
                LogEvents.agentRunNotificationRetractOk,
                fields: {
                  'reason': LogValue.name(reason),
                  'count': LogValue.count(1),
                },
              );
              return true;
            })
            .whenComplete(() => _pendingCancellations.remove(id)),
        fallback: false,
        within: InteractionBudgets.storage,
        onFailure: LogEvents.agentRunNotificationCleanupDegraded,
        fields: {'phase': LogValue.token('retract')},
      );
    }
    _scheduleWithdrawalRetry();
  }

  void _scheduleWithdrawalRetry() {
    if (_disposed || _withdrawalRetry != null) return;
    if (_withdrawals.isEmpty) {
      _withdrawalRetrySeconds = 1;
      return;
    }
    _withdrawalRetry = Timer(Duration(seconds: _withdrawalRetrySeconds), () {
      _withdrawalRetry = null;
      _processing = _processing
          .then((_) async {
            if (_disposed) return;
            for (final entry in [..._withdrawals.entries]) {
              await _cancelAttentionIds([entry.key], entry.value, retry: true);
            }
            // A new request may have been deferred behind an unsettled cancel.
            await _postWaitingRequests();
            _scheduleWithdrawalRetry();
          })
          .catchError((Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              LogEvents.agentRunNotificationCleanupDegraded,
              fields: {
                'phase': LogValue.token('retry'),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.boundedOperationFailed,
                ),
                'errorRuntimeType': LogValue.errorType(error),
              },
              error: error,
              stackTrace: stackTrace,
            );
            _scheduleWithdrawalRetry();
          });
    });
    _withdrawalRetrySeconds = _withdrawalRetrySeconds < 16
        ? _withdrawalRetrySeconds * 2
        : 30;
  }

  /// An injected sink owns delivery; without a matching cancel hook there is
  /// nothing of the platform's to withdraw.
  AgentRunNotificationCancel? get _cancelNotification =>
      _injectedCancel ??
      (_injectedNotify == null ? _cancelPlatformNotification : null);

  AgentRunActiveNotificationIds? get _activeNotificationIds =>
      _injectedActiveIds ??
      (_injectedNotify == null ? _listPlatformNotificationIds : null);

  Future<void> _cancelPlatformNotification(int id) =>
      _notifications.cancel(id: id);

  Future<Iterable<int>?> _listPlatformNotificationIds() async {
    // Linux cannot list and Windows lists only MSIX installs, so an empty
    // answer there would hide orphans rather than prove there are none.
    if (!(Platform.isAndroid || Platform.isIOS || Platform.isMacOS)) {
      return null;
    }
    final active = await _notifications.getActiveNotifications();
    return [
      for (final notification in active)
        if (notification.id case final id?)
          // Only Android reports channels; iOS and macOS IDs are app-wide.
          if (notification.channelId == null ||
              notification.channelId == agentRunNotificationChannelId)
            id,
    ];
  }

  _AgentRunNotificationSnapshot _snapshotFor(AgentRun run) {
    final metadata = _decodeMetadata(run.metadata);
    final hasPendingConfirmation =
        AgentExternalActionDraftState.fromRunMetadata(
          metadata,
        ).pendingDrafts(now: DateTime.now()).isNotEmpty;
    return _AgentRunNotificationSnapshot(
      run: run,
      status: run.status,
      statusReason: metadata['statusReason']?.toString(),
      conversationId: run.conversationId,
      progressLabel: run.progressLabel,
      waitKind: hasPendingConfirmation
          ? 'confirmation'
          : agentRunWaitKind(run, metadata),
      hasPendingConfirmation: hasPendingConfirmation,
      permissionBinding: AgentPermissionNotificationBinding.fromRun(
        run,
        metadata,
      ),
      notifiesOnFinish: runtimeV2RunMayNotify(
        runType: run.runType,
        metadata: metadata,
        finished: true,
      ),
      notifiesOnAttention: runtimeV2RunMayNotify(
        runType: run.runType,
        metadata: metadata,
        finished: false,
      ),
    );
  }

  ({String body, bool attention})? _noticeFor(
    _AgentRunNotificationSnapshot previous,
    _AgentRunNotificationSnapshot current,
  ) {
    if (previous.isActive &&
        (current.status == AgentRunStatus.completed ||
            current.status == AgentRunStatus.failed) &&
        (current.statusReason == 'timeCapSummary' ||
            current.statusReason == 'timeCapNoSummary' ||
            current.statusReason == 'budgetExhausted' ||
            current.statusReason == 'watchdogSettled')) {
      final fallback = lookupAppLocalizations(const Locale('en'));
      final body =
          current.status == AgentRunStatus.completed &&
              current.statusReason != 'timeCapNoSummary'
          ? _strings.timeCapSummary ?? fallback.runtimeActivityTimeCapSummary
          : _strings.timeCapNoSummary ?? fallback.agentRuntimeTimeCapNoSummary;
      return current.notifiesOnFinish ? (body: body, attention: false) : null;
    }
    if (previous.isActive && current.status == AgentRunStatus.completed) {
      return current.notifiesOnFinish
          ? (body: _strings.finished, attention: false)
          : null;
    }
    if (previous.isActive && current.status == AgentRunStatus.failed) {
      return current.notifiesOnFinish
          ? (body: _strings.failed, attention: false)
          : null;
    }
    // Asking only while the run can still take the answer keeps every shown
    // request withdrawable by [_attentionRetraction].
    if (current.awaitsInput &&
        current.attentionIdentity != previous.attentionIdentity) {
      return (body: _waitingBody(current), attention: true);
    }
    return null;
  }

  String _waitingBody(_AgentRunNotificationSnapshot snapshot) {
    final l10n = _localizations?.call();
    final kind = snapshot.waitKind;
    return l10n == null || kind == null
        ? _strings.needsInput
        : agentRunWaitLabel(l10n, kind);
  }

  // Native picker/save dialogs take window focus while the user remains in
  // our flow. Hidden/paused still means the app really left the screen.
  bool get _ownDesktopDialogHasFocus =>
      _isDesktop &&
      NativeDialogScope.isActive &&
      _lifecycleState != AppLifecycleState.hidden &&
      _lifecycleState != AppLifecycleState.paused &&
      _lifecycleState != AppLifecycleState.detached;

  bool get _isInForeground =>
      _ownDesktopDialogHasFocus ||
      (_injectedIsForeground?.call() ??
          (_isDesktop
              ? WindowStateService.isFocused
              : _lifecycleState == AppLifecycleState.resumed));

  static bool get _isDesktop =>
      Platform.isWindows || Platform.isMacOS || Platform.isLinux;

  String _sanitizedTitle(String title) {
    return title
        .replaceAll(RegExp(r'[\x00-\x1F\x7F]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  Future<void> _showNotification(
    int id,
    String title,
    String body,
    String payload, {
    AgentPermissionNotificationBinding? permission,
  }) async {
    final buttonsSafe =
        answerPermission != null &&
        permission != null &&
        _permissionActionsAllowed() &&
        await _preparePermissionActions(id) &&
        !_disposed &&
        _permissionActionsAllowed();
    if (_disposed) return;
    final l10n = lookupAppLocalizations(const Locale('en'));
    final labels =
        permissionActionLabels?.call() ??
        (
          allow: l10n.agentPermissionAllowForTask,
          deny: l10n.agentPermissionDeny,
        );
    final androidDetails = AndroidNotificationDetails(
      agentRunNotificationChannelId,
      _strings.channelName,
      channelDescription: _strings.channelDescription,
      importance: Importance.high,
      priority: Priority.high,
      autoCancel: true,
      actions: !buttonsSafe
          ? null
          : [
              AndroidNotificationAction(
                permission.actionId(allow: true),
                labels.allow,
                showsUserInterface: false,
                cancelNotification: false,
              ),
              AndroidNotificationAction(
                permission.actionId(allow: false),
                labels.deny,
                showsUserInterface: false,
                cancelNotification: false,
              ),
            ],
    );
    const iosDetails = DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: true,
    );
    const windowsDetails = WindowsNotificationDetails(
      duration: WindowsNotificationDuration.short,
    );
    await _notifications.show(
      id: id,
      title: title,
      body: body,
      notificationDetails: NotificationDetails(
        android: androidDetails,
        iOS: iosDetails,
        macOS: iosDetails,
        windows: windowsDetails,
        linux: const LinuxNotificationDetails(),
      ),
      payload: payload,
    );
  }

  Future<void> dispose() => _disposal ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    _withdrawalRetry?.cancel();
    _withdrawalRetry = null;
    _actionBridge?.dispose();
    WidgetsBinding.instance.removeObserver(this);
    if (_windowBlurListener case final listener?) {
      windowManager.removeListener(listener);
      _windowBlurListener = null;
    }
    await _subscription?.cancel();
    await _notificationTapSubscription?.cancel();
    await _processing;
    await _tappedRunSyncIds.close();
    await _tappedConversationIds.close();
    await _tappedMessageTargets.close();
    await _tappedScheduleIds.close();
    await _tappedTaskIds.close();
  }
}

// Preserve the existing thrown-failure contract for consumers sharing the
// plugin, while preventing native error details reaching outer startup logs.
final class _NotificationInitializationFailure extends StateError
    with LoggableError {
  _NotificationInitializationFailure(this.errorCode) : super(errorCode);

  @override
  final String errorCode;
}

final class _NotificationInitializationTimeout extends TimeoutException
    with LoggableError {
  _NotificationInitializationTimeout(this.errorCode) : super(errorCode);

  @override
  final String errorCode;
}

class _AgentRunNotificationSnapshot {
  const _AgentRunNotificationSnapshot({
    required this.run,
    required this.status,
    required this.statusReason,
    required this.conversationId,
    required this.progressLabel,
    required this.waitKind,
    required this.hasPendingConfirmation,
    required this.notifiesOnFinish,
    required this.notifiesOnAttention,
    this.permissionBinding,
  });

  /// The row this was read from; posting on leaving the app needs its chat
  /// and title.
  final AgentRun run;
  final AgentRunStatus status;
  final String? statusReason;

  /// Cleared when the run's chat is deleted; the run itself is kept.
  final int? conversationId;
  final String? progressLabel;
  final String? waitKind;
  final bool hasPendingConfirmation;

  /// False for v2 turns that used no tools (plain chat answers) and for
  /// background learning runs (D15, §5.2).
  final bool notifiesOnFinish;

  /// False for background learning runs, which never ask the user directly.
  final bool notifiesOnAttention;
  final AgentPermissionNotificationBinding? permissionBinding;

  String get attentionIdentity =>
      '${attentionState.name}:'
      '${permissionBinding?.requestDigest}:${permissionBinding?.requestedAt}';

  bool get isActive =>
      status == AgentRunStatus.queued || status == AgentRunStatus.running;

  /// Whether the user can still answer the run. Every wait ends with the run:
  /// a draft may still be pending after it, but nothing can confirm it.
  bool get awaitsInput {
    if (!notifiesOnAttention || status == AgentRunStatus.cancelled) {
      return false;
    }
    return switch (attentionState) {
      _AgentRunAttentionState.none => false,
      _ => isActive,
    };
  }

  _AgentRunAttentionState get attentionState {
    if (hasPendingConfirmation) {
      return _AgentRunAttentionState.confirmation;
    }
    return switch (waitKind) {
      'approval' => _AgentRunAttentionState.permission,
      'question' => _AgentRunAttentionState.feedback,
      'takeover' => _AgentRunAttentionState.browserRecovery,
      'confirmation' => _AgentRunAttentionState.confirmation,
      _ => _AgentRunAttentionState.none,
    };
  }
}

/// Reports the desktop window losing focus.
class _WindowBlurListener with WindowListener {
  _WindowBlurListener(this._onBlur);

  final VoidCallback _onBlur;

  @override
  void onWindowBlur() => _onBlur();
}

enum _AgentRunAttentionState {
  none,
  permission,
  feedback,
  browserRecovery,
  confirmation,
}

/// Why a shown "Needs your input" was withdrawn; logged as a token.
enum _AttentionRetraction {
  /// Answered in the app or from the notification, or the wait expired.
  resolved,

  /// The run completed, failed or was cancelled.
  ended,

  /// The run's chat was deleted.
  chatDeleted,

  /// The run left the watched list (deleted, or chat data reset).
  runRemoved,

  /// Found shown at startup for a run that no longer waits.
  orphaned,

  /// Startup on a platform that cannot list shown notifications.
  unlistedSweep,
}

/// Resolves portable UUID ownership against the current graph; an old local
/// numeric ID in a native payload never selects a different restored task.
Future<int?> resolveTaskReminderTarget(
  AppDatabase database,
  TaskReminderBinding binding, {
  required bool Function() isCurrent,
}) async {
  if (!isCurrent() ||
      binding.owner !=
          TaskReminderBinding.ownerFor(database.localDataIdentity)) {
    return null;
  }
  final task = await (database.select(
    database.tasks,
  )..where((t) => t.taskUuid.equals(binding.taskUuid))).getSingleOrNull();
  if (!isCurrent() || task == null || task.isDeleted) return null;
  return task.id;
}

final agentRunNotificationServiceProvider =
    Provider<AgentRunNotificationService>((ref) {
      final repository = ref.watch(agentRunRepositoryProvider);
      final messages = ref.watch(messageRepositoryProvider);
      final database = ref.watch(databaseProvider);
      final admission = ref.watch(localDataWorkAdmissionBarrierProvider);
      final generation = admission.graphGeneration;
      bool currentTaskGraph() {
        if (!ref.mounted || admission.graphGeneration != generation) {
          return false;
        }
        final partition = ref.read(localDataPartitionControllerProvider);
        return partition.isReady &&
            partition.activeIdentity == database.localDataIdentity;
      }

      bool actionsAllowed() {
        if (!currentTaskGraph()) return false;
        final lock = ref.read(appLockServiceProvider);
        // The plugin cannot authenticate a background Android action. A device
        // unlock also cannot satisfy our separate app PIN, so keep these in-app.
        return lock.isResolved && !lock.settings.isEnabled;
      }

      var notificationsEnabled = ref.read(agentRunNotificationsEnabledProvider);
      ref.listen<bool>(agentRunNotificationsEnabledProvider, (_, enabled) {
        notificationsEnabled = enabled;
      });
      final service = AgentRunNotificationService(
        routeNotification: ref.read(notificationRouteAdmissionProvider).run,
        reminderOwner: () => currentTaskGraph()
            ? TaskReminderBinding.ownerFor(database.localDataIdentity)
            : null,
        runs: repository.watchRecentRuns(limit: 20),
        localizations: () => lookupAppLocalizations(
          ref.read(localeProvider.notifier).getEffectiveLocale(),
        ),
        untitledTitle: () => lookupAppLocalizations(
          ref.read(localeProvider.notifier).getEffectiveLocale(),
        ).agentRunUntitled,
        resolveConversationTitle: (id) async {
          if (!currentTaskGraph()) {
            throw const LocalDataWorkAdmissionException();
          }
          // Read the local row directly: the conversation repository builds
          // the cloud-sync graph, which must not start just to title a toast.
          final conversation = await (database.select(
            database.conversations,
          )..where((row) => row.id.equals(id))).getSingleOrNull();
          if (!currentTaskGraph()) {
            throw const LocalDataWorkAdmissionException();
          }
          return conversation?.isDeleted == false ? conversation!.title : null;
        },
        resolveMessageTarget: (id) async {
          final message = await messages.getMessage(id);
          if (message == null || message.isDeleted) return null;
          return SearchNavigationTarget(
            conversationId: message.conversationId,
            messageId: message.id,
          );
        },
        resolveTaskTarget: (binding) => resolveTaskReminderTarget(
          database,
          binding,
          isCurrent: currentTaskGraph,
        ),
        permissionActionsAllowed: actionsAllowed,
        permissionActionLabels: () {
          final l10n = lookupAppLocalizations(
            ref.read(localeProvider.notifier).getEffectiveLocale(),
          );
          return (
            allow: l10n.agentPermissionAllowForTask,
            deny: l10n.agentPermissionDeny,
          );
        },
        answerPermission: (binding, allow) async {
          if (!currentTaskGraph() || !actionsAllowed()) return false;
          final lease = admission.acquire(database.localDataIdentity);
          try {
            return await answerAgentPermissionNotification(
              database: database,
              repository: repository,
              permissions: ref.read(agentPermissionServiceProvider),
              binding: binding,
              allow: allow,
              isCurrent: currentTaskGraph,
              actionsAllowed: actionsAllowed,
            );
          } finally {
            lease.release();
          }
        },
        decodeMetadata: repository.decodeMetadata,
        notificationsEnabled: () => notificationsEnabled,
        contentVisibility: () =>
            ref.read(notificationContentVisibilityProvider.notifier).current(),
      );
      ref.onDispose(() {
        runDetachedAction(
          event: LogEvents.agentRunNotificationCleanupDegraded,
          within: InteractionBudgets.storage,
          action: service.dispose,
        );
      });
      return service;
    });
