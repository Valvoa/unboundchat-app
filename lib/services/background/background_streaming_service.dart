// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleListener, AppLifecycleState, WidgetsBinding;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
// Hide NotificationVisibility to avoid conflict with flutter_foreground_task
import 'package:flutter_local_notifications/flutter_local_notifications.dart'
    hide NotificationVisibility;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/locale_provider.dart';
import '../../core/database/database.dart' show AgentRun;
import '../../core/database/tables.dart' show AgentRunStatus;
import '../../features/agent/domain/agent_external_action_draft.dart';
import '../../features/agent/data/providers/agent_run_state_provider.dart';
import '../../features/agent/data/repositories/agent_run_repository.dart';
import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../../l10n/app_localizations.dart';
import '../../core/local_data/local_data_identity.dart';

import '../../features/chat/domain/repositories/message_repository.dart'
    show SearchNavigationTarget;
import '../app_lifecycle_service.dart';
import 'streaming_notification_task_handler.dart';
import '../notifications/notification_content_settings.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

@visibleForTesting
abstract interface class ForegroundStreamingTaskClient {
  Future<bool> get isRunning;

  Future<void> setEngineOwner(bool active);

  void setEngineTeardownHandler(Future<bool> Function() handler);

  Future<void> start({
    required String notificationTitle,
    required String notificationText,
    String? cancellationKey,
  });

  Future<void> update({
    required String notificationTitle,
    required String notificationText,
    String? cancellationKey,
  });

  Future<void> stop();
}

typedef NotificationPermissionResolver = Future<bool?> Function();
typedef BackgroundNotificationSink =
    Future<void> Function(
      int id,
      String title,
      String body,
      String? payload,
      NotificationDetails details,
    );

final class _FlutterForegroundStreamingTaskClient
    implements ForegroundStreamingTaskClient {
  const _FlutterForegroundStreamingTaskClient();

  static const _engineChannel = MethodChannel(
    'com.marko.unboundchat/streaming_engine',
  );

  @override
  void setEngineTeardownHandler(Future<bool> Function() handler) {
    _engineChannel.setMethodCallHandler((call) async {
      if (call.method != 'prepareDestroy') throw MissingPluginException();
      return handler();
    });
  }

  @override
  Future<bool> get isRunning => FlutterForegroundTask.isRunningService;

  @override
  Future<void> setEngineOwner(bool active) =>
      _engineChannel.invokeMethod<void>('setOwner', active);

  @override
  Future<void> start({
    required String notificationTitle,
    required String notificationText,
    String? cancellationKey,
  }) async {
    final result = await FlutterForegroundTask.startService(
      notificationTitle: notificationTitle,
      notificationText: notificationText,
      notificationIcon: null,
      notificationButtons: [
        NotificationButton(
          id: cancellationKey == null ? 'cancel' : 'cancel:$cancellationKey',
          text: 'Cancel',
        ),
      ],
      callback: streamingNotificationTaskEntrypoint,
    );
    if (result case ServiceRequestFailure(:final error)) throw error;
  }

  @override
  Future<void> update({
    required String notificationTitle,
    required String notificationText,
    String? cancellationKey,
  }) async {
    final result = await FlutterForegroundTask.updateService(
      notificationTitle: notificationTitle,
      notificationText: notificationText,
      notificationButtons: [
        NotificationButton(
          id: cancellationKey == null ? 'cancel' : 'cancel:$cancellationKey',
          text: 'Cancel',
        ),
      ],
    );
    if (result case ServiceRequestFailure(:final error)) throw error;
  }

  @override
  Future<void> stop() async {
    final result = await FlutterForegroundTask.stopService();
    if (result case ServiceRequestFailure(:final error)) throw error;
  }
}

/// Localized strings for background streaming notifications
class BackgroundStreamingStrings {
  final String processingTitle;
  final String Function(String model) receivingFromModel;
  final String receivingGeneric;
  final String responseReadyTitle;
  final String responseFailedTitle;
  final String Function(String title) responseReadyInChat;
  final String responseReadyGeneric;
  final String responseError;
  final String genericTitle;
  final String genericBody;
  final String channelName;
  final String channelDescription;

  const BackgroundStreamingStrings({
    required this.processingTitle,
    required this.receivingFromModel,
    required this.receivingGeneric,
    required this.responseReadyTitle,
    required this.responseFailedTitle,
    required this.responseReadyInChat,
    required this.responseReadyGeneric,
    required this.responseError,
    this.genericTitle = 'New activity',
    this.genericBody = 'Open UnboundChat to see it.',
    this.channelName = 'AI Response Complete',
    this.channelDescription = 'Notifications when AI responses are ready',
  });

  /// Default English strings (fallback)
  static BackgroundStreamingStrings get defaultStrings =>
      BackgroundStreamingStrings(
        processingTitle: 'Processing AI Response',
        receivingFromModel: (model) => 'Receiving response from $model...',
        receivingGeneric: 'Receiving AI response...',
        responseReadyTitle: 'AI Response Ready',
        responseFailedTitle: 'AI Response Failed',
        responseReadyInChat: (title) => 'Response ready in "$title"',
        responseReadyGeneric: 'Your AI response is ready',
        responseError: 'There was an error processing your request',
      );
}

