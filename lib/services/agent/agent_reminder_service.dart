// SPDX-License-Identifier: MIT
import '../../core/storage/shared_secure_storage.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../notifications/notification_content_settings.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

import '../background/background_streaming_service.dart';
import '../notifications/android_notification_schedule.dart';
import '../notifications/agent_notification_action_bridge.dart';
import 'agent_run_notification_service.dart'
    show agentRunWindowsInitializationSettings;
import 'task_reminder_binding.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// A reminder request the device cannot honour, with a code and a hint for the model.
class AgentReminderException implements Exception {
  const AgentReminderException(this.code, this.hint);
  final String code;
  final String hint;
}

/// Schedules, lists and cancels agent reminders as local notifications.
class AgentReminderService {
  AgentReminderService({
    required this.channelName,
    this.owner = _guestOwner,
    this.receiptStorage = SharedSecureStorage.standard,
    this.contentVisibility = _showContent,
    this.genericCopy,
    required this.channelDescription,
    FlutterLocalNotificationsPlugin? notifications,
    TargetPlatform? platform,
    DateTime Function()? clock,
    bool Function()? enabled,
    Future<bool?> Function()? requestNotificationPermission,
    Future<bool?> Function()? notificationPermissionStatus,
  }) : _notifications = notifications ?? FlutterLocalNotificationsPlugin(),
       _platform = platform ?? defaultTargetPlatform,
       _clock = clock ?? DateTime.now,
       _enabled = enabled ?? (() => true),
       _requestNotificationPermission = requestNotificationPermission,
       _notificationPermissionStatus = notificationPermissionStatus;

  static String _guestOwner() => 'guest';
  static Future<NotificationContentVisibility> _showContent() async =>
      NotificationContentVisibility.showContent;
  final FlutterSecureStorage receiptStorage;
  String _receiptKey(String account, int id) =>
      'unboundchat.$account.reminder_receipt_v2.$id';

  final String Function() owner;
  final Future<NotificationContentVisibility> Function() contentVisibility;
  final ({String title, String body}) Function()? genericCopy;

  Future<({String title, String body})> deliveryCopy(
    String title,
    String body,
  ) async {
    final anonymous =
        await contentVisibility() == NotificationContentVisibility.anonymous;
    AppLogger.instance.event(
      LogEvents.agentReminderPrivacyObserved,
      fields: {'anonymous': LogValue.flag(anonymous)},
    );
    if (anonymous) return genericCopy!();
    return (title: title, body: body);
  }

  void _reportRetiredOwner() {
    AppLogger.instance.event(
      LogEvents.agentReminderOwnershipBlocked,
      fields: {
        'reason': LogValue.token('account_changed'),
        'errorRuntimeType': LogValue.errorType(
          const AgentReminderException('conversation_unavailable', ''),
        ),
        'errorCode': LogValue.errorCode(
          AppErrorCode.localDataWorkAdmissionBlocked,
        ),
      },
    );
  }

  static const firstId = 0x50000000;
  static const lastId = 0x5fffffff;
  static const channelId = 'agent_reminders';

  final FlutterLocalNotificationsPlugin _notifications;
  final String Function() channelName;
  final String Function() channelDescription;
  final TargetPlatform _platform;
  final DateTime Function() _clock;
  final bool Function() _enabled;
  final Future<bool?> Function()? _requestNotificationPermission;
  final Future<bool?> Function()? _notificationPermissionStatus;
  bool _initialized = false;

  bool get supportsScheduling =>
      _platform == TargetPlatform.android ||
      _platform == TargetPlatform.iOS ||
      _platform == TargetPlatform.macOS ||
      _platform == TargetPlatform.windows;

  bool get supportsImmediate =>
      supportsScheduling || _platform == TargetPlatform.linux;

