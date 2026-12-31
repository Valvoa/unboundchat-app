// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:battery_plus/battery_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:battery_plus_platform_interface/battery_plus_platform_interface.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:connectivity_plus_platform_interface/connectivity_plus_platform_interface.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:nm/nm.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_run_ledger.dart';
import 'package:unboundchat/services/backup/backup_scheduler.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart' as crypto;
import 'package:unboundchat/shared/providers/connectivity_monitor.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
// ignore: depend_on_referenced_packages
import 'package:upower/upower.dart';

import '../../../helpers/mock_services.dart';
import '../../../helpers/service_failure_logs.dart';

/// How the service behind the bus answers a new client.
enum _Bus {
  answers,

  /// The service is absent or refuses the call.
  fails,

  /// The connect error escapes into the zone and connect() never completes.
  leaks,

  /// No answer at all.
  hangs,
}

mixin _Client {
  static _Bus bus = _Bus.answers;
  static int created = 0;
  static final open = <_Client>{};
  static bool closeAnswers = true;

  Future<void> connect() {
    created++;
    open.add(this);
    switch (bus) {
      case _Bus.answers:
        return Future.value();
      case _Bus.fails:
        return Future.error(StateError('private-bus-failure'));
      case _Bus.leaks:
        unawaited(Future<void>.error(StateError('private-bus-failure')));
        return Completer<void>().future;
      case _Bus.hangs:
        return Completer<void>().future;
    }
  }

  Future<void> close() {
    if (!closeAnswers) return Completer<void>().future;
    open.remove(this);
    return Future.value();
  }
}

class _NetworkManager extends Fake
    with _Client
    implements NetworkManagerClient {
  @override
  NetworkManagerConnectivityState get connectivity =>
      NetworkManagerConnectivityState.full;

  @override
  String get primaryConnectionType => '802-3-ethernet';
}

class _UPower extends Fake with _Client implements UPowerClient {
  @override
  UPowerDevice get displayDevice => _Device();
}

class _Device extends Fake implements UPowerDevice {
  @override
  bool get isPresent => true;

  @override
  double get percentage => 77;

  @override
  UPowerDeviceState get state => UPowerDeviceState.discharging;
}

