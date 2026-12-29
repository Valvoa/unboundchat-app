// SPDX-License-Identifier: MIT
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:mocktail/mocktail.dart';
import 'package:timezone/timezone.dart' as tz;

class BenchScheduledNotification {
  const BenchScheduledNotification({
    required this.title,
    required this.body,
    required this.time,
  });

  final String? title;
  final String? body;
  final tz.TZDateTime time;
}

class BenchFakeNotifications extends Fake
    implements FlutterLocalNotificationsPlugin {
  final scheduled = <BenchScheduledNotification>[];
  final requests = <PendingNotificationRequest>[];

  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) async => true;

  @override
  Future<void> zonedSchedule({
    required int id,
    required tz.TZDateTime scheduledDate,
    required NotificationDetails notificationDetails,
    required AndroidScheduleMode androidScheduleMode,
    String? title,
    String? body,
    String? payload,
    DateTimeComponents? matchDateTimeComponents,
  }) async {
    scheduled.add(
      BenchScheduledNotification(title: title, body: body, time: scheduledDate),
    );
    requests.add(PendingNotificationRequest(id, title, body, payload));
  }

  @override
  Future<List<PendingNotificationRequest>>
  pendingNotificationRequests() async => List.unmodifiable(requests);

  @override
  Future<void> cancel({required int id, String? tag}) async {
    requests.removeWhere((request) => request.id == id);
  }

  @override
  Future<void> show({
    required int id,
    NotificationDetails? notificationDetails,
    String? title,
    String? body,
    String? payload,
  }) async {}
}