  Future<void> _initialize() async {
    if (_initialized) return;
    tz_data.initializeTimeZones();
    try {
      final initialized = await _notifications.initialize(
        settings: const InitializationSettings(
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
        ),
        onDidReceiveBackgroundNotificationResponse:
            agentNotificationActionBackground,
        onDidReceiveNotificationResponse: (response) =>
            BackgroundStreamingService.handleNotificationPayload(
              response.payload,
              notificationId: response.id,
            ),
      );
      if (initialized == false) {
        throw const AgentReminderException(
          'unsupported_on_platform',
          'Device notifications are unavailable.',
        );
      }
    } on MissingPluginException {
      throw const AgentReminderException(
        'unsupported_on_platform',
        'Device notifications are unavailable.',
      );
    }
    _initialized = true;
  }

  NotificationDetails get _details => NotificationDetails(
    android: AndroidNotificationDetails(
      channelId,
      channelName(),
      channelDescription: channelDescription(),
      importance: Importance.high,
      priority: Priority.high,
    ),
    iOS: const DarwinNotificationDetails(),
    macOS: const DarwinNotificationDetails(),
    windows: const WindowsNotificationDetails(),
    linux: const LinuxNotificationDetails(),
  );

  ({tz.TZDateTime time, DateTime local}) parseTime(String value) {
    tz_data.initializeTimeZones();
    final named = RegExp(
      r'^(\d{4}-\d\d-\d\dT\d\d:\d\d(?::\d\d)?)\[([A-Za-z_]+(?:/[A-Za-z_+-]+)+)\]$',
    ).firstMatch(value);
    if (named != null) {
      final wall = DateTime.tryParse(named.group(1)!);
      if (wall == null) {
        throw const AgentReminderException(
          'invalid_time',
          'Use an ISO time with offset or wall time with [Area/City].',
        );
      }
      final tz.Location location;
      try {
        location = tz.getLocation(named.group(2)!);
      } on tz.LocationNotFoundException {
        throw const AgentReminderException(
          'invalid_timezone',
          'Use an IANA timezone such as Europe/Zagreb.',
        );
      }
      final time = tz.TZDateTime(
        location,
        wall.year,
        wall.month,
        wall.day,
        wall.hour,
        wall.minute,
        wall.second,
      );
      if (time.year != wall.year ||
          time.month != wall.month ||
          time.day != wall.day ||
          time.hour != wall.hour ||
          time.minute != wall.minute) {
        throw const AgentReminderException(
          'invalid_time',
          'That wall time does not exist in the named timezone.',
        );
      }
      return (time: time, local: time.toLocal());
    }
    if (!RegExp(
      r'^\d{4}-\d\d-\d\dT\d\d:\d\d(?::\d\d(?:\.\d+)?)?(?:Z|[+-]\d\d:\d\d)$',
    ).hasMatch(value)) {
      throw const AgentReminderException(
        'invalid_time',
        'Use an ISO time with offset or wall time with [Area/City].',
      );
    }
    final parsed = DateTime.tryParse(value);
    if (parsed == null) {
      throw const AgentReminderException(
        'invalid_time',
        'Invalid reminder time.',
      );
    }
    return (time: tz.TZDateTime.from(parsed, tz.UTC), local: parsed.toLocal());
  }

  Future<({int id, DateTime local})> schedule({
    required String title,
    required String body,
    required String at,
    required String repeat,
    int? conversationId,
    int? taskId,
  }) => _schedule(
    title: title,
    body: body,
    at: at,
    repeat: repeat,
    conversationId: conversationId,
    taskId: taskId,
  );