BackupJobPresentationHooks _dueBackupHooks(ScheduledBackupSettings settings) =>
    BackupJobPresentationHooks(
      disableSchedule: () async => fail('unexpected disable'),
      readSettings: () => settings,
      readEncryption: () => BackupJobEncryption(
        waitForResolution: () async {},
        readState: () => (
          isEncryptionEnabled: true,
          hasEncryptionKey: true,
          isLoading: false,
        ),
        getEncryptionKey: () async => const BackupEncryptionKeyMaterial(
          passphraseKdfSalt: 'salt',
          passphraseWrappingKey: 'passphrase',
          deviceWrappingKey: 'device',
          passphraseKdf: BackupPassphraseKdf.argon2id,
          argon2idParameters: crypto.argon2idV1Parameters,
          argon2idProfileVersion: 1,
        ),
      ),
      publishSuccess: (_, _) async => fail('unexpected success'),
      publishFailure: (_, _) async => fail('unexpected failure'),
      invalidateComprehensive: () {},
      invalidateLocal: () {},
      invalidateCloud: (_) {},
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    _Client.bus = _Bus.answers;
    _Client.created = 0;
    _Client.closeAnswers = true;
    _Client.open.clear();
    final connectivity = ConnectivityPlatform.instance;
    final battery = BatteryPlatform.instance;
    ConnectivityPlatform.instance = ConnectivityPlusLinuxPlugin()
      ..createClient = _NetworkManager.new;
    BatteryPlatform.instance = BatteryPlusLinuxPlugin()
      ..createClient = _UPower.new;
    addTearDown(() {
      ConnectivityPlatform.instance = connectivity;
      BatteryPlatform.instance = battery;
    });
  });

  for (final bus in _Bus.values) {
    testWidgets('50 connectivity probes leave no client open: ${bus.name}', (
      tester,
    ) async {
      _Client.bus = bus;
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final probe = container.read(connectivityCheckProvider);
      for (var i = 0; i < 50; i++) {
        final outcomes = <Object>[];
        unawaited(
          probe().then<void>(
            outcomes.add,
            onError: (Object error) => outcomes.add(error.runtimeType),
          ),
        );
        await tester.pump();
        await tester.pump(ConnectivityMonitor.probeTimeout);
        expect(outcomes, [
          switch (bus) {
            _Bus.answers => NetworkStatus.online,
            _Bus.hangs => TimeoutException,
            _ => StateError,
          },
        ]);
        expect(_Client.open, isEmpty, reason: 'probe $i');
      }
      expect(_Client.created, 50);
    });

    testWidgets('50 battery queries leave no client open: ${bus.name}', (
      tester,
    ) async {
      _Client.bus = bus;
      final service = BatteryService();
      addTearDown(service.dispose);
      for (var i = 0; i < 50; i++) {
        BatteryInfo? info;
        unawaited(service.getBatteryInfo().then((value) => info = value));
        await tester.pump();
        await tester.pump(InteractionBudgets.storage);
        expect(info?.level, bus == _Bus.answers ? 77 : null);
        expect(info?.isAvailable, bus == _Bus.answers);
        expect(_Client.open, isEmpty, reason: 'query $i');
      }
      // The level and the state take one client each; a failed level ends it.
      expect(_Client.created, bus == _Bus.answers ? 100 : 50);
    });
  }

  for (final bus in [_Bus.fails, _Bus.leaks, _Bus.hangs]) {
    testWidgets(
      '100 failed monitor checks in a row leave no client open: ${bus.name}',
      (tester) async {
        captureServiceFailureLogs();
        _Client.bus = bus;
        final container = ProviderContainer(
          overrides: [
            platformConnectivityStreamProvider.overrideWith(
              (_) => const Stream.empty(),
            ),
          ],
        );
        addTearDown(container.dispose);
        final statuses = <NetworkStatus>[];
        container.listen(networkStatusProvider, (_, next) {
          statuses.add(next);
        });
        await tester.pump();
        // Every expired traffic proof asks the platform again.
        while (_Client.created < 100) {
          ConnectivityMonitor.reportTrafficSuccess();
          await tester.pump(ConnectivityMonitor.trafficValidity);
          await tester.pump(ConnectivityMonitor.probeTimeout);
          expect(_Client.open, isEmpty, reason: 'check ${_Client.created}');
        }
        expect(statuses, contains(NetworkStatus.unknown));
        container.dispose();
        await tester.pump(ConnectivityMonitor.probeTimeout);
      },
    );
  }

  // The transport reader is the one SettingsBackupController binds. Only the
  // mobile scheduler keeps a pending backup, so the run needs that one here.
  for (final bus in [_Bus.fails, _Bus.hangs]) {
    testWidgets(
      'a due remote backup ends its network check at the deadline and leaves '
      'no client open: ${bus.name}',
      (tester) async {
        final logs = captureServiceFailureLogs();
        _Client.bus = bus;
        const settings = ScheduledBackupSettings(
          enabled: true,
          targets: {BackupTarget.s3},
        );
        SharedPreferences.setMockInitialValues({
          'scheduled_backup_settings': jsonEncode(settings.toJson()),
          'pending_scheduled_backup': 'due',
        });
        final root = Directory.systemTemp.createTempSync('linux-bus-backup-');
        addTearDown(() => root.deleteSync(recursive: true));
        final ledger = BackupRunLedger(rootDirectory: () async => root);
        final container = ProviderContainer(
          overrides: [
            backupServiceProvider.overrideWithValue(MockBackupService()),
            settingsBackupSchedulerProvider.overrideWithValue(
              MobileBackupScheduler(runLedger: ledger),
            ),
          ],
        );
        addTearDown(container.dispose);

        var finished = false;
        unawaited(
          container
              .read(settingsBackupControllerProvider)
              .runForegroundBackup(
                engine: BackupJobEngine(runLedger: ledger),
                lifetime: BackupCallerLifetime(),
                hooks: _dueBackupHooks(settings),
                mode: BackupForegroundMode.homeMobile,
              )
              .whenComplete(() => finished = true),
        );
        // The run ledger locks a real file before the network is asked.
        for (var i = 0; i < 500 && _Client.created == 0 && !finished; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 2)),
          );
          await tester.pump();
        }
        expect(_Client.created, 1);

        await tester.pump(
          ConnectivityMonitor.probeTimeout - const Duration(milliseconds: 1),
        );
        expect(finished, bus == _Bus.fails);
        await tester.pump(const Duration(milliseconds: 1));
        expect(
          (finished: finished, open: _Client.open.length),
          (finished: true, open: 0),
        );
        expect(_Client.created, 1);
        expect(
          logs.where((line) => line.contains('operation=pending_execution')),
          [contains('event=backup.scheduled_run.failed')],
        );
      },
    );
  }

  testWidgets('a close that never answers is reported', (tester) async {
    final logs = captureServiceFailureLogs();
    _Client.bus = _Bus.fails;
    _Client.closeAnswers = false;
    final container = ProviderContainer();
    addTearDown(container.dispose);
    unawaited(
      container
          .read(connectivityCheckProvider)()
          .then<void>((_) {}, onError: (Object _) {}),
    );
    await tester.pump();
    await tester.pump(InteractionBudgets.storage);
    expect(
      logs.where(
        (line) =>
            line.contains('phase=client_cleanup') &&
            line.contains('timedOut=true'),
      ),
      hasLength(1),
    );
    expect(logs.join('\n'), isNot(contains('private-bus-failure')));
  });
}