/// Service to manage background processing for AI streaming requests.
/// Keeps the app alive when in background during active AI conversations.
class BackgroundStreamingService {
  final AppLifecycleService _lifecycle;

  BackgroundStreamingService({
    required AppLifecycleService lifecycle,
    ForegroundStreamingTaskClient foregroundTaskClient =
        const _FlutterForegroundStreamingTaskClient(),
    bool? isAndroid,
    bool? isIOS,
    Future<void> Function()? notificationInitializer,
    NotificationPermissionResolver? notificationPermissionResolver,
    BackgroundNotificationSink? notificationSink,
    FutureOr<NotificationContentVisibility> Function()? contentVisibility,
    String Function()? waitingForApproval,
    AppLocalizations Function()? localizations,
  }) : _localizations =
           localizations ?? (() => lookupAppLocalizations(const Locale('en'))),
       _lifecycle = lifecycle,
       _foregroundTaskClient = foregroundTaskClient,
       _isAndroid = isAndroid ?? Platform.isAndroid,
       _isIOS = isIOS ?? Platform.isIOS,
       _notificationInitializer = notificationInitializer,
       _notificationPermissionResolver = notificationPermissionResolver,
       _notificationSink = notificationSink,
       _waitingForApproval =
           waitingForApproval ??
           (() => lookupAppLocalizations(
             const Locale('en'),
           ).agentPermissionWaitingForConfirmation),
       _contentVisibility =
           contentVisibility ??
           (() => NotificationContentVisibility.showContent) {
    if (_isAndroid) {
      FlutterForegroundTask.initCommunicationPort();
      FlutterForegroundTask.addTaskDataCallback(_onTaskData);
      _foregroundTaskClient.setEngineTeardownHandler(
        () => _serializeLeaseOperation(() async {
          if (ownsEngine || _lifecycle.isInForeground) return false;
          // Fence file owners while this isolate is alive. The first ask only
          // fences; the native holder asks again after its retry interval, so
          // work the fence cancelled can release its locks before death.
          return _lifecycle.prepareEngineDestroy();
        }),
      );
    }
  }

  final ForegroundStreamingTaskClient _foregroundTaskClient;
  final bool _isAndroid;
  final bool _isIOS;
  final String Function() _waitingForApproval;
  final AppLocalizations Function() _localizations;
  Map<int, String> _agentWaits = const {};

  /// Called with `true` when the first lease starts and `false` when the last
  /// one ends, so wait tracking only watches agent runs while a lease is held.
  void Function(bool active)? onLeaseActivityChanged;
  bool _nativeReconciled = false;
  bool _disposed = false;
  bool _engineOwnerReserved = false;

  /// Includes service acquisition before the first Dart lease is registered.
  bool get ownsEngine => _engineOwnerReserved || isStreaming;
  final Future<void> Function()? _notificationInitializer;
  final NotificationPermissionResolver? _notificationPermissionResolver;
  final BackgroundNotificationSink? _notificationSink;
  final FutureOr<NotificationContentVisibility> Function() _contentVisibility;

  // Both plugin clients share the native callback. Forward either callback to
  // one bus so initialization order cannot swallow the other kind of tap.
  static final _tapPayloads = StreamController<String?>.broadcast(sync: true);
  static Stream<String?> get notificationTapPayloads => _tapPayloads.stream;
  static String? _pendingTapPayload;

  static bool get hasPendingChatNotificationTap =>
      messageTargetFromPayload(_pendingTapPayload) != null;

  /// Drops a cold tap when the account owning local row IDs changes.
  static void clearPendingNotificationTap() => _pendingTapPayload = null;

  static bool admitReminderTap(String? payload, int? notificationId) {
    // Legacy reminder row IDs carry no ownership evidence. Other chat
    // notifications use their existing ranges and routing contracts.
    if (notificationId != null &&
        notificationId >= 0x50000000 &&
        notificationId <= 0x5fffffff &&
        (payload?.startsWith('chat:') == true ||
            payload?.startsWith('task:') == true)) {
      AppLogger.instance.event(
        LogEvents.agentReminderOwnershipBlocked,
        fields: {
          'reason': LogValue.token('legacy_tap_unowned'),
          'notificationId': LogValue.number(notificationId),
          'errorCode': LogValue.errorCode(
            AppErrorCode.localDataWorkAdmissionBlocked,
          ),
        },
      );
      return false;
    }
    return true;
  }

  static void handleNotificationPayload(
    String? payload, {
    int? notificationId,
  }) {
    if (!admitReminderTap(payload, notificationId)) return;
    if (!_tapPayloads.hasListener) {
      _pendingTapPayload = payload;
    } else {
      _tapPayloads.add(payload);
    }
  }

  /// Replays a tap received while cold-start services were still loading.
  static void replayPendingNotificationTap() {
    final payload = _pendingTapPayload;
    _pendingTapPayload = null;
    if (payload != null) _tapPayloads.add(payload);
  }

