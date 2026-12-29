// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

import '../../features/agent/data/repositories/agent_schedule_repository.dart';
import '../../core/database/database.dart';
import '../background/background_streaming_service.dart';
import '../notifications/android_notification_schedule.dart';
import '../notifications/agent_notification_action_bridge.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'agent_run_notification_service.dart'
    show agentRunWindowsInitializationSettings;

/// Keeps one local wake-up notification for each enabled saved task.
final class AgentScheduleNotificationService {
  AgentScheduleNotificationService({
    required this.channelName,
    required this.channelDescription,
    required this.titleFor,
    required this.bodyFor,
    required this.blockedTitle,
    required this.genericTitle,
    required this.genericBody,
    required this.contentIsAnonymous,
    FlutterLocalNotificationsPlugin? notifications,
    TargetPlatform? platform,
  }) : _notifications = notifications ?? FlutterLocalNotificationsPlugin(),
       _platform = platform ?? defaultTargetPlatform;

  static const firstId = 0x60000000;
  static const lastId = 0x6fffffff;
  static const blockedFirstId = 0x70000000;
  static const channelId = 'agent_schedules';

  final FlutterLocalNotificationsPlugin _notifications;
  final TargetPlatform _platform;
  final String Function() channelName;
  final String Function() channelDescription;
  final String Function(AgentSchedule) titleFor;
  final String Function(AgentSchedule) bodyFor;
  final String Function() blockedTitle;
  final String Function() genericTitle;
  final String Function() genericBody;
  final FutureOr<bool> Function() contentIsAnonymous;
  bool _initialized = false;
  final Set<int> _blockedIds = {};
  Future<void> _pendingSync = Future<void>.value();

  bool get supportsScheduling =>
      _platform == TargetPlatform.android ||
      _platform == TargetPlatform.iOS ||
      _platform == TargetPlatform.macOS ||
      _platform == TargetPlatform.windows;

  Future<void> _initialize() async {
    if (_initialized || !supportsScheduling) return;
    tz_data.initializeTimeZones();
    await _notifications.initialize(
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
      ),
      onDidReceiveBackgroundNotificationResponse:
          agentNotificationActionBackground,
      onDidReceiveNotificationResponse: (response) =>
          BackgroundStreamingService.handleNotificationPayload(
            response.payload,
          ),
    );
    _initialized = true;
  }

  /// Replaces this service's pending notifications with current due times.
  Future<void> sync(
    List<AgentSchedule> schedules, {
    DateTime? now,
    bool refreshAttention = false,
  }) async {
    final done = Completer<void>();
    final previous = _pendingSync;
    _pendingSync = done.future;
    try {
      await previous;
      await _sync(schedules, now: now, refreshAttention: refreshAttention);
    } finally {
      done.complete();
    }
  }

  Future<void> _sync(
    List<AgentSchedule> schedules, {
    DateTime? now,
    required bool refreshAttention,
  }) async {
    if (!supportsScheduling) return;
    await _initialize();
    final anonymous = await contentIsAnonymous();
    final pending = await _notifications.pendingNotificationRequests();
    for (final request in pending.toList()) {
      if (request.id >= firstId && request.id <= lastId) {
        await _notifications.cancel(id: request.id);
      }
    }
    // Fired notifications are absent from the pending list. Cancel by each
    // schedule's stable ID as well when a foreground run supersedes its alert.
    for (final schedule in schedules) {
      await _notifications.cancel(
        id: firstId + (_stableId(schedule.id) & 0x0fffffff),
      );
      if (!_needsAttention(schedule)) {
        await _notifications.cancel(
          id: blockedFirstId + (_stableId(schedule.id) & 0x0fffffff),
        );
      }
    }
    final stillBlocked = {
      for (final schedule in schedules)
        if (_needsAttention(schedule))
          blockedFirstId + (_stableId(schedule.id) & 0x0fffffff),
    };
    for (final id in _blockedIds.difference(stillBlocked)) {
      await _notifications.cancel(id: id);
    }
    _blockedIds
      ..clear()
      ..addAll(stillBlocked);
    final at = (now ?? DateTime.now()).toUtc();
    final used = <int>{};
    for (final schedule in schedules) {
      final due = schedule.nextDueAt;
      if (!schedule.enabled || due == null || !due.isAfter(at)) continue;
      var id = firstId + (_stableId(schedule.id) & 0x0fffffff);
      while (!used.add(id)) {
        id = id == lastId ? firstId : id + 1;
      }
      await scheduleAndroidNotification(
        android: _platform == TargetPlatform.android
            ? _notifications
                  .resolvePlatformSpecificImplementation<
                    AndroidFlutterLocalNotificationsPlugin
                  >()
            : null,
        schedule: (mode) => _notifications.zonedSchedule(
          id: id,
          scheduledDate: tz.TZDateTime.from(due, tz.UTC),
          notificationDetails: NotificationDetails(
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
          ),
          androidScheduleMode: mode,
          title: anonymous ? genericTitle() : titleFor(schedule),
          body: anonymous ? genericBody() : bodyFor(schedule),
          payload: 'agentSchedule:${schedule.id}',
        ),
      );
    }
    if (refreshAttention) {
      for (final schedule in schedules.where(_needsAttention)) {
        await notifyBlocked(schedule);
      }
    }
  }

  /// Alerts the user when a due task cannot pass a run gate.
  Future<void> notifyBlocked(AgentSchedule schedule) async {
    if (!supportsScheduling) return;
    await _initialize();
    final anonymous = await contentIsAnonymous();
    final id = blockedFirstId + (_stableId(schedule.id) & 0x0fffffff);
    await _notifications.show(
      id: id,
      title: anonymous ? genericTitle() : blockedTitle(),
      body: anonymous ? genericBody() : schedule.title,
      notificationDetails: NotificationDetails(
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
      ),
      payload: 'agentSchedule:${schedule.id}',
    );
    _blockedIds.add(id);
  }

  int _stableId(String value) {
    var hash = 0x811c9dc5;
    for (final code in value.codeUnits) {
      hash = ((hash ^ code) * 0x01000193) & 0xffffffff;
    }
    return hash;
  }

  bool _needsAttention(AgentSchedule schedule) =>
      (schedule.lastOutcome?.startsWith('blocked:') ?? false) ||
      schedule.lastOutcome == 'unknown:timeout';
}

