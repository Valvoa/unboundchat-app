// SPDX-License-Identifier: MIT
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:mocktail/mocktail.dart';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:timezone/timezone.dart' as tz;

/// Deterministic native-plugin inventory seam. Requests become OS-visible
/// before a held schedule future completes; callers must settle their effects.
class TaskReminderNativeFixture extends Mock
    implements FlutterLocalNotificationsPlugin {
  final requests = <PendingNotificationRequest>[];
  final cancelled = <int>[];
  var scheduleCalls = 0;
  var failNextSchedule = false;
  var failNextCancel = false;
  var inventoryUnavailable = false;
  Future<void> Function()? afterScheduleCommitted;
  Future<void> Function()? beforeCancel;
  Future<void> Function()? beforeInventory;

  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
    onDidReceiveBackgroundNotificationResponse,
  }) async => true;

  @override
  Future<List<PendingNotificationRequest>> pendingNotificationRequests() async {
    await beforeInventory?.call();
    if (inventoryUnavailable) throw MissingPluginException();
    return List.of(requests);
  }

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
    scheduleCalls++;
    if (failNextSchedule) {
      failNextSchedule = false;
      throw StateError('fixture_native_schedule_failed');
    }
    requests.removeWhere((request) => request.id == id);
    requests.add(PendingNotificationRequest(id, title, body, payload));
    await afterScheduleCommitted?.call();
  }

  @override
  Future<void> cancel({required int id, String? tag}) async {
    await beforeCancel?.call();
    if (failNextCancel) {
      failNextCancel = false;
      throw StateError('fixture_native_cancel_failed');
    }
    cancelled.add(id);
    requests.removeWhere((request) => request.id == id);
  }
}