  static SearchNavigationTarget? messageTargetFromPayload(String? payload) {
    if (payload == null) return null;
    final match = RegExp(
      r'^chat:([1-9][0-9]*)(?::([1-9][0-9]*))?$',
    ).firstMatch(payload);
    if (match == null) return null;
    final cid = int.tryParse(match[1]!);
    final mid = match[2] == null ? null : int.tryParse(match[2]!);
    if (cid == null || (match[2] != null && mid == null)) return null;
    return SearchNavigationTarget(conversationId: cid, messageId: mid);
  }

  static int? conversationIdFromPayload(String? payload) {
    return messageTargetFromPayload(payload)?.conversationId;
  }

  bool _isInitialized = false;
  AppLifecycleListener? _permissionLifecycle;
  Future<void>? _permissionRequest;
  bool _permissionResolved = false;
  bool _permissionDeferred = false;
  final _leases = <String, _BackgroundStreamingLeaseState>{};
  static int _notificationSequence = 0;
  String? _legacyStreamingLeaseKey;
  Future<void>? _legacyStreamingStart;
  Future<void> _leaseOperationTail = Future<void>.value();
  final FlutterLocalNotificationsPlugin _notifications =
      FlutterLocalNotificationsPlugin();

  /// Localized strings for notifications (set from UI layer)
  BackgroundStreamingStrings _strings =
      BackgroundStreamingStrings.defaultStrings;

  /// Set localized strings for notifications
  /// Call this from a widget that has access to AppLocalizations
  void setLocalizedStrings(BackgroundStreamingStrings strings) {
    _strings = strings;
  }

  /// Initialize the background service and notifications
  Future<void> initialize() async {
    if (_isInitialized || _disposed) return;

    await _serializeLeaseOperation(() async {
      await _reconcileNativeService();
      if (_isAndroid && !ownsEngine) {
        await _foregroundTaskClient.setEngineOwner(false);
      }
    });

    // Initialize notifications
    await _initializeNotifications();
    if (_disposed) return;

    // Initialize foreground task (Android only)
    if (_isAndroid) {
      FlutterForegroundTask.init(
        androidNotificationOptions: AndroidNotificationOptions(
          channelId: 'ai_streaming_channel',
          channelName: 'AI Response Processing',
          channelDescription:
              'Notification for AI response processing in background',
          channelImportance: NotificationChannelImportance.LOW,
          priority: NotificationPriority.LOW,
          playSound: false,
          enableVibration: false,
          visibility: NotificationVisibility.VISIBILITY_SECRET,
        ),
        iosNotificationOptions: const IOSNotificationOptions(
          showNotification: false,
        ),
        foregroundTaskOptions: ForegroundTaskOptions(
          eventAction: ForegroundTaskEventAction.nothing(),
          autoRunOnBoot: false,
          autoRunOnMyPackageReplaced: false,
          allowWakeLock: true,
          allowWifiLock: true,
        ),
      );
    }

    _isInitialized = true;
    AppLogger.instance.event(
      LogEvents.uiBackgroundStreamingObserved,
      fields: {'phase': LogValue.token('initialized')},
    );
  }

  Future<void> _initializeNotifications() async {
    const androidSettings = AndroidInitializationSettings(
      '@mipmap/ic_launcher',
    );
    const iosSettings = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );

    const initSettings = InitializationSettings(
      android: androidSettings,
      iOS: iosSettings,
    );

    final injectedInitializer = _notificationInitializer;
    if (injectedInitializer != null) {
      await injectedInitializer();
    } else {
      await _notifications.initialize(
        settings: initSettings,
        onDidReceiveNotificationResponse: _onNotificationTapped,
      );
    }