/// Cancels cutover-era alerts after cron import, without touching other alerts.
final class LegacyAgentScheduleNotificationCleanup {
  LegacyAgentScheduleNotificationCleanup(
    this.database, {
    FlutterLocalNotificationsPlugin? notifications,
    TargetPlatform? platform,
  }) : notifications = notifications ?? FlutterLocalNotificationsPlugin(),
       platform = platform ?? defaultTargetPlatform;

  static const key = 'legacy_agent_schedule_notifications_v1';
  final AppDatabase database;
  final FlutterLocalNotificationsPlugin notifications;
  final TargetPlatform platform;

  Future<int> run() async {
    try {
      return await _run();
    } catch (error, stackTrace) {
      // A notification plugin failure must not stop the live cron engine.
      // The missing completion marker makes the next launch retry cleanup.
      AppLogger.instance.event(
        LogEvents.agentRuntimeLegacyAlertsDegraded,
        fields: {'phase': LogValue.token('cleanup')},
        error: error,
        stackTrace: stackTrace,
      );
      return 0;
    }
  }

  Future<int> _run() async {
    final prior = await (database.select(
      database.appDataMigrations,
    )..where((m) => m.migrationKey.equals(key))).getSingleOrNull();
    if (prior?.status == 'completed') return 0;
    if (platform != TargetPlatform.linux) {
      await notifications.initialize(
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
        ),
        onDidReceiveBackgroundNotificationResponse:
            agentNotificationActionBackground,
        onDidReceiveNotificationResponse: (response) =>
            BackgroundStreamingService.handleNotificationPayload(
              response.payload,
            ),
      );
    }
    final pending = platform == TargetPlatform.linux
        ? <PendingNotificationRequest>[]
        : await notifications.pendingNotificationRequests();
    var cancelled = 0;
    for (final request in pending.toList()) {
      if (request.payload?.startsWith('agentSchedule:') != true) continue;
      await notifications.cancel(id: request.id);
      cancelled++;
    }
    await database
        .into(database.appDataMigrations)
        .insertOnConflictUpdate(
          AppDataMigrationsCompanion.insert(
            migrationKey: key,
            status: 'completed',
            attempts: Value((prior?.attempts ?? 0) + 1),
            completedAt: Value(DateTime.now().toUtc()),
          ),
        );
    AppLogger.instance.event(
      LogEvents.agentRuntimeLegacyAlertsOk,
      fields: {'count': LogValue.count(cancelled)},
    );
    return cancelled;
  }
}
