// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_auth/local_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;

const _testArgon2idParameters = crypto_isolate.Argon2idParameters(
  memoryKiB: 64,
  iterations: 1,
  parallelism: 1,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final logLines = <String>[];
  final secureStore = <String, String>{};

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    secureStore.clear();
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          final args =
              (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
          switch (call.method) {
            case 'read':
              return secureStore[args['key'] as String?];
            case 'write':
              secureStore[args['key'] as String] = args['value'] as String;
              return null;
            case 'delete':
              secureStore.remove(args['key'] as String);
              return null;
            default:
              return null;
          }
        });
    logLines.clear();
    AppLogger.instance.installSessionSink(logLines.add);
  });

  tearDown(() {
    AppLogger.instance.clearSessionSink();
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  ProviderContainer createContainer({
    Future<bool> Function()? biometricAuthenticator,
    MethodChannel? snapshotPrivacyChannel,
  }) {
    return ProviderContainer(
      overrides: [
        appLockServiceProvider.overrideWith(
          () => AppLockService(
            biometricAuthenticator: biometricAuthenticator,
            snapshotPrivacyChannel: snapshotPrivacyChannel,
            secureStorage: SecureStorageService(
              argon2idParameters: _testArgon2idParameters,
            ),
          ),
        ),
      ],
    );
  }

  Future<void> waitUntilResolved(ProviderContainer container) async {
    while (!container.read(appLockServiceProvider).isResolved) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  test('snapshot bridge failure emits only registered metadata', () async {
    const privacy = MethodChannel('com.marko.unboundchat/snapshot_privacy');
    const privateDetail = 'synthetic-private-native-payload';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(privacy, (_) async {
      throw PlatformException(
        code: 'synthetic_failure',
        message: privateDetail,
      );
    });
    addTearDown(() => messenger.setMockMethodCallHandler(privacy, null));
    final container = createContainer(snapshotPrivacyChannel: privacy);
    addTearDown(container.dispose);
    await waitUntilResolved(container);
    final line = logLines.singleWhere(
      (line) =>
          line.contains('event=settings.app_lock_snapshot_bridge.degraded'),
    );
    expect(
      line.split('app_lock_snapshot_bridge.degraded ').last.split(' '),
      unorderedEquals([
        'reason=channel_unavailable',
        'failureType=ApplicationError',
      ]),
    );
    expect(line, contains('WARNING'));
    expect(logLines.join('\n'), isNot(contains(privateDetail)));
  });

  test('rejected PIN emits warning without any PIN-derived field', () async {
    const enteredPin = '731946';
    final container = createContainer();
    addTearDown(container.dispose);
    final service = container.read(appLockServiceProvider.notifier);
    await waitUntilResolved(container);
    await service.setPin('864209');
    await service.setMode(AppLockMode.pin);

    expect(await service.unlock(pin: enteredPin), isFalse);

    final line = logLines.singleWhere(
      (line) => line.contains('event=settings.app_lock_unlock.degraded'),
    );
    expect(line, contains('WARNING'));
    expect(line, contains('attempt=1'));
    expect(line.split('app_lock_unlock.degraded ').last, 'attempt=1');
    expect(line, isNot(contains(enteredPin)));
    expect(line, isNot(contains('length=${enteredPin.length}')));
    expect(line, isNot(contains('pin=')));
    expect(line, isNot(contains('hash=')));
  });

  test('biometric lockout emits blocked, not unlock degraded', () async {
    final container = createContainer(
      biometricAuthenticator: () async => throw const LocalAuthException(
        code: LocalAuthExceptionCode.temporaryLockout,
      ),
    );
    addTearDown(container.dispose);
    final service = container.read(appLockServiceProvider.notifier);
    await waitUntilResolved(container);
    await service.setMode(AppLockMode.biometric);

    expect(await service.authenticateWithBiometrics(), isFalse);

    expect(
      logLines.where(
        (line) => line.contains('event=settings.app_lock_unlock.blocked'),
      ),
      hasLength(1),
    );
    expect(
      logLines,
      isNot(contains(contains('event=settings.app_lock_unlock.degraded'))),
    );
    expect(
      logLines,
      contains(
        allOf(
          contains('event=settings.app_lock_biometric.degraded'),
          contains('reason=temporary_lockout'),
        ),
      ),
    );
  });
  group('biometric prompt outcome logging (chatapp-hx98.6)', () {
    Future<void> authenticateThrowing(Object error) async {
      final container = createContainer(
        biometricAuthenticator: () async => throw error,
      );
      addTearDown(container.dispose);
      final service = container.read(appLockServiceProvider.notifier);
      await waitUntilResolved(container);
      await service.setMode(AppLockMode.biometric);
      logLines.clear();
      expect(await service.authenticateWithBiometrics(), isFalse);
    }

    List<String> errorLines() => logLines
        .where((line) => line.contains('event=auth.biometric_authentication'))
        .toList();

    List<String> degradedLines() => logLines
        .where((line) => line.contains('event=settings.app_lock_biometric'))
        .toList();

    // Android maps both the back gesture and the negative button to
    // userCanceled; iOS maps LAErrorUserCancel to it and LAErrorSystemCancel
    // to systemCanceled.
    const dismissals = {
      LocalAuthExceptionCode.userCanceled: 'user_canceled',
      LocalAuthExceptionCode.systemCanceled: 'system_canceled',
      LocalAuthExceptionCode.userRequestedFallback: 'fallback_requested',
      LocalAuthExceptionCode.timeout: 'timeout',
    };
    for (final MapEntry(key: code, value: reason) in dismissals.entries) {
      test('$reason logs a single warning and no error', () async {
        await authenticateThrowing(LocalAuthException(code: code));

        expect(degradedLines(), hasLength(1));
        expect(degradedLines().single, contains('WARNING'));
        expect(degradedLines().single, contains('reason=$reason'));
        expect(errorLines(), isEmpty);
        expect(logLines.where((line) => line.contains('ERROR')), isEmpty);
      });
    }

    for (final code in const [
      LocalAuthExceptionCode.deviceError,
      LocalAuthExceptionCode.unknownError,
      LocalAuthExceptionCode.uiUnavailable,
    ]) {
      test('${code.name} stays an error', () async {
        await authenticateThrowing(LocalAuthException(code: code));

        expect(degradedLines(), hasLength(1));
        expect(errorLines(), hasLength(1));
        expect(errorLines().single, contains('ERROR'));
      });
    }

    test('a non-plugin exception stays an error', () async {
      await authenticateThrowing(StateError('platform channel broke'));

      expect(degradedLines().single, contains('reason=unknown'));
      expect(errorLines(), hasLength(1));
    });
  });
}
