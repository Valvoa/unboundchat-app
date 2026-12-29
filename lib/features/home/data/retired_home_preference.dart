// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';

/// Removing the old key is the completion receipt. Fresh installs write nothing.
/// Startup owns actual I/O settlement and retries only after a settled error.
Future<void> cleanupRetiredHomePreference({
  Future<SharedPreferences> Function()? loadPreferences,
  Future<bool> Function(SharedPreferences, String)? removePreference,
}) async {
  const retiredKey = 'home_mode_v1';
  final stopwatch = Stopwatch()..start();
  try {
    final prefs = await (loadPreferences ?? SharedPreferences.getInstance)();
    await prefs.reload();
    if (!prefs.containsKey(retiredKey)) return;
    AppLogger.instance.event(LogEvents.uiHomePreferenceCleanupStarted);
    final removed = await (removePreference == null
        ? prefs.remove(retiredKey)
        : removePreference(prefs, retiredKey));
    if (!removed) throw StateError('Retired Home preference removal refused');
    await prefs.reload();
    if (prefs.containsKey(retiredKey)) {
      throw StateError('Retired Home preference removal unconfirmed');
    }
    AppLogger.instance.event(
      LogEvents.uiHomePreferenceCleanupOk,
      fields: {
        'count': LogValue.count(1),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
      },
    );
  } catch (error, stack) {
    AppLogger.instance.event(
      error is TimeoutException
          ? LogEvents.uiHomePreferenceCleanupTimedOut
          : LogEvents.uiHomePreferenceCleanupFailed,
      fields: {
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.homePreferenceCleanup),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
      },
      // Only typed fields: preference/plugin error messages may contain values.
      stackTrace: stack,
    );
    rethrow;
  }
}