  /// Schedules an owner-bound task effect. Remote/startup callers check
  /// permission silently; only an explicit local action may request it.
  Future<({int id, DateTime local})> scheduleTask({
    required TaskReminderBinding binding,
    required String title,
    required String body,
    required String at,
    required void Function() requireCurrent,
    bool allowPermissionPrompt = false,
  }) async {
    requireCurrent();
    if (!supportsScheduling) {
      throw const AgentReminderException(
        'unsupported_on_platform',
        'Create a calendar event instead.',
      );
    }
    if (TaskReminderBinding.parse(binding.payload) == null) {
      throw ArgumentError('Invalid task reminder binding');
    }
    if (!_enabled()) {
      throw const AgentReminderException(
        'notification_permission_denied',
        'Allow notifications to receive this reminder.',
      );
    }
    try {
      await _initialize();
      requireCurrent();
      final granted = allowPermissionPrompt
          ? await _requestTaskPermission()
          : await _readTaskPermission();
      requireCurrent();
      if (granted != true) {
        throw const AgentReminderException(
          'notification_permission_denied',
          'Allow notifications to receive this reminder.',
        );
      }
      return await _schedule(
        title: title,
        body: body,
        at: at,
        repeat: 'none',
        payload: binding.payload,
        allowExactAlarmPrompt: allowPermissionPrompt,
        requireCurrent: requireCurrent,
      );
    } on MissingPluginException {
      requireCurrent();
      throw const AgentReminderException(
        'unsupported_on_platform',
        'Device notifications are unavailable.',
      );
    }
  }

  /// Erasure owns a drained partition, independently of ordinary admission.
  /// Returns false only when this device cannot inspect native notifications;
  /// real inventory/cancellation failures remain retryable for the caller.
  Future<bool> eraseOwnedTaskReminders({
    required LocalDataIdentity identity,
    required void Function() requireCurrent,
  }) async {
    requireCurrent();
    if (!supportsScheduling) return false;
    final List<PendingNotificationRequest> inventory;
    try {
      inventory = await listUnrestricted();
      // log-hygiene: ignore unavailable result reported by RiverpodLocalDataPartitionHooks.eraseActiveAccountData via LogEvents.syncPushItemDegraded
    } on MissingPluginException {
      requireCurrent();
      return false;
    } on AgentReminderException catch (error) {
      if (error.code != 'unsupported_on_platform') rethrow;
      requireCurrent();
      return false;
    }
    requireCurrent();
    if (inventory.length > 4096) {
      throw const AgentReminderException(
        'native_inventory_excessive',
        'Retry device notification cleanup.',
      );
    }
    final owner = TaskReminderBinding.ownerFor(identity);
    for (final request in inventory) {
      final binding = TaskReminderBinding.parse(request.payload);
      if (binding == null || binding.owner != owner) continue;
      requireCurrent();
      await cancelUnrestricted(request.id);
      requireCurrent();
    }
    return true;
  }

  Future<bool?> _readTaskPermission() async {
    if (_notificationPermissionStatus case final read?) return read();
    return switch (_platform) {
      TargetPlatform.android =>
        await _notifications
            .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin
            >()
            ?.areNotificationsEnabled(),
      TargetPlatform.iOS =>
        (await _notifications
                .resolvePlatformSpecificImplementation<
                  IOSFlutterLocalNotificationsPlugin
                >()
                ?.checkPermissions())
            ?.isEnabled,
      TargetPlatform.macOS =>
        (await _notifications
                .resolvePlatformSpecificImplementation<
                  MacOSFlutterLocalNotificationsPlugin
                >()
                ?.checkPermissions())
            ?.isEnabled,
      TargetPlatform.windows => true,
      _ => false,
    };
  }

  Future<bool?> _requestTaskPermission() async {
    if (_requestNotificationPermission case final request?) return request();
    return switch (_platform) {
      TargetPlatform.android =>
        await _notifications
            .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin
            >()
            ?.requestNotificationsPermission(),
      TargetPlatform.iOS =>
        await _notifications
            .resolvePlatformSpecificImplementation<
              IOSFlutterLocalNotificationsPlugin
            >()
            ?.requestPermissions(alert: true, badge: true, sound: true),
      TargetPlatform.macOS =>
        await _notifications
            .resolvePlatformSpecificImplementation<
              MacOSFlutterLocalNotificationsPlugin
            >()
            ?.requestPermissions(alert: true, badge: true, sound: true),
      TargetPlatform.windows => true,
      _ => false,
    };
  }

