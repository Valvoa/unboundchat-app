// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_provider.dart';
import 'package:unboundchat/services/analytics/analytics_providers.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/subscription/downgrade_handler.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';

class _FakeAnalyticsService extends AnalyticsService {
  bool enabled = false;
  int setEnabledCalls = 0;

  @override
  bool get isEnabled => enabled;

  @override
  Future<void> setEnabled(bool enabled) async {
    setEnabledCalls++;
    this.enabled = enabled;
  }
}

class _FakeSentryService extends SentryService {
  _FakeSentryService({required super.analytics});

  bool enabled = false;
  int setEnabledCalls = 0;

  @override
  bool get isEnabled => enabled;

  @override
  Future<void> setEnabled(bool enabled) async {
    setEnabledCalls++;
    this.enabled = enabled;
  }
}

class _FakeAppLockService extends AppLockService {
  bool pinStored = true;
  int setModeCalls = 0;

  @override
  AppLockState build() =>
      const AppLockState(settings: AppLockSettings(mode: AppLockMode.pin));

  @override
  Future<void> setMode(AppLockMode mode) async {
    setModeCalls++;
    state = state.copyWith(settings: state.settings.copyWith(mode: mode));
    if (mode == AppLockMode.disabled) {
      pinStored = false;
    }
  }
}

class _NoopSettingsBackupController extends SettingsBackupController {
  _NoopSettingsBackupController(super.ref);

  @override
  Future<void> saveScheduledBackupSettings(
    ScheduledBackupSettings settings,
  ) async {}
}

void main() {
  test(
    'subscription loss preserves app lock, PIN and scheduled backups',
    () async {
      const scheduledSettings = ScheduledBackupSettings(enabled: true);
      SharedPreferences.setMockInitialValues({
        'scheduled_backup_settings': jsonEncode(scheduledSettings.toJson()),
      });

      final analytics = _FakeAnalyticsService();
      final sentry = _FakeSentryService(analytics: analytics);
      final appLock = _FakeAppLockService();

      final container = ProviderContainer(
        overrides: [
          entitlementAccessProvider.overrideWithValue(
            const EntitlementAccessState(
              pro: EntitlementDecision.denied,
              sync: EntitlementDecision.denied,
            ),
          ),
          analyticsServiceProvider.overrideWithValue(analytics),
          sentryServiceProvider.overrideWithValue(sentry),
          appLockServiceProvider.overrideWith(() => appLock),
          settingsBackupControllerProvider.overrideWith(
            _NoopSettingsBackupController.new,
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(scheduledBackupSettingsProvider);
      await Future<void>.delayed(Duration.zero);
      expect(container.read(scheduledBackupSettingsProvider).enabled, isTrue);

      final handler = container.read(downgradeHandlerProvider);
      await handler.auditCurrentEntitlement();
      await handler.handleDowngrade();
      await handler.auditCurrentEntitlement();

      expect(analytics.enabled, isFalse);
      expect(container.read(analyticsEnabledProvider), isFalse);
      expect(analytics.setEnabledCalls, 0);
      expect(sentry.enabled, isFalse);
      expect(sentry.setEnabledCalls, 0);
      expect(
        container.read(appLockServiceProvider).settings.mode,
        AppLockMode.pin,
      );
      expect(appLock.pinStored, isTrue);
      expect(appLock.setModeCalls, 0);
      expect(container.read(scheduledBackupSettingsProvider).enabled, isTrue);
      expect(container.read(downgradeNotificationProvider), isTrue);
    },
  );

  test(
    'loading or unknown entitlement never runs destructive actions',
    () async {
      const scheduledSettings = ScheduledBackupSettings(enabled: true);
      SharedPreferences.setMockInitialValues({
        'scheduled_backup_settings': jsonEncode(scheduledSettings.toJson()),
      });

      final analytics = _FakeAnalyticsService();
      final sentry = _FakeSentryService(analytics: analytics);
      final appLock = _FakeAppLockService();
      final container = ProviderContainer(
        overrides: [
          entitlementAccessProvider.overrideWithValue(
            const EntitlementAccessState(
              pro: EntitlementDecision.unknown,
              sync: EntitlementDecision.unknown,
            ),
          ),
          analyticsServiceProvider.overrideWithValue(analytics),
          sentryServiceProvider.overrideWithValue(sentry),
          appLockServiceProvider.overrideWith(() => appLock),
          settingsBackupControllerProvider.overrideWith(
            _NoopSettingsBackupController.new,
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(scheduledBackupSettingsProvider);
      await Future<void>.delayed(Duration.zero);
      final handler = container.read(downgradeHandlerProvider);
      await handler.auditCurrentEntitlement();
      await handler.handleDowngrade();

      expect(analytics.setEnabledCalls, 0);
      expect(sentry.setEnabledCalls, 0);
      expect(appLock.setModeCalls, 0);
      expect(appLock.pinStored, isTrue);
      expect(container.read(scheduledBackupSettingsProvider).enabled, isTrue);
      expect(container.read(downgradeNotificationProvider), isFalse);
    },
  );
}