    if (_isAndroid && !_disposed) {
      // WorkManager can start this same engine without an Activity. The plugin
      // uses mainActivity even when permission was already granted; asking
      // here used to strand startup before the outbox drain was installed.
      _permissionLifecycle ??= AppLifecycleListener(
        onResume: () => unawaited(_resolveNotificationPermission()),
      );
      await _resolveNotificationPermission();
    }
  }

  Future<void> _resolveNotificationPermission() {
    if (_disposed || _permissionResolved) return Future<void>.value();
    final active = _permissionRequest;
    if (active != null) return active;
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      if (!_permissionDeferred) {
        _permissionDeferred = true;
        AppLogger.instance.event(
          LogEvents.uiNotificationPermissionObserved,
          fields: {'state': LogValue.token('deferred_until_resumed')},
        );
      }
      return Future<void>.value();
    }
    _permissionDeferred = false;
    late final Future<void> request;
    request = _requestNotificationPermission().whenComplete(() {
      if (identical(_permissionRequest, request)) _permissionRequest = null;
    });
    return _permissionRequest = request;
  }

  Future<void> _requestNotificationPermission() async {
    final watch = Stopwatch()..start();
    AppLogger.instance.event(LogEvents.uiNotificationPermissionStarted);
    try {
      final permission =
          await (_notificationPermissionResolver?.call() ??
              (_isIOS
                  ? _notifications
                        .resolvePlatformSpecificImplementation<
                          IOSFlutterLocalNotificationsPlugin
                        >()
                        ?.requestPermissions(
                          alert: true,
                          badge: true,
                          sound: true,
                        )
                  : _notifications
                        .resolvePlatformSpecificImplementation<
                          AndroidFlutterLocalNotificationsPlugin
                        >()
                        ?.requestNotificationsPermission()) ??
              Future<bool?>.value());
      if (_disposed) return;
      _permissionResolved = true;
      final state = switch (permission) {
        true => 'granted',
        false => 'denied',
        null => 'unknown',
      };
      AppLogger.instance.event(
        LogEvents.uiNotificationPermissionObserved,
        fields: {
          'state': LogValue.token(state),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
      if (permission == false) {
        AppLogger.instance.event(
          LogEvents.uiNotificationPermissionBlocked,
          fields: {'state': LogValue.token('denied')},
        );
      }
    } on Object catch (error) {
      // An Activity may detach between the resumed check and the platform
      // call. Permission is optional for startup, not authority to send. Keep
      // the existing notification setup and retry only on another resume.
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.uiNotificationPermissionTimedOut
            : LogEvents.uiNotificationPermissionDegraded,
        fields: {
          'reason': LogValue.token('request_unavailable'),
          'durationMs': LogValue.elapsed(watch.elapsed),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            AppErrorCode.notificationPermissionUnavailable,
          ),
        },
      );
    }
  }

  void _onNotificationTapped(NotificationResponse response) {
    handleNotificationPayload(response.payload, notificationId: response.id);
  }

  /// Start background mode when AI streaming begins
  Future<void> startStreamingMode({
    String? modelName,
    int? conversationId,
  }) async {
    if (_legacyStreamingLeaseKey != null) return;
    final activeStart = _legacyStreamingStart;
    if (activeStart != null) {
      await activeStart;
      return;
    }
    final key = 'chat:${conversationId ?? 'legacy'}';
    late final Future<void> start;
    start =
        acquireStreamingLease(
              key: key,
              modelName: modelName,
              conversationId: conversationId,
            )
            .then((_) {
              _legacyStreamingLeaseKey = key;
            })
            .whenComplete(() {
              if (identical(_legacyStreamingStart, start)) {
                _legacyStreamingStart = null;
              }
            });
    _legacyStreamingStart = start;
    await start;
  }

  Future<BackgroundStreamingLease> acquireStreamingLease({
    required String key,
    String? modelName,
    int? conversationId,
    String? notificationText,
    Future<void> Function()? onCancel,
    bool userInitiated = false,
  }) async {
    // Ordinary completion permission belongs to Send, never background startup.
    if (_isIOS && userInitiated && !_disposed) {
      await initialize();
      await _resolveNotificationPermission();
    }
    return _serializeLeaseOperation(() async {
      if (_disposed) throw StateError('Background service disposed');
      final existing = _leases[key];
      if (existing != null) {
        existing.refCount += 1;
        return BackgroundStreamingLease._(this, key);
      }

      final cancellationKey = onCancel == null
          ? null
          : (++_notificationSequence).toString();
      final wasStreaming = isStreaming;
      if (_isAndroid) {
        try {
          // Reserve before any async native call: Activity teardown must not
          // destroy the isolate between service start and lease registration.
          _engineOwnerReserved = true;
          // A retirement fence may already be up; this lease keeps the engine.
          _lifecycle.cancelEngineRetirement();
          await _foregroundTaskClient.setEngineOwner(true);
          await _reconcileNativeService();
          final waitKind = _agentWaits[conversationId];
          final text = waitKind != null
              ? agentRunWaitLabel(_localizations(), waitKind)
              : notificationText ??
                    (modelName != null
                        ? _strings.receivingFromModel(modelName)
                        : _strings.receivingGeneric);
          if (wasStreaming) {
            await _foregroundTaskClient.update(
              notificationTitle: _strings.processingTitle,
              notificationText: text,
              cancellationKey: cancellationKey,
            );
          } else {
            await _foregroundTaskClient.start(
              notificationTitle: _strings.processingTitle,
              notificationText: text,
              cancellationKey: cancellationKey,
            );

            AppLogger.instance.event(
              LogEvents.uiForegroundStreamingServiceOk,
              fields: {'state': LogValue.token('started')},
            );
          }
          AppLogger.instance.event(
            LogEvents.uiNotificationDeliveryOk,
            fields: {'surface': LogValue.token('background_streaming')},
          );
        } catch (e, stackTrace) {
          AppLogger.instance.event(
            LogEvents.uiNotificationDeliveryDegraded,
            fields: {'surface': LogValue.token('background_streaming')},
            error: e,
          );
          AppLogger.instance.event(
            e is ServiceTimeoutException
                ? LogEvents.uiActionTimedOut
                : LogEvents.uiForegroundStreamingServiceFailed,
            fields: {
              'action': LogValue.token(wasStreaming ? 'update' : 'start'),
              'reason': LogValue.token(_nativeFailureReason(e)),
              if (_nativeFailureCode(e) case final String code)
                'errorCode': LogValue.errorCode(code),
            },
            error: e,
            stackTrace: stackTrace,
          );
          if (!wasStreaming) await _abandonFailedStart();
          rethrow;
        }
      }
      final firstLease = _leases.isEmpty;
      _leases[key] = _BackgroundStreamingLeaseState(
        conversationId: conversationId,
        modelName: modelName,
        notificationText: notificationText,
        onCancel: onCancel,
        cancellationKey: cancellationKey,
      );
      if (firstLease) onLeaseActivityChanged?.call(true);
      return BackgroundStreamingLease._(this, key);
    });
  }

  /// Update the notification text during streaming
  Future<void> updateStreamingProgress({String? text}) async {
    if (!isStreaming || !_isAndroid) return;

    try {
      await _foregroundTaskClient.update(
        notificationTitle: _strings.processingTitle,
        notificationText: text ?? _strings.receivingGeneric,
        cancellationKey: _displayedLeaseKey,
      );
      AppLogger.instance.event(
        LogEvents.uiNotificationDeliveryOk,
        fields: {'surface': LogValue.token('background_streaming')},
      );
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiNotificationDeliveryDegraded,
        fields: {'surface': LogValue.token('background_streaming')},
        error: e,
      );
      AppLogger.instance.event(
        e is ServiceTimeoutException
            ? LogEvents.uiActionTimedOut
            : LogEvents.uiForegroundStreamingServiceFailed,
        fields: {
          'action': LogValue.token('update'),
          'reason': LogValue.token(_nativeFailureReason(e)),
          if (_nativeFailureCode(e) case final String code)
            'errorCode': LogValue.errorCode(code),
        },
        error: e,
        stackTrace: stackTrace,
      );
      rethrow;
    }
  }

  /// Stop background mode when streaming completes
  Future<void> stopStreamingMode({
    bool showCompletionNotification = true,
    String? conversationTitle,
    bool wasSuccessful = true,
    int? conversationId,
    int? messageId,
  }) async {
    var key = _legacyStreamingLeaseKey;
    final activeStart = _legacyStreamingStart;
    if (key == null && activeStart != null) {
      await activeStart;
      key = _legacyStreamingLeaseKey;
    }
    if (key == null) return;
    await releaseStreamingLease(
      key: key,
      showCompletionNotification: showCompletionNotification,
      conversationTitle: conversationTitle,
      wasSuccessful: wasSuccessful,
      conversationId: conversationId,
      messageId: messageId,
    );
    _legacyStreamingLeaseKey = null;
  }

  Future<void> releaseStreamingLease({
    required String key,
    bool showCompletionNotification = false,
    String? conversationTitle,
    bool wasSuccessful = true,
    int? conversationId,
    int? messageId,
  }) {
    return _serializeLeaseOperation(() async {
      final lease = _leases[key];
      if (lease == null) return;
      if (lease.refCount > 1) {
        lease.refCount -= 1;
        return;
      }

      final completedConversationId = conversationId ?? lease.conversationId;
      if (_leases.length > 1) {
        _leases.remove(key);
        await _refreshLeaseNotification();
        if (showCompletionNotification) {
          await _maybeShowCompletionNotification(
            conversationId: completedConversationId,
            messageId: messageId,
            conversationTitle: conversationTitle,
            wasSuccessful: wasSuccessful,
          );
        }
        return;
      }

      if (_isAndroid) {
        try {
          if (await _foregroundTaskClient.isRunning) {
            await _foregroundTaskClient.stop();
          }
          AppLogger.instance.event(
            LogEvents.uiForegroundStreamingServiceOk,
            fields: {'state': LogValue.token('stopped')},
          );
        } catch (e, stackTrace) {
          AppLogger.instance.event(
            e is ServiceTimeoutException
                ? LogEvents.uiActionTimedOut
                : LogEvents.uiForegroundStreamingServiceFailed,
            fields: {
              'action': LogValue.token('stop'),
              'reason': LogValue.token(_nativeFailureReason(e)),
              if (_nativeFailureCode(e) case final String code)
                'errorCode': LogValue.errorCode(code),
            },
            error: e,
            stackTrace: stackTrace,
            localErrorDetail: true,
          );
          rethrow;
        }
      }
      // Keep the lease until native ownership acknowledges release. A failed
      // reply must remain retryable, even though the service already stopped.
      if (_isAndroid) {
        await bounded(
          _foregroundTaskClient.setEngineOwner(false),
          within: const Duration(seconds: 5),
          onTimeout: LogEvents.uiActionTimedOut,
          onFailure: LogEvents.uiForegroundStreamingServiceFailed,
          fields: {'action': LogValue.token('release_owner')},
        );
        AppLogger.instance.event(
          LogEvents.uiForegroundStreamingServiceOk,
          fields: {'state': LogValue.token('owner_released')},
        );
      }
      _engineOwnerReserved = false;
      _leases.remove(key);
      if (_leases.isEmpty) onLeaseActivityChanged?.call(false);

      if (showCompletionNotification) {
        await _maybeShowCompletionNotification(
          conversationId: completedConversationId,
          messageId: messageId,
          conversationTitle: conversationTitle,
          wasSuccessful: wasSuccessful,
        );
      }
    });
  }

  Future<void> _abandonFailedStart() async {
    try {
      if (await _foregroundTaskClient.isRunning) {
        await _foregroundTaskClient.stop();
      }
      await _foregroundTaskClient.setEngineOwner(false);
      _engineOwnerReserved = false;
    } catch (error, stackTrace) {
      // Preserve the start error, and leave native cleanup debt visible.
      AppLogger.instance.event(
        error is ServiceTimeoutException
            ? LogEvents.uiActionTimedOut
            : LogEvents.uiForegroundStreamingServiceFailed,
        fields: {
          'action': LogValue.token('abandon_start'),
          'reason': LogValue.token(_nativeFailureReason(error)),
          if (_nativeFailureCode(error) case final String code)
            'errorCode': LogValue.errorCode(code),
        },
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _reconcileNativeService() async {
    if (!_isAndroid || _nativeReconciled) return;
    try {
      if (await _foregroundTaskClient.isRunning) {
        await _foregroundTaskClient.stop();
        AppLogger.instance.event(
          LogEvents.uiForegroundStreamingServiceOk,
          fields: {'state': LogValue.token('orphan_stopped')},
        );
      }
      _nativeReconciled = true;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        error is ServiceTimeoutException
            ? LogEvents.uiActionTimedOut
            : LogEvents.uiForegroundStreamingServiceFailed,
        fields: {
          'action': LogValue.token('reconcile'),
          'reason': LogValue.token(_nativeFailureReason(error)),
          if (_nativeFailureCode(error) case final String code)
            'errorCode': LogValue.errorCode(code),
        },
        error: error,
        stackTrace: stackTrace,
      );
      rethrow;
    }
  }

  static String? _nativeFailureCode(Object error) => switch (error) {
    ServiceAlreadyStartedException() ||
    ServiceNotStartedException() ||
    ServiceNotInitializedException() => AppErrorCode.operationInvalidState,
    PlatformException() => AppErrorCode.platformCallFailed,
    MissingPluginException() => AppErrorCode.platformPluginMissing,
    _ => null,
  };

  static String _nativeFailureReason(Object error) => switch (error) {
    ServiceAlreadyStartedException() => 'already_started',
    ServiceNotStartedException() => 'not_started',
    ServiceNotInitializedException() => 'not_initialized',
    ServiceTimeoutException() => 'native_timeout',
    PlatformException() => 'platform_rejected',
    MissingPluginException() => 'engine_channel_unavailable',
    _ => 'native_request_failed',
  };

  /// Retires Dart claims; native engine teardown independently stops the service.
  Future<void> dispose() => _serializeLeaseOperation(() async {
    _disposed = true;
    FlutterForegroundTask.removeTaskDataCallback(_onTaskData);
    _permissionLifecycle?.dispose();
    _permissionLifecycle = null;
    if (_isAndroid && await _foregroundTaskClient.isRunning) {
      await _foregroundTaskClient.stop();
    }
    _leases.clear();
    _legacyStreamingLeaseKey = null;
    if (_isAndroid) await _foregroundTaskClient.setEngineOwner(false);
    _engineOwnerReserved = false;
  });

  Future<void> _setWaitingForApproval(String key, bool waiting) =>
      _serializeLeaseOperation(() async {
        final lease = _leases[key];
        if (lease == null) return;
        lease.waitingForApproval = waiting;
        await _refreshLeaseNotification();
      });

  /// Updates ongoing text from the same persisted waits used by the watchdog.
  Future<void> updateAgentRunWaits(Map<int, String> waits) =>
      _serializeLeaseOperation(() async {
        if (_disposed) return;
        _agentWaits = Map.unmodifiable(waits);
        await _refreshLeaseNotification();
      });

  Future<void> _refreshLeaseNotification() async {
    if (!_isAndroid || _leases.isEmpty) return;
    final active = _leases.values.where(
      (entry) =>
          !entry.waitingForApproval &&
          !_agentWaits.containsKey(entry.conversationId),
    );
    final displayed = active.isEmpty ? _leases.values.last : active.last;
    final waitKind = _agentWaits[displayed.conversationId];
    await updateStreamingProgress(
      text: waitKind != null
          ? agentRunWaitLabel(_localizations(), waitKind)
          : displayed.waitingForApproval
          ? _waitingForApproval()
          : displayed.notificationText ??
                (displayed.modelName == null
                    ? _strings.receivingGeneric
                    : _strings.receivingFromModel(displayed.modelName!)),
    );
  }

  Future<T> _serializeLeaseOperation<T>(Future<T> Function() operation) async {
    final predecessor = _leaseOperationTail;
    final completed = Completer<void>();
    _leaseOperationTail = completed.future;
    await predecessor;
    try {
      return await operation();
    } finally {
      completed.complete();
    }
  }

  Future<void> _maybeShowCompletionNotification({
    required int? conversationId,
    required String? conversationTitle,
    required bool wasSuccessful,
    int? messageId,
  }) async {
    final shouldShowNotification =
        _lifecycle.isInBackground ||
        (conversationId != null &&
            !_lifecycle.isConversationOpen(conversationId));

    if (shouldShowNotification) {
      await _showCompletionNotification(
        conversationId: conversationId,
        messageId: messageId,
        conversationTitle: conversationTitle,
        wasSuccessful: wasSuccessful,
      );
    } else {
      AppLogger.instance.event(
        LogEvents.uiCompletionNotificationTrace,
        fields: {'reason': LogValue.token('conversation_open')},
      );
    }
  }

  /// Show a notification when AI response is complete
  Future<void> _showCompletionNotification({
    int? conversationId,
    String? conversationTitle,
    bool wasSuccessful = true,
    int? messageId,
  }) async {
    // Only show if app is likely in background
    // We check this by seeing if the foreground task was running

    final androidDetails = AndroidNotificationDetails(
      'ai_completion_channel',
      _strings.channelName,
      channelDescription: _strings.channelDescription,
      // The foreground service uses an untagged notice with ID 1000.
      tag: 'chat_completion',
      importance: Importance.high,
      priority: Priority.high,
      playSound: true,
      enableVibration: true,
      autoCancel: true,
    );

    const iosDetails = DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: true,
    );

    final details = NotificationDetails(
      android: androidDetails,
      iOS: iosDetails,
    );

    final anonymous =
        await _contentVisibility() == NotificationContentVisibility.anonymous;
    final title = anonymous
        ? _strings.genericTitle
        : wasSuccessful
        ? _strings.responseReadyTitle
        : _strings.responseFailedTitle;
    final body = anonymous
        ? _strings.genericBody
        : wasSuccessful
        ? conversationTitle != null
              ? _strings.responseReadyInChat(conversationTitle)
              : _strings.responseReadyGeneric
        : _strings.responseError;

    // Only show notification if properly initialized
    if (!_isInitialized) {
      AppLogger.instance.event(
        LogEvents.uiCompletionNotificationBlocked,
        fields: {'reason': LogValue.token('not_initialized')},
      );
      return;
    }

    try {
      // Reserve the lower ID range for chats; agent runs use 0x40000000+.
      // Zero is the replaceable fallback for a completion without a chat.
      final id = conversationId == null ? 0 : 1 + (conversationId % 0x3fffffff);
      final payload = conversationId == null
          ? null
          : messageId == null
          ? 'chat:$conversationId'
          : 'chat:$conversationId:$messageId';
      final injectedSink = _notificationSink;
      if (injectedSink != null) {
        await injectedSink(id, title, body, payload, details);
      } else {
        await _notifications.show(
          id: id,
          title: title,
          body: body,
          notificationDetails: details,
          payload: payload,
        );
      }
      AppLogger.instance.event(
        LogEvents.uiNotificationDeliveryOk,
        fields: {'surface': LogValue.token('background_streaming')},
      );
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiNotificationDeliveryDegraded,
        fields: {'surface': LogValue.token('background_streaming')},
        error: e,
      );
      AppLogger.instance.event(
        LogEvents.uiCompletionNotificationFailed,
        error: e,
        stackTrace: stackTrace,
      );
    }
  }

  /// Check if currently in streaming mode
  bool get isStreaming => _leases.isNotEmpty;

  String? get _displayedLeaseKey {
    if (_leases.isEmpty) return null;
    final active = _leases.entries.where(
      (entry) =>
          !entry.value.waitingForApproval &&
          !_agentWaits.containsKey(entry.value.conversationId),
    );
    final entry = active.isEmpty ? _leases.entries.last : active.last;
    return entry.value.cancellationKey;
  }

  @visibleForTesting
  String? get notificationCancellationAction {
    final key = _displayedLeaseKey;
    return key == null ? null : 'cancel:$key';
  }

  void _onTaskData(Object data) {
    if (data is String && data.startsWith('cancel:')) {
      unawaited(handleNotificationAction(data));
    }
  }

  /// Resolve the exact lease, so a delayed tap cannot cancel a replacement.
  Future<void> handleNotificationAction(String actionId) async {
    if (_disposed || !actionId.startsWith('cancel:')) return;
    final key = actionId.substring(7);
    Future<void> Function()? cancel;
    for (final lease in _leases.values) {
      if (lease.cancellationKey == key) cancel = lease.onCancel;
    }
    if (cancel == null) return;
    AppLogger.instance.event(
      LogEvents.uiNotificationActionObserved,
      fields: {'action': LogValue.token('cancel')},
    );
    final cancelled = await boundedOr<bool>(
      Future.sync(cancel).then((_) => true),
      fallback: false,
      within: const Duration(seconds: 30),
      onFailure: LogEvents.uiForegroundStreamingServiceFailed,
      fields: {'action': LogValue.token('notification_cancel')},
    );
    if (cancelled) {
      AppLogger.instance.event(
        LogEvents.uiForegroundStreamingServiceOk,
        fields: {
          'action': LogValue.token('notification_cancel'),
          'state': LogValue.token('cancelled'),
        },
      );
    }
  }
}