  Future<({int id, DateTime local})> _schedule({
    required String title,
    required String body,
    required String at,
    required String repeat,
    int? conversationId,
    int? taskId,
    String? payload,
    bool allowExactAlarmPrompt = false,
    void Function()? requireCurrent,
  }) async {
    final capturedOwner = owner();
    requireCurrent?.call();
    if (!supportsScheduling ||
        (_platform == TargetPlatform.windows && repeat != 'none')) {
      throw const AgentReminderException(
        'unsupported_on_platform',
        'Create a calendar event instead.',
      );
    }
    final parsed = parseTime(at);
    final now = _clock();
    if (!parsed.time.isAfter(now)) {
      throw const AgentReminderException('past_time', 'Choose a future time.');
    }
    if (parsed.time.isAfter(now.add(const Duration(days: 365)))) {
      throw const AgentReminderException(
        'time_too_far',
        'Choose a time within one year.',
      );
    }
    if (!{'none', 'daily', 'weekly'}.contains(repeat)) {
      throw const AgentReminderException(
        'invalid_repeat',
        'Use none, daily, or weekly.',
      );
    }
    if (conversationId != null && conversationId < 1) {
      throw const AgentReminderException(
        'conversation_unavailable',
        'Use a saved conversation.',
      );
    }
    if (!_enabled()) _denyPublicReminder();
    await _initialize();
    requireCurrent?.call();
    // Task effects already inspected permission (and may prompt only for an
    // explicit local action). Public agent actions must always inspect silently.
    if (payload == null && await _readTaskPermission() != true) {
      _denyPublicReminder();
    }
    requireCurrent?.call();
    if (!_enabled()) _denyPublicReminder();
    final pending = await listUnrestricted();
    requireCurrent?.call();
    final used = pending.map((request) => request.id).toSet();
    var id = firstId + (DateTime.now().microsecondsSinceEpoch & 0x0fffffff);
    while (used.contains(id)) {
      id = id == lastId ? firstId : id + 1;
    }
    final copy = await deliveryCopy(title, body);
    if (owner() != capturedOwner) {
      _reportRetiredOwner();
      throw const AgentReminderException(
        'conversation_unavailable',
        'Use a saved conversation.',
      );
    }
    final binding = ChatReminderBinding(
      owner: TaskReminderBinding.parse(payload)?.owner ?? capturedOwner,
      conversationId: conversationId ?? taskId,
      isTask: taskId != null && conversationId == null,
      title: title,
      body: body,
      at: at,
      repeat: repeat,
      reminderId: id,
    );
    final receipt = payload ?? binding.payload;
    await receiptStorage.write(
      key: _receiptKey(binding.owner, id),
      value: binding.privateReceipt,
    );
    await scheduleAndroidNotification(
      android: _platform == TargetPlatform.android
          ? _notifications
                .resolvePlatformSpecificImplementation<
                  AndroidFlutterLocalNotificationsPlugin
                >()
          : null,
      allowPermissionPrompt: allowExactAlarmPrompt,
      schedule: (mode) {
        requireCurrent?.call();
        if (!_enabled()) _denyPublicReminder();
        if (owner() != capturedOwner) {
          _reportRetiredOwner();
          throw const AgentReminderException(
            'conversation_unavailable',
            'Use a saved conversation.',
          );
        }
        return _notifications.zonedSchedule(
          id: id,
          title: copy.title,
          body: copy.body,
          scheduledDate: parsed.time,
          notificationDetails: _details,
          androidScheduleMode: mode,
          payload: receipt,
          matchDateTimeComponents: switch (repeat) {
            'daily' => DateTimeComponents.time,
            'weekly' => DateTimeComponents.dayOfWeekAndTime,
            _ => null,
          },
        );
      },
    );
    return (id: id, local: parsed.local);
  }

