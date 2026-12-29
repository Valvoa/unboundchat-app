// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';

final class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'unreadable preference keeps detail off and exports both load failures',
    () async {
      SharedPreferences.setMockInitialValues({
        'log_troubleshooting_enabled': 'private_corrupt_preference',
      });
      PackageInfo.setMockInitialValues(
        appName: 'test',
        packageName: 'test',
        version: '1.5.196',
        buildNumber: '581',
        buildSignature: 'test',
      );
      final directory = await Directory.systemTemp.createTemp(
        'logging_bad_pref_',
      );
      final previousPaths = PathProviderPlatform.instance;
      AppDirectories.clearCache();
      PathProviderPlatform.instance = _Paths(directory.path);
      final logger = AppLogger.instance;
      addTearDown(() async {
        await logger.waitForPendingWrites();
        AppDirectories.clearCache();
        PathProviderPlatform.instance = previousPaths;
        await directory.delete(recursive: true);
      });

      await logger.init();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final startup = await logger.getLogContent();
      expect(startup, contains('event=settings.logging_mode.degraded'));
      expect(startup, contains('phase=startup_load'));
      expect(startup, contains('errorCode=unknown_storage'));
      expect(startup, contains('errorType='));
      expect(startup, isNot(contains('private_corrupt_preference')));
      expect(logger.settings.troubleshootingEnabled, isFalse);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(logSettingsProvider);
      await Future<void>.delayed(Duration.zero);
      expect(
        container.read(logSettingsProvider).troubleshootingEnabled,
        isFalse,
      );
      final restored = await logger.getLogContent();
      expect(restored, contains('phase=settings_load'));
      expect(restored, isNot(contains('private_corrupt_preference')));
    },
  );
}
