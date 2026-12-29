// SPDX-License-Identifier: MIT
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/notifications/server_alert_settings.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

final class _FaultStorage extends FlutterSecureStorage {
  const _FaultStorage();
  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => throw StateError('private-settings-canary');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('settings failure logs only its type and a stable code', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final settings = ServerAlertSettings(
      identity: const LocalDataIdentity.guest(),
      storage: const _FaultStorage(),
    );
    await expectLater(settings.setPaid(true), throwsStateError);
    expect(logs.join(), contains('api.server_alert.failed'));
    expect(logs.join(), contains('errorCode=async_read_failed'));
    expect(logs.join(), isNot(contains('private-settings-canary')));
  });

  test('alerts default on for paid and keep an explicit opt-out', () async {
    final settings = ServerAlertSettings(
      identity: const LocalDataIdentity.guest(),
    );
    expect(await settings.read(), (enabled: true, paid: false));
    await settings.setPaid(true);
    expect(await settings.read(), (enabled: true, paid: true));
    await settings.setEnabled(false);
    await settings.setPaid(false);
    await settings.setPaid(true);
    expect(await settings.read(), (enabled: false, paid: true));
    final other = ServerAlertSettings(
      identity: LocalDataIdentity.authenticated('private-id'),
    );
    expect(await other.read(), (enabled: true, paid: false));
  });
}