  // The capability kernel owns the public operation's start/terminal events;
  // record admission here so its refusal is distinguishable from native failure.
  Never _denyPublicReminder() {
    const error = AgentReminderException(
      'notification_permission_denied',
      'Allow notifications to receive this reminder.',
    );
    AppLogger.instance.event(
      LogEvents.uiNotificationDeliveryDegraded,
      fields: {
        'surface': LogValue.token('agent_reminder'),
        'enabled': LogValue.flag(_enabled()),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          AppErrorCode.notificationPermissionUnavailable,
        ),
      },
    );
    throw error;
  }

  Future<List<PendingNotificationRequest>> list() async {
    final captured = owner();
    final inventory = await listUnrestricted();
    if (captured != owner()) {
      _reportRetiredOwner();
      return [];
    }
    return inventory
        .where(
          (request) =>
              (ChatReminderBinding.parse(request.payload)?.owner ??
                  TaskReminderBinding.parse(request.payload)?.owner) ==
              captured,
        )
        .toList();
  }

  /// Trusted reconciliation alone may inspect legacy and other owners' entries.
  Future<List<PendingNotificationRequest>> listUnrestricted() async {
    if (!supportsScheduling) {
      throw const AgentReminderException(
        'unsupported_on_platform',
        'Create a calendar event instead.',
      );
    }
    await _initialize();
    final List<PendingNotificationRequest> requests;
    try {
      requests = await _notifications.pendingNotificationRequests();
    } on MissingPluginException {
      throw const AgentReminderException(
        'unsupported_on_platform',
        'Device notifications are unavailable.',
      );
    }
    return requests
        .where((request) => request.id >= firstId && request.id <= lastId)
        .toList(growable: false);
  }

  Future<void> cancel(int id) async {
    final captured = owner();
    final inventory = await list();
    if (captured != owner() || !inventory.any((request) => request.id == id)) {
      AppLogger.instance.event(
        LogEvents.agentReminderOwnershipBlocked,
        fields: {
          'notificationId': LogValue.number(id),
          'errorCode': LogValue.errorCode(
            AppErrorCode.localDataWorkAdmissionBlocked,
          ),
          'errorRuntimeType': LogValue.errorType(
            const AgentReminderException('invalid_reminder_id', ''),
          ),
        },
      );
      throw const AgentReminderException(
        'invalid_reminder_id',
        'Use an ID from agent_list_reminders.',
      );
    }
    await _initialize();
    if (captured != owner()) {
      _reportRetiredOwner();
      throw const AgentReminderException(
        'invalid_reminder_id',
        'Use an ID from agent_list_reminders.',
      );
    }
    await _notifications.cancel(id: id);
    await receiptStorage.delete(key: _receiptKey(captured, id));
  }

  /// Caller must prove ownership or hold trusted legacy cleanup authority.
  Future<void> cancelUnrestricted(int id) async {
    if (!supportsScheduling) {
      throw const AgentReminderException(
        'unsupported_on_platform',
        'Create a calendar event instead.',
      );
    }
    if (id < firstId || id > lastId) {
      throw const AgentReminderException(
        'invalid_reminder_id',
        'Use an ID from agent_list_reminders.',
      );
    }
    final inventory = await listUnrestricted();
    String? account;
    for (final request in inventory) {
      if (request.id == id) {
        account =
            ChatReminderBinding.parse(request.payload)?.owner ??
            TaskReminderBinding.parse(request.payload)?.owner;
        break;
      }
    }
    await _notifications.cancel(id: id);
    if (account != null) {
      await receiptStorage.delete(key: _receiptKey(account, id));
    }
  }

  Future<void> reconcileVisibility() async {
    AppLogger.instance.event(LogEvents.agentReminderPrivacyStarted);
    try {
      await _reconcileVisibility();
      AppLogger.instance.event(LogEvents.agentReminderPrivacyOk);
    } catch (error, stack) {
      AppLogger.instance.event(
        LogEvents.agentReminderPrivacyFailed,
        fields: {
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            AppErrorCode.agentReminderPrivacyFailed,
          ),
        },
        error: error,
        stackTrace: stack,
      );
      rethrow;
    }
  }

  Future<void> _reconcileVisibility() async {
    if (!supportsScheduling) return;
    final inventory = await listUnrestricted();
    for (final request in inventory) {
      var binding = ChatReminderBinding.parse(request.payload);
      final task = TaskReminderBinding.parse(request.payload);
      final account = binding?.owner ?? task?.owner;
      final privateChat =
          binding != null && request.payload!.startsWith('chatReminderV2:');
      if (privateChat || task != null) {
        final route = binding;
        binding = ChatReminderBinding.parse(
          await receiptStorage.read(key: _receiptKey(account!, request.id)),
        );
        if (privateChat &&
            (route?.reminderId != request.id ||
                binding == null ||
                binding.owner != account ||
                binding.at == null)) {
          // Unknown private copy must not turn a failed privacy refresh into
          // success. The reporting owner retains native intent for retry.
          throw StateError('Private reminder receipt unavailable');
        }
      }
      if (binding == null || binding.at == null) {
        // Old native inventory exposes no schedule. Do not invent a delivery
        // time or attribute an unowned route to the active account. Removing
        // it is the only safe way to honour hide-details on every platform.
        if (await contentVisibility() ==
            NotificationContentVisibility.anonymous) {
          await cancelUnrestricted(request.id);
          AppLogger.instance.event(
            LogEvents.agentReminderPrivacyObserved,
            fields: {
              'notificationId': LogValue.number(request.id),
              'reason': LogValue.token('legacy_schedule_unavailable'),
            },
          );
        }
        continue;
      }
      if (account != null && binding.owner != account) {
        throw StateError('Private reminder receipt owner mismatch');
      }
      final original = binding;
      final updatedPayload =
          task?.payload ??
          ChatReminderBinding(
            owner: original.owner,
            conversationId: original.conversationId,
            title: '',
            body: '',
            reminderId: request.id,
            isTask: original.isTask,
          ).payload;
      await receiptStorage.write(
        key: _receiptKey(original.owner, request.id),
        value: original.privateReceipt,
      );
      final copy = await deliveryCopy(binding.title, binding.body);
      if (copy.title == request.title &&
          copy.body == request.body &&
          request.payload == updatedPayload) {
        continue;
      }
      final time = parseTime(binding.at!).time;
      if (binding.repeat == 'none' && !time.isAfter(_clock())) {
        await cancelUnrestricted(request.id);
        AppLogger.instance.event(
          LogEvents.agentReminderPrivacyObserved,
          fields: {'reason': LogValue.token('expired_schedule')},
        );
        continue;
      }
      await scheduleAndroidNotification(
        android: _platform == TargetPlatform.android
            ? _notifications
                  .resolvePlatformSpecificImplementation<
                    AndroidFlutterLocalNotificationsPlugin
                  >()
            : null,
        allowPermissionPrompt: false,
        schedule: (mode) {
          return _notifications.zonedSchedule(
            id: request.id,
            title: copy.title,
            body: copy.body,
            scheduledDate: time,
            notificationDetails: _details,
            androidScheduleMode: mode,
            payload: updatedPayload,
            matchDateTimeComponents: switch (original.repeat) {
              'daily' => DateTimeComponents.time,
              'weekly' => DateTimeComponents.dayOfWeekAndTime,
              _ => null,
            },
          );
        },
      );
    }
  }

  Future<bool> notify({
    required String title,
    required String body,
    required int conversationId,
  }) async {
    if (!_enabled()) return false;
    if (!supportsImmediate) {
      throw const AgentReminderException(
        'unsupported_on_platform',
        'Create a calendar event instead.',
      );
    }
    final captured = owner();
    await _initialize();
    final copy = await deliveryCopy(title, body);
    if (owner() != captured) {
      _reportRetiredOwner();
      return false;
    }
    final id = firstId + (DateTime.now().microsecondsSinceEpoch & 0x0fffffff);
    await _notifications.show(
      id: id,
      title: copy.title,
      body: copy.body,
      notificationDetails: _details,
      payload: ChatReminderBinding(
        owner: captured,
        conversationId: conversationId,
        reminderId: id,
        title: title,
        body: body,
      ).payload,
    );
    return true;
  }
}
