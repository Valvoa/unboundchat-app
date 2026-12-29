// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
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

  for (final saved in <bool?>[null, false, true]) {
    test('settings restore explicit troubleshooting choice $saved', () async {
      SharedPreferences.setMockInitialValues({
        'log_troubleshooting_enabled': ?saved,
        // An existing install can have other preferences without ever choosing
        // a troubleshooting setting.
        'log_retention_period': LogRetentionPeriod.threeDays.index,
      });
      final container = ProviderContainer();
      addTearDown(container.dispose);
      container.read(logSettingsProvider);
      await Future<void>.delayed(Duration.zero);
      final settings = container.read(logSettingsProvider);
      expect(settings.troubleshootingEnabled, saved ?? true);
      expect(settings.analyticsEnabled, isFalse);
      expect(settings.debugEnabled, isFalse);
      expect(settings.retentionPeriod, LogRetentionPeriod.threeDays);
    });
  }

  test(
    'notifier never temporarily overrides the restored startup opt-out',
    () async {
      SharedPreferences.setMockInitialValues({
        'log_troubleshooting_enabled': false,
      });
      final logger = AppLogger.instance;
      final previous = logger.settings;
      logger.updateSettings(const LogSettings(troubleshootingEnabled: false));
      addTearDown(() => logger.updateSettings(previous));
      final container = ProviderContainer();
      addTearDown(container.dispose);
      expect(
        container.read(logSettingsProvider).troubleshootingEnabled,
        isFalse,
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        container.read(logSettingsProvider).troubleshootingEnabled,
        isFalse,
      );
    },
  );

  test(
    'new installs retain troubleshooting traces with the other groups off',
    () {
      const settings = LogSettings();
      expect(settings.troubleshootingEnabled, isTrue);
      for (final category
          in LogGroupMapping.groupCategories[LogGroup.troubleshooting]!) {
        expect(settings.shouldLog(category, LogLevel.debug), isTrue);
      }
      expect(
        settings.shouldLog(LogCategory.performance, LogLevel.debug),
        isFalse,
      );
      expect(settings.shouldLog(LogCategory.storage, LogLevel.debug), isFalse);
    },
  );

  test(
    'production startup exports the loaded local mode and changes',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({
        'api_key_openrouter': 'PRIVATE_CONFIGURATION_KEY',
        'api_key_google': 'OTHER_PRIVATE_KEY',
      });
      addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));
      PackageInfo.setMockInitialValues(
        appName: 'test',
        packageName: 'test',
        version: '1.5.196',
        buildNumber: '581',
        buildSignature: 'test',
      );
      final directory = await Directory.systemTemp.createTemp('logging_mode_');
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
      // Startup metadata tasks also join the normal serialized file writer.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await logger.observeLocalDataStartupInfo(const LocalDataIdentity.guest());
      await logger.waitForPendingWrites();
      final startup = await logger.getLogContent();
      expect(startup, contains('version=1_5_196'));
      expect(
        startup,
        contains('providerCount=2 providers=api_key_openrouter_api_key_google'),
      );
      expect(startup, isNot(contains('PRIVATE_CONFIGURATION_KEY')));
      expect(startup, isNot(contains('OTHER_PRIVATE_KEY')));
      expect(logger.settings.troubleshootingEnabled, isTrue);
      final modes = startup
          .split('\n')
          .where(
            (line) => line.contains('event=settings.logging_mode.observed'),
          );
      expect(modes, hasLength(1));
      expect(modes.single, contains('phase=startup'));
      expect(modes.single, contains('troubleshootingEnabled=true'));

      logger.updateSettings(const LogSettings(troubleshootingEnabled: false));
      logger.updateSettings(
        const LogSettings(
          loggingEnabled: false,
          essentialEnabled: false,
          troubleshootingEnabled: false,
        ),
      );
      final changed = await logger.getLogContent();
      expect(changed, contains('phase=changed'));
      expect(changed, contains('troubleshootingEnabled=false'));
      expect(changed, contains('loggingEnabled=false essentialEnabled=false'));
    },
  );

  test(
    'explicit opt-out survives restart and a rapid change during restore',
    () async {
      SharedPreferences.setMockInitialValues({});
      final first = ProviderContainer();
      final notifier = first.read(logSettingsProvider.notifier);
      await notifier.setTroubleshootingEnabled(false);
      await Future<void>.delayed(Duration.zero);
      expect(first.read(logSettingsProvider).troubleshootingEnabled, isFalse);
      first.dispose();
      final restarted = ProviderContainer();
      addTearDown(restarted.dispose);
      restarted.read(logSettingsProvider);
      await Future<void>.delayed(Duration.zero);
      expect(
        restarted.read(logSettingsProvider).troubleshootingEnabled,
        isFalse,
      );
    },
  );
}