/// Releases one acquired background-streaming claim at most once.
class BackgroundStreamingLease {
  BackgroundStreamingLease._(this._service, this._key);

  final BackgroundStreamingService _service;
  final String _key;
  bool _released = false;

  /// Keeps the live turn protected through its bounded approval deadline.
  Future<void> setWaitingForApproval(bool waiting) =>
      _service._setWaitingForApproval(_key, waiting);

  Future<void> release({
    bool showCompletionNotification = false,
    String? conversationTitle,
    bool wasSuccessful = true,
    int? conversationId,
    int? messageId,
  }) async {
    if (_released) return;
    await _service.releaseStreamingLease(
      key: _key,
      showCompletionNotification: showCompletionNotification,
      conversationTitle: conversationTitle,
      wasSuccessful: wasSuccessful,
      conversationId: conversationId,
      messageId: messageId,
    );
    _released = true;
  }
}

class _BackgroundStreamingLeaseState {
  _BackgroundStreamingLeaseState({
    required this.conversationId,
    required this.modelName,
    required this.notificationText,
    this.onCancel,
    this.cancellationKey,
  });

  final int? conversationId;
  final String? modelName;
  final String? notificationText;
  final Future<void> Function()? onCancel;
  final String? cancellationKey;
  int refCount = 1;
  bool waitingForApproval = false;
}

