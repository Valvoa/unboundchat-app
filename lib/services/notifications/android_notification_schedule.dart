// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Exact timing is opt-in special access, never USE_EXACT_ALARM. Agent and
/// startup callers only inspect access; explicit user actions may request it.
Future<void> scheduleAndroidNotification({
  required AndroidFlutterLocalNotificationsPlugin? android,
  required Future<void> Function(AndroidScheduleMode mode) schedule,
  bool allowPermissionPrompt = false,
}) async {
  var exact = await android?.canScheduleExactNotifications() == true;
  if (!exact && allowPermissionPrompt && android != null) {
    exact = await android.requestExactAlarmsPermission() == true;
  }
  final mode = exact
      ? AndroidScheduleMode.exactAllowWhileIdle
      : AndroidScheduleMode.inexactAllowWhileIdle;
  try {
    await schedule(mode);
  } on PlatformException catch (error) {
    // Access can be revoked between inspection and scheduling. Other errors
    // still reach the caller; only this refusal has a safe inexact fallback.
    if (!exact || error.code != 'exact_alarms_not_permitted') rethrow;
    await schedule(AndroidScheduleMode.inexactAllowWhileIdle);
  }
}
