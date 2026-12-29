// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';

/// Resolves the current app version + build number string
/// (e.g. "1.3.77+85") from the platform's PackageInfo.
final appVersionProvider = FutureProvider<String>((ref) async {
  try {
    final packageInfo = await PackageInfo.fromPlatform();
    return '${packageInfo.version}+${packageInfo.buildNumber}';
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.settingsAppVersionLoadFailed,
      error: error,
      stackTrace: stackTrace,
    );
    rethrow;
  }
});