/// Provider for [BackgroundStreamingService]. Wires the lifecycle dep.
final Provider<BackgroundStreamingService> backgroundStreamingServiceProvider =
    Provider<BackgroundStreamingService>((ref) {
      ref.listen(localDataIdentityProvider, (previous, next) {
        if (previous != next) {
          BackgroundStreamingService.clearPendingNotificationTap();
        }
      });
      final service = BackgroundStreamingService(
        waitingForApproval: () => lookupAppLocalizations(
          ref.read(localeProvider.notifier).getEffectiveLocale(),
        ).agentPermissionWaitingForConfirmation,
        localizations: () => lookupAppLocalizations(
          ref.read(localeProvider.notifier).getEffectiveLocale(),
        ),
        lifecycle: ref.watch(appLifecycleServiceProvider),
        contentVisibility: () =>
            ref.read(notificationContentVisibilityProvider.notifier).current(),
      );
      // Watch agent runs only while a lease keeps the notification visible; an
      // app-lifetime database stream would outlive every screen that needs it.
      ProviderSubscription<AsyncValue<List<AgentRun>>>? runWaits;
      void applyRunWaits(AsyncValue<List<AgentRun>> next) {
        final runs = next.value;
        if (runs == null) return;
        final repository = ref.read(agentRunRepositoryProvider);
        final waits = <int, String>{};
        for (final run in runs) {
          final kind = agentRunWaitKind(
            run,
            repository.decodeMetadata(run.metadata),
          );
          if (kind != null && run.conversationId != null) {
            waits[run.conversationId!] = kind;
          }
        }
        runDetachedAction(
          event: LogEvents.uiForegroundStreamingServiceFailed,
          action: () => service.updateAgentRunWaits(waits),
        );
      }

      service.onLeaseActivityChanged = (active) {
        if (active) {
          runWaits ??= ref.listen(
            agentActiveRunsProvider,
            (_, next) => applyRunWaits(next),
            fireImmediately: true,
          );
          return;
        }
        runWaits?.close();
        runWaits = null;
        runDetachedAction(
          event: LogEvents.uiForegroundStreamingServiceFailed,
          action: () => service.updateAgentRunWaits(const {}),
        );
      };
      ref.onDispose(() {
        unawaited(
          service.dispose().catchError((Object error, StackTrace stack) {
            AppLogger.instance.event(
              error is ServiceTimeoutException
                  ? LogEvents.uiActionTimedOut
                  : LogEvents.uiForegroundStreamingServiceFailed,
              fields: {
                'action': LogValue.token('dispose'),
                'reason': LogValue.token(
                  BackgroundStreamingService._nativeFailureReason(error),
                ),
                if (BackgroundStreamingService._nativeFailureCode(error)
                    case final String code)
                  'errorCode': LogValue.errorCode(code),
              },
              error: error,
              stackTrace: stack,
            );
          }),
        );
      });
      return service;
    });

