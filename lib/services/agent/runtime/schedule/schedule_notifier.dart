// SPDX-License-Identifier: MIT
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../../../background/background_streaming_service.dart';
import '../../agent_run_notification_service.dart'
    show agentRunWindowsInitializationSettings;
import 'schedule_engine.dart';
import '../../../../core/database/database.dart';

/// Sends a privacy-safe, localized alert after a scheduled message is saved.
final class LocalScheduleDeliveryNotifier implements ScheduleDeliveryNotifier {
  LocalScheduleDeliveryNotifier({
    required this.title,
    required this.body,
    FlutterLocalNotificationsPlugin? notifications,
  }) : _notifications = notifications ?? FlutterLocalNotificationsPlugin();

  final String Function() title;
  final String Function(AgentScheduleJob) body;
  final FlutterLocalNotificationsPlugin _notifications;
  bool _initialized = false;

  Future<void> _initialize() async {
    if (_initialized) return;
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
        linux: LinuxInitializationSettings(defaultActionName: 'UnboundChat'),
      ),
      onDidReceiveNotificationResponse: (response) =>
          BackgroundStreamingService.handleNotificationPayload(
            response.payload,
          ),
    );
    _initialized = true;
  }

  @override
  Future<void> notify({
    required AgentScheduleJob job,
    required AgentScheduleOccurrence occurrence,
    required int messageId,
  }) async {
    await _initialize();
    await _notifications.show(
      id: 0x50000000 | (occurrence.id & 0x0fffffff),
      title: title(),
      body: body(job),
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          'agent_schedule_delivery',
          'UnboundChat',
          importance: Importance.high,
          priority: Priority.high,
        ),
        iOS: DarwinNotificationDetails(),
        macOS: DarwinNotificationDetails(),
        windows: WindowsNotificationDetails(),
        linux: LinuxNotificationDetails(),
      ),
      payload: job.conversationId == null
          ? 'agentCron:${job.jobUuid}:$messageId'
          : 'chat:${job.conversationId}:$messageId',
    );
  }
}
