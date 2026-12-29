// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_provider.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';

class _NoopSettingsBackupController extends SettingsBackupController {
  _NoopSettingsBackupController(super.ref);

  @override
  Future<void> saveScheduledBackupSettings(
    ScheduledBackupSettings settings,
  ) async {}
}

final class _TestIdentityNotifier extends LocalDataIdentityNotifier {
  _TestIdentityNotifier(this.initialIdentity);

  final LocalDataIdentity initialIdentity;

  @override
  LocalDataIdentity build() => initialIdentity;

  void setIdentity(LocalDataIdentity identity) => state = identity;
}

void main() {
  // Former Pro features are free for everyone (2026-10-22), backups included.
  test('scheduled backups can be enabled without Pro entitlement', () async {
    SharedPreferences.setMockInitialValues({});
    final container = ProviderContainer(
      overrides: [
        effectiveProProvider.overrideWithValue(false),
        settingsBackupControllerProvider.overrideWith(
          _NoopSettingsBackupController.new,
        ),
      ],
    );
    addTearDown(container.dispose);

    final notifier = container.read(scheduledBackupSettingsProvider.notifier);
    await notifier.setEnabled(true);

    expect(container.read(scheduledBackupSettingsProvider).enabled, isTrue);
  });

  test('remote backup requires encryption even with Pro entitlement', () async {
    SharedPreferences.setMockInitialValues({});
    final container = ProviderContainer(
      overrides: [effectiveProProvider.overrideWithValue(true)],
    );
    addTearDown(container.dispose);

    final result = await container
        .read(settingsBackupControllerProvider)
        .createBackup(
          backupToLocal: false,
          backupToCloud: false,
          backupToS3: true,
        );

    expect(result.success, isFalse);
    expect(result.errorType, BackupErrorType.encryptionFailed);
  });

  test(
    'mutation waits for persisted schedule and preserves its other fields',
    () async {
      const persisted = ScheduledBackupSettings(
        enabled: true,
        frequency: BackupFrequency.monthly,
        preferredHour: 23,
        preferredMinute: 45,
        wifiOnly: false,
        keepBackupCount: 12,
        targets: {BackupTarget.s3},
      );
      SharedPreferences.setMockInitialValues({
        'scheduled_backup_settings': jsonEncode(persisted.toJson()),
      });
      final preferences = await SharedPreferences.getInstance();
      final preferencesLoad = Completer<SharedPreferences>();
      final container = ProviderContainer(
        overrides: [
          effectiveProProvider.overrideWithValue(true),
          localDataSharedPreferencesProvider.overrideWith(
            (ref, identity) => preferencesLoad.future,
          ),
          settingsBackupControllerProvider.overrideWith(
            _NoopSettingsBackupController.new,
          ),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(scheduledBackupSettingsProvider.notifier);

      final update = notifier.setFrequency(BackupFrequency.daily);
      await Future<void>.delayed(Duration.zero);
      expect(notifier.isResolved, isFalse);
      expect(
        jsonDecode(
          preferences.getString('scheduled_backup_settings')!,
        )['frequency'],
        BackupFrequency.monthly.name,
      );

      preferencesLoad.complete(preferences);
      await update;

      final resolved = container.read(scheduledBackupSettingsProvider);
      expect(notifier.isResolved, isTrue);
      expect(container.read(isScheduledBackupSettingsResolvedProvider), isTrue);
      expect(resolved.frequency, BackupFrequency.daily);
      expect(resolved.targets, {BackupTarget.s3});
      expect(resolved.preferredHour, 23);
      expect(resolved.preferredMinute, 45);
      expect(resolved.wifiOnly, isFalse);
      expect(resolved.keepBackupCount, 12);
      final stored =
          jsonDecode(preferences.getString('scheduled_backup_settings')!)
              as Map<String, dynamic>;
      expect(stored['frequency'], BackupFrequency.daily.name);
      expect(stored['targets'], [BackupTarget.s3.name]);
    },
  );

  test('schedule read error does not persist startup defaults', () async {
    const persisted = ScheduledBackupSettings(
      frequency: BackupFrequency.monthly,
      targets: {BackupTarget.networkShare},
    );
    SharedPreferences.setMockInitialValues({
      'scheduled_backup_settings': jsonEncode(persisted.toJson()),
    });
    final preferences = await SharedPreferences.getInstance();
    final preferencesLoad = Completer<SharedPreferences>();
    final container = ProviderContainer(
      overrides: [
        effectiveProProvider.overrideWithValue(true),
        localDataSharedPreferencesProvider.overrideWith(
          (ref, identity) => preferencesLoad.future,
        ),
        settingsBackupControllerProvider.overrideWith(
          _NoopSettingsBackupController.new,
        ),
      ],
    );
    addTearDown(container.dispose);
    final notifier = container.read(scheduledBackupSettingsProvider.notifier);
    final update = notifier.setWifiOnly(false);

    preferencesLoad.completeError(StateError('preferences unavailable'));
    await update;

    expect(notifier.isResolved, isFalse);
    final stored =
        jsonDecode(preferences.getString('scheduled_backup_settings')!)
            as Map<String, dynamic>;
    expect(stored['frequency'], BackupFrequency.monthly.name);
    expect(stored['targets'], [BackupTarget.networkShare.name]);
    expect(stored['wifi_only'], isTrue);
  });

  test(
    'scheduler provider rebuilds against the active account partition',
    () async {
      SharedPreferences.setMockInitialValues({});
      final accountA = LocalDataIdentity.authenticated('account-a');
      final accountB = LocalDataIdentity.authenticated('account-b');
      final container = ProviderContainer(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _TestIdentityNotifier(accountA),
          ),
        ],
      );
      addTearDown(container.dispose);
      final identityNotifier =
          container.read(localDataIdentityProvider.notifier)
              as _TestIdentityNotifier;

      final schedulerA = container.read(settingsBackupSchedulerProvider);
      await schedulerA.saveSettings(
        const ScheduledBackupSettings(enabled: true),
      );

      identityNotifier.setIdentity(accountB);
      final schedulerB = container.read(settingsBackupSchedulerProvider);

      expect(schedulerB, isNot(same(schedulerA)));
      expect((await schedulerB.getSettings()).enabled, isFalse);

      identityNotifier.setIdentity(accountA);
      expect(
        (await container.read(settingsBackupSchedulerProvider).getSettings())
            .enabled,
        isTrue,
      );
    },
  );
}