/// The persisted user wait, including delegated waits projected by the watchdog.
String? agentRunWaitKind(AgentRun run, Map<String, dynamic> metadata) {
  if (run.status != AgentRunStatus.running &&
      run.status != AgentRunStatus.queued) {
    return null;
  }
  if (AgentExternalActionDraftState.fromRunMetadata(
    metadata,
  ).pendingDrafts(now: DateTime.now()).isNotEmpty) {
    return 'confirmation';
  }
  final kind = metadata['userWait'];
  if (const {
    'approval',
    'question',
    'takeover',
    'confirmation',
  }.contains(kind)) {
    return kind as String;
  }
  return switch (run.progressLabel) {
    'waiting_for_permission' => 'approval',
    'waiting_for_feedback' => 'question',
    'waiting_for_browser_recovery' => 'takeover',
    _ => null,
  };
}

/// Content-free ongoing and attention text for a user wait.
String agentRunWaitLabel(AppLocalizations l10n, String kind) => switch (kind) {
  'approval' => l10n.runtimeWaitApproval,
  'question' => l10n.runtimeWaitQuestion,
  'takeover' => l10n.runtimeWaitTakeover,
  'confirmation' => l10n.runtimeWaitConfirmation,
  _ => l10n.agentRunNeedsYou,
};
