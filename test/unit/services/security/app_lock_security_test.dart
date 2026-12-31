// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// The platform fake distinguishes persisted preferences from the local cache.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;

import '../../../helpers/app_lock_startup_cases.dart';

const _testArgon2idParameters = crypto_isolate.Argon2idParameters(
  memoryKiB: 64,
  iterations: 1,
  parallelism: 1,
);

Map<String, dynamic> _expectPinFreeRecord(
  String encoded, {
  required List<String> keys,
  required List<String> pins,
}) {
  final decoded = jsonDecode(encoded);
  _expectNoPlaintextPin(decoded, pins);
  expect(decoded, isA<Map<String, dynamic>>());
  final record = decoded as Map<String, dynamic>;
  expect(record.keys, unorderedEquals(keys));
  final integerFields = <String, Matcher>{
    'version': equals(1),
    'kdf_version': equals(1),
    'memory_kib': equals(_testArgon2idParameters.memoryKiB),
    'iterations': equals(_testArgon2idParameters.iterations),
    'parallelism': equals(_testArgon2idParameters.parallelism),
    'key_length': equals(_testArgon2idParameters.keyLengthBytes),
    'pin_length': inInclusiveRange(4, 6),
  };
  for (final entry in record.entries) {
    final field = entry.key;
    final value = entry.value;
    if (integerFields.containsKey(field)) {
      expect(value, allOf(isA<int>(), integerFields[field]!));
    } else if (field == 'phase') {
      // Production uses private encoders with literals, not a public enum.
      expect(value, allOf(isA<String>(), isIn(['prepared', 'committed'])));
      expect(
        value,
        keys.contains('rollback_digest') ? 'prepared' : 'committed',
      );
    } else if (field.endsWith('_digest')) {
      expect(value, isA<String>());
      expect(value, matches(RegExp(r'^[0-9a-f]{64}$')));
      for (final pin in pins) {
        expect(value, isNot(sha256.convert(utf8.encode(pin)).toString()));
      }
    } else if (field == 'kdf') {
      expect(value, 'ARGON2ID');
    } else if (field == 'salt' || field == 'hash') {
      expect(value, isA<String>());
      expect(base64Decode(value as String), hasLength(32));
    } else {
      fail('Unexpected record field: $field');
    }
  }
  return record;
}

void _expectNoPlaintextPin(Object? value, List<String> pins) {
  if (value is Map) {
    for (final child in value.values) {
      _expectNoPlaintextPin(child, pins);
    }
  } else if (value is List) {
    for (final child in value) {
      _expectNoPlaintextPin(child, pins);
    }
  } else {
    // Random hash bytes can spell a PIN by chance; only whole values are leaks.
    for (final pin in pins) {
      expect(value, isNot(pin));
      final numericPin = int.tryParse(pin);
      if (numericPin != null && value is num) {
        expect(value, isNot(numericPin));
      }
    }
  }
}

const _activationKey = 'app_lock_pin_setup_activation_previous_mode';

final class _InterruptedModeStore extends InMemorySharedPreferencesStore {
  _InterruptedModeStore({required this.refuseRemoval})
    : super.withData({'flutter.$_activationKey': AppLockMode.disabled.index});

  final bool refuseRemoval;

  @override
  Future<bool> remove(String key) async {
    if (refuseRemoval && key == 'flutter.$_activationKey') return false;
    return super.remove(key);
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (!refuseRemoval && key == 'flutter.app_lock_mode') return false;
    return super.setValue(valueType, key, value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Map<String, String> secureStore;
  late List<ProviderContainer> containers;
  late DateTime now;
  late String? failReadKey;
  late String? failWriteKey;
  late String? failDeleteKey;
  late Map<String, int> readCounts;
  late Map<String, int> writeCounts;
  late Map<String, int> failReadOnCall;
  late Map<String, int> failWriteOnCall;
  String? pausedWriteKey;
  Completer<void>? writeEntered;
  Completer<void>? releaseWrite;

  setUp(() {
    pausedWriteKey = null;
    writeEntered = null;
    releaseWrite = null;
    SharedPreferences.setMockInitialValues({});
    secureStore = <String, String>{};
    containers = <ProviderContainer>[];
    now = DateTime.utc(2030, 1, 1, 12);
    failReadKey = null;
    failWriteKey = null;
    failDeleteKey = null;
    readCounts = <String, int>{};
    writeCounts = <String, int>{};
    failReadOnCall = <String, int>{};
    failWriteOnCall = <String, int>{};

    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          final args =
              (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
          final key = args['key'] as String?;
          switch (call.method) {
            case 'read':
              final readCall = readCounts.update(
                key!,
                (count) => count + 1,
                ifAbsent: () => 1,
              );
              if (key == failReadKey || failReadOnCall[key] == readCall) {
                throw PlatformException(code: 'forced_read_failure');
              }
              return secureStore[key];
            case 'write':
              final writeCall = writeCounts.update(
                key!,
                (count) => count + 1,
                ifAbsent: () => 1,
              );
              if (key == failWriteKey || failWriteOnCall[key] == writeCall) {
                throw PlatformException(code: 'forced_write_failure');
              }
              if (key == pausedWriteKey) {
                writeEntered!.complete();
                await releaseWrite!.future;
              }
              secureStore[key] = args['value'] as String;
              return null;
            case 'delete':
              if (key == failDeleteKey) {
                throw PlatformException(code: 'forced_delete_failure');
              }
              secureStore.remove(key);
              return null;
            default:
              return null;
          }
        });
  });

  tearDown(() {
    for (final container in containers) {
      container.dispose();
    }
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  ({ProviderContainer container, AppLockService service}) createService({
    LocalDataIdentity identity = const LocalDataIdentity.guest(),
  }) {
    final storage = SecureStorageService(
      localDataIdentity: identity,
      argon2idParameters: _testArgon2idParameters,
    );
    final container = ProviderContainer(
      overrides: [
        appLockServiceProvider.overrideWith(
          () => AppLockService(secureStorage: storage, clock: () => now),
        ),
      ],
    );
    containers.add(container);
    return (
      container: container,
      service: container.read(appLockServiceProvider.notifier),
    );
  }

  Future<void> waitUntilResolved(ProviderContainer container) async {
    while (!container.read(appLockServiceProvider).isResolved) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  group('PIN-free record assertion', () {
    test('walks maps and lists at any depth for string and numeric PINs', () {
      for (final pinValue in <Object>['1234', 1234, 1234.0]) {
        expect(
          () => _expectNoPlaintextPin(
            {
              'outer': [
                {
                  'inner': [pinValue],
                },
              ],
            },
            ['1234'],
          ),
          throwsA(isA<TestFailure>()),
        );
      }
      _expectNoPlaintextPin(
        {
          'outer': [null, true, 1, 'a1234b'],
        },
        ['1234'],
      );
    });

    for (final phase in ['prepared', 'committed']) {
      final journal = <String, dynamic>{
        'version': 1,
        'phase': phase,
        'candidate_digest': '${'a' * 60}1234',
        if (phase == 'prepared') 'rollback_digest': '${'b' * 58}567890',
      };

      test('$phase allows PIN substrings inside digests', () {
        _expectPinFreeRecord(
          jsonEncode(journal),
          keys: journal.keys.toList(),
          pins: ['1234', '567890'],
        );
      });

      for (final field in [...journal.keys, 'pin']) {
        for (final pin in ['1234', '567890']) {
          test('$phase rejects plaintext $pin in $field', () {
            expect(
              () => _expectPinFreeRecord(
                jsonEncode({...journal, field: pin}),
                keys: journal.keys.toList(),
                pins: ['1234', '567890'],
              ),
              throwsA(isA<TestFailure>()),
            );
          });
        }
      }

      test('$phase rejects unexpected and missing fields', () {
        for (final record in [
          {...journal, 'extra': 'not a PIN'},
          {...journal}..remove('candidate_digest'),
        ]) {
          expect(
            () => _expectPinFreeRecord(
              jsonEncode(record),
              keys: journal.keys.toList(),
              pins: ['1234', '567890'],
            ),
            throwsA(isA<TestFailure>()),
          );
        }
      });

      for (final entry in <String, Object?>{
        'nested map': {'pin': '1234'},
        'nested list': [
          {
            'values': [1234],
          },
        ],
        'number': 1234,
        'unknown phase': 'unknown',
        'null': null,
        'boolean': true,
      }.entries) {
        test('$phase rejects ${entry.key} in a scalar field', () {
          expect(
            () => _expectPinFreeRecord(
              jsonEncode({...journal, 'phase': entry.value}),
              keys: journal.keys.toList(),
              pins: ['1234', '567890'],
            ),
            throwsA(isA<TestFailure>()),
          );
        });
      }

      test('$phase rejects non-integer and unsupported versions', () {
        for (final version in <Object>[
          '1',
          1.0,
          2,
          false,
          <String, Object>{},
        ]) {
          expect(
            () => _expectPinFreeRecord(
              jsonEncode({...journal, 'version': version}),
              keys: journal.keys.toList(),
              pins: ['1234', '567890'],
            ),
            throwsA(isA<TestFailure>()),
          );
        }
      });

      for (final field in [
        'candidate_digest',
        if (phase == 'prepared') 'rollback_digest',
      ]) {
        test('$phase rejects malformed and unsalted $field', () {
          for (final digest in [
            null,
            1234,
            {'pin': '1234'},
            ['1234'],
            'a' * 63,
            'a' * 65,
            'A' * 64,
            'g' * 64,
            sha256.convert(utf8.encode('1234')).toString(),
            sha256.convert(utf8.encode('567890')).toString(),
          ]) {
            expect(
              () => _expectPinFreeRecord(
                jsonEncode({...journal, field: digest}),
                keys: journal.keys.toList(),
                pins: ['1234', '567890'],
              ),
              throwsA(isA<TestFailure>()),
            );
          }
        });
      }
    }
  });

  test(
    'active PIN mode without a verifier refuses unproved replacement',
    () async {
      SharedPreferences.setMockInitialValues({
        'app_lock_mode': AppLockMode.pin.index,
      });
      final pair = createService();
      await waitUntilResolved(pair.container);
      expect(
        pair.container.read(appLockServiceProvider).settings.mode,
        AppLockMode.pin,
      );
      expect(secureStore['app_lock_pin_verifier_v1'], isNull);
      expect(await pair.service.setPin('5678'), isFalse);
      expect(secureStore['app_lock_pin_verifier_v1'], isNull);
      expect(writeCounts['app_lock_pin_verifier_candidate_v1'] ?? 0, 0);
    },
  );

  for (final invalidation in ['expiry', 'explicit close']) {
    for (final heldKey in [
      'app_lock_pin_verifier_candidate_v1',
      'app_lock_pin_verifier_v1',
    ]) {
      test(
        'PIN proof $invalidation joins held $heldKey and refuses further dispatch',
        () async {
          final pair = createService();
          await waitUntilResolved(pair.container);
          await pair.service.setPin('1234');
          await pair.service.setMode(AppLockMode.pin);
          final original = secureStore['app_lock_pin_verifier_v1'];
          final proof = await pair.service.authorizePinChange('1234');
          expect(proof, isNotNull);
          final preparedBefore =
              writeCounts['app_lock_pin_verifier_transaction_v1'] ?? 0;
          final commitsBefore =
              writeCounts['app_lock_pin_verifier_commit_v1'] ?? 0;
          pausedWriteKey = heldKey;
          writeEntered = Completer<void>();
          releaseWrite = Completer<void>();
          var settled = false;
          final changing = pair.service.setPin('5678', changeProof: proof).then(
            (value) {
              settled = true;
              return value;
            },
          );
          await writeEntered!.future.timeout(const Duration(seconds: 2));
          try {
            if (invalidation == 'expiry') {
              now = now.add(const Duration(minutes: 2));
            } else {
              proof!.close();
            }
            await Future<void>.delayed(Duration.zero);
            expect(settled, isFalse);
          } finally {
            pausedWriteKey = null;
            releaseWrite!.complete();
          }
          expect(await changing, isFalse);
          expect(secureStore['app_lock_pin_verifier_v1'], original);
          expect(await pair.service.verifyPin('1234'), isTrue);
          expect(
            secureStore.containsKey('app_lock_pin_verifier_transaction_v1'),
            isFalse,
          );
          expect(
            secureStore.containsKey('app_lock_pin_verifier_candidate_v1'),
            isFalse,
          );
          // Candidate hold permits no new prepared/commit write. An already
          // dispatched active write is joined and rolled back, without commit.
          expect(
            (writeCounts['app_lock_pin_verifier_transaction_v1'] ?? 0) -
                preparedBefore,
            heldKey == 'app_lock_pin_verifier_candidate_v1' ? 0 : 1,
          );
          expect(
            (writeCounts['app_lock_pin_verifier_commit_v1'] ?? 0) -
                commitsBefore,
            0,
          );
        },
      );
    }
  }

  test('an existing PIN cannot be replaced without current proof', () async {
    final pair = createService();
    await waitUntilResolved(pair.container);
    expect(await pair.service.setPin('1234'), isTrue);
    final original = secureStore['app_lock_pin_verifier_v1'];
    expect(await pair.service.setPin('5678'), isFalse);
    expect(secureStore['app_lock_pin_verifier_v1'], original);
    expect(await pair.service.verifyPin('1234'), isTrue);
  });

  test('new PIN uses a device-wide salted Argon2id verifier', () async {
    final pair = createService(
      identity: LocalDataIdentity.authenticated('account-one'),
    );
    await waitUntilResolved(pair.container);

    expect(await pair.service.setPin('123456'), isTrue);

    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getString('app_lock_pin_hash'), isNull);
    expect(preferences.getInt('app_lock_pin_length'), 6);
    final encoded = secureStore['app_lock_pin_verifier_v1'];
    expect(encoded, isNotNull);
    final verifier = _expectPinFreeRecord(
      encoded!,
      keys: [
        'version',
        'kdf',
        'kdf_version',
        'memory_kib',
        'iterations',
        'parallelism',
        'key_length',
        'pin_length',
        'salt',
        'hash',
      ],
      pins: ['123456'],
    );
    expect(verifier['version'], 1);
    expect(verifier['kdf_version'], 1);
    expect(verifier['memory_kib'], _testArgon2idParameters.memoryKiB);
    expect(verifier['iterations'], _testArgon2idParameters.iterations);
    expect(verifier['parallelism'], _testArgon2idParameters.parallelism);
    expect(verifier['key_length'], _testArgon2idParameters.keyLengthBytes);
    expect(base64Decode(verifier['salt'] as String), hasLength(32));
    final hash = base64Decode(verifier['hash'] as String);
    expect(hash, hasLength(32));
    expect(hash, isNot(sha256.convert(utf8.encode('123456')).bytes));
    expect(verifier['kdf'], 'ARGON2ID');
    expect(verifier['salt'], isNotEmpty);
    expect(verifier['hash'], isNotEmpty);
    expect(verifier['pin_length'], 6);
    expect(
      secureStore.keys.where((key) => key.endsWith('app_lock_pin_verifier_v1')),
      ['app_lock_pin_verifier_v1'],
    );
    expect(await pair.service.getPinLength(), 6);
  });

  test('successful first setup activates only with PIN mode', () async {
    final pair = createService();
    await waitUntilResolved(pair.container);

    expect(await pair.service.setPin('123456', forSetup: true), isTrue);
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getBool('app_lock_pin_requires_fresh_setup'), isTrue);
    expect(await pair.service.verifyPin('123456'), isFalse);

    await pair.service.setMode(AppLockMode.pin);

    expect(pair.service.settings.mode, AppLockMode.pin);
    expect(preferences.getInt('app_lock_mode'), AppLockMode.pin.index);
    expect(
      preferences.containsKey('app_lock_pin_requires_fresh_setup'),
      isFalse,
    );
    expect(
      preferences.containsKey('app_lock_pin_setup_activation_previous_mode'),
      isFalse,
    );
    expect(await pair.service.verifyPin('123456'), isTrue);
  });

  test('restart rejects a staged setup that was never activated', () async {
    var pair = createService();
    await waitUntilResolved(pair.container);
    await pair.service.setMode(AppLockMode.biometric);
    expect(await pair.service.setPin('1234', forSetup: true), isTrue);
    expect(secureStore.containsKey('app_lock_pin_verifier_v1'), isTrue);

    pair.container.dispose();
    containers.remove(pair.container);
    pair = createService();
    await waitUntilResolved(pair.container);

    expect(pair.service.settings.mode, AppLockMode.biometric);
    expect(await pair.service.verifyPin('1234'), isFalse);
    expect(await pair.service.hasPin(), isFalse);
    expect(secureStore.containsKey('app_lock_pin_verifier_v1'), isFalse);
    await expectLater(pair.service.setMode(AppLockMode.pin), throwsStateError);
    expect(pair.service.settings.mode, AppLockMode.biometric);
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getInt('app_lock_mode'), AppLockMode.biometric.index);
  });

  test('PIN mode rejects missing setup without deferring activation', () async {
    final pair = createService();
    await waitUntilResolved(pair.container);

    await expectLater(pair.service.setMode(AppLockMode.pin), throwsStateError);
    expect(pair.service.settings.mode, AppLockMode.disabled);
    expect(await pair.service.setPin('1234'), isTrue);
    expect(pair.service.settings.mode, AppLockMode.disabled);
    await pair.service.setMode(AppLockMode.pin);

    expect(pair.service.settings.mode, AppLockMode.pin);
    expect(await pair.service.verifyPin('1234'), isTrue);
  });

  test('restart rejects setup stopped before PIN mode commit', () async {
    var pair = createService();
    await waitUntilResolved(pair.container);
    await pair.service.setMode(AppLockMode.biometric);
    expect(await pair.service.setPin('1234', forSetup: true), isTrue);
    final preferences = await SharedPreferences.getInstance();
    expect(
      await preferences.setInt(
        'app_lock_pin_setup_activation_previous_mode',
        AppLockMode.biometric.index,
      ),
      isTrue,
    );
    expect(
      await preferences.remove('app_lock_pin_requires_fresh_setup'),
      isTrue,
    );

    pair.container.dispose();
    containers.remove(pair.container);
    pair = createService();
    await waitUntilResolved(pair.container);

    expect(pair.service.settings.mode, AppLockMode.biometric);
    expect(await pair.service.verifyPin('1234'), isFalse);
    expect(preferences.getBool('app_lock_pin_requires_fresh_setup'), isTrue);
    expect(
      preferences.containsKey('app_lock_pin_setup_activation_previous_mode'),
      isFalse,
    );
  });

  test('restart finishes setup after PIN mode commit', () async {
    var pair = createService();
    await waitUntilResolved(pair.container);
    await pair.service.setMode(AppLockMode.biometric);
    expect(await pair.service.setPin('1234', forSetup: true), isTrue);
    final preferences = await SharedPreferences.getInstance();
    expect(
      await preferences.setInt(
        'app_lock_pin_setup_activation_previous_mode',
        AppLockMode.biometric.index,
      ),
      isTrue,
    );
    expect(
      await preferences.remove('app_lock_pin_requires_fresh_setup'),
      isTrue,
    );
    expect(
      await preferences.setInt('app_lock_mode', AppLockMode.pin.index),
      isTrue,
    );

    pair.container.dispose();
    containers.remove(pair.container);
    pair = createService();
    await waitUntilResolved(pair.container);

    expect(pair.service.settings.mode, AppLockMode.pin);
    expect(await pair.service.verifyPin('1234'), isTrue);
    expect(
      preferences.containsKey('app_lock_pin_setup_activation_previous_mode'),
      isFalse,
    );
  });

  test('restart finishes a cancelled activation rollback', () async {
    var pair = createService();
    await waitUntilResolved(pair.container);
    await pair.service.setMode(AppLockMode.biometric);
    expect(await pair.service.setPin('1234', forSetup: true), isTrue);
    final preferences = await SharedPreferences.getInstance();
    expect(
      await preferences.setInt(
        'app_lock_pin_setup_activation_previous_mode',
        AppLockMode.values.length + AppLockMode.biometric.index,
      ),
      isTrue,
    );
    expect(
      await preferences.remove('app_lock_pin_requires_fresh_setup'),
      isTrue,
    );
    expect(
      await preferences.setInt('app_lock_mode', AppLockMode.pin.index),
      isTrue,
    );

    pair.container.dispose();
    containers.remove(pair.container);
    pair = createService();
    await waitUntilResolved(pair.container);

    expect(pair.service.settings.mode, AppLockMode.biometric);
    expect(await pair.service.verifyPin('1234'), isFalse);
    expect(preferences.getBool('app_lock_pin_requires_fresh_setup'), isTrue);
    expect(
      preferences.containsKey('app_lock_pin_setup_activation_previous_mode'),
      isFalse,
    );
  });

  test('failed secure cleanup keeps staged setup durably inactive', () async {
    var pair = createService();
    await waitUntilResolved(pair.container);
    await pair.service.setMode(AppLockMode.biometric);
    failDeleteKey = 'app_lock_pin_verifier_transaction_v1';

    await expectLater(
      pair.service.setPin('1234', forSetup: true),
      throwsA(isA<SecureStorageException>()),
    );
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getBool('app_lock_pin_requires_fresh_setup'), isTrue);
    expect(secureStore.containsKey('app_lock_pin_verifier_v1'), isTrue);

    failDeleteKey = null;
    pair.container.dispose();
    containers.remove(pair.container);
    pair = createService();
    await waitUntilResolved(pair.container);
    expect(await pair.service.verifyPin('1234'), isFalse);
    expect(await pair.service.hasPin(), isFalse);
  });

  for (final retry in [false, true]) {
    test(
      'unfinished activation rollback survives ${retry ? 'retry' : 'discard'}',
      () async {
        final pair = createService();
        await waitUntilResolved(pair.container);
        await pair.service.setMode(AppLockMode.biometric);
        await pair.service.setPin('1234', forSetup: true);
        final preferences = await SharedPreferences.getInstance();
        // Persisted residue after activation wrote PIN mode and rollback failed,
        // while the in-memory service still shows biometric mode.
        await preferences.setInt('app_lock_mode', AppLockMode.pin.index);
        await preferences.setInt(
          'app_lock_pin_setup_activation_previous_mode',
          AppLockMode.values.length + AppLockMode.biometric.index,
        );
        if (retry) {
          expect(await pair.service.setPin('567890', forSetup: true), isTrue);
        } else {
          await pair.service.discardUnconfirmedPinSetup();
        }
        expect(
          preferences.getInt('app_lock_mode'),
          AppLockMode.biometric.index,
        );
        final restarted = createService();
        await waitUntilResolved(restarted.container);
        expect(restarted.service.settings.mode, AppLockMode.biometric);
        expect(await restarted.service.verifyPin('1234'), isFalse);
        expect(await restarted.service.verifyPin('567890'), isFalse);
      },
    );
  }

  test(
    'stale setup cleanup preserves a committed PIN without an activation intent',
    () async {
      final pair = createService();
      await waitUntilResolved(pair.container);
      await pair.service.setMode(AppLockMode.biometric);
      await pair.service.setPin('1234', forSetup: true);
      final preferences = await SharedPreferences.getInstance();
      await preferences.setInt('app_lock_mode', AppLockMode.pin.index);
      await preferences.remove('app_lock_pin_requires_fresh_setup');
      await pair.service.discardUnconfirmedPinSetup();
      expect(secureStore.containsKey('app_lock_pin_verifier_v1'), isTrue);
      final restarted = createService();
      await waitUntilResolved(restarted.container);
      expect(restarted.service.settings.mode, AppLockMode.pin);
      expect(await restarted.service.verifyPin('1234'), isTrue);
    },
  );

  test('activation refuses a missing staged verifier', () async {
    final pair = createService();
    await waitUntilResolved(pair.container);
    await pair.service.setMode(AppLockMode.biometric);
    expect(await pair.service.setPin('1234', forSetup: true), isTrue);
    secureStore.remove('app_lock_pin_verifier_v1');

    await expectLater(pair.service.setMode(AppLockMode.pin), throwsStateError);

    final preferences = await SharedPreferences.getInstance();
    expect(pair.service.settings.mode, AppLockMode.biometric);
    expect(preferences.getInt('app_lock_mode'), AppLockMode.biometric.index);
    expect(preferences.getBool('app_lock_pin_requires_fresh_setup'), isTrue);
  });

  test('a completed save in disabled mode is not reused later', () async {
    SharedPreferences.setMockInitialValues({
      'app_lock_mode': AppLockMode.disabled.index,
    });
    final pair = createService();
    await waitUntilResolved(pair.container);

    // This is the state left when the screen times out but the non-canceling
    // secure-storage write finishes later. A later mode choice must ask for a
    // fresh PIN instead of silently enabling this one.
    expect(await pair.service.setPin('1234'), isTrue);
    expect(secureStore.containsKey('app_lock_pin_verifier_v1'), isTrue);

    expect(await pair.service.hasPin(), isFalse);
    expect(secureStore.containsKey('app_lock_pin_verifier_v1'), isFalse);

    expect(await pair.service.setPin('567890'), isTrue);
    await pair.service.setMode(AppLockMode.pin);
    expect(await pair.service.verifyPin('567890'), isTrue);
  });

  test(
    'PIN change requires fresh single-use proof of the current verifier',
    () async {
      final pair = createService();
      await waitUntilResolved(pair.container);
      await pair.service.setPin('1234');
      await pair.service.setMode(AppLockMode.pin);
      final original = secureStore['app_lock_pin_verifier_v1'];
      expect(await pair.service.authorizePinChange('0000'), isNull);
      expect(await pair.service.authorizePinChange('1234'), isNull);
      expect(secureStore['app_lock_pin_verifier_v1'], original);
      now = now.add(const Duration(seconds: 1));
      final proof = await pair.service.authorizePinChange('1234');
      expect(proof, isNotNull);
      expect(await pair.service.setPin('5678', changeProof: proof), isTrue);
      expect(await pair.service.setPin('9876', changeProof: proof), isFalse);
      expect(await pair.service.verifyPin('5678'), isTrue);
    },
  );

  test('expired or other-service proof cannot replace a verifier', () async {
    final pair = createService();
    await waitUntilResolved(pair.container);
    await pair.service.setPin('1234');
    await pair.service.setMode(AppLockMode.pin);
    final proof = await pair.service.authorizePinChange('1234');
    final restarted = createService();
    await waitUntilResolved(restarted.container);
    expect(await restarted.service.setPin('5678', changeProof: proof), isFalse);
    now = now.add(const Duration(minutes: 2));
    expect(await pair.service.setPin('5678', changeProof: proof), isFalse);
    expect(await pair.service.verifyPin('1234'), isTrue);
  });

  test(
    'verifier change and disposed issuer invalidate unused PIN authority',
    () async {
      final pair = createService();
      await waitUntilResolved(pair.container);
      await pair.service.setPin('1234');
      await pair.service.setMode(AppLockMode.pin);
      final proof = await pair.service.authorizePinChange('1234');
      final second = await pair.service.authorizePinChange('1234');
      expect(await pair.service.setPin('5678', changeProof: second), isTrue);
      expect(await pair.service.setPin('9876', changeProof: proof), isFalse);
      final current = await pair.service.authorizePinChange('5678');
      pair.container.dispose();
      containers.remove(pair.container);
      // A retired service may finish no new secure mutation.
      expect(await pair.service.setPin('9876', changeProof: current), isFalse);
      expect(await createService().service.verifyPin('5678'), isTrue);
    },
  );

  for (final heldKey in [
    'app_lock_pin_verifier_candidate_v1',
    'app_lock_pin_verifier_v1',
  ]) {
    test(
      'revoked PIN owner joins held $heldKey and preserves old verifier',
      () async {
        final pair = createService();
        await waitUntilResolved(pair.container);
        await pair.service.setPin('1234');
        await pair.service.setMode(AppLockMode.pin);
        var current = true;
        final proof = await pair.service.authorizePinChange(
          '1234',
          requestIsCurrent: () => current,
        );
        expect(proof, isNotNull);
        pausedWriteKey = heldKey;
        writeEntered = Completer<void>();
        releaseWrite = Completer<void>();
        var settled = false;
        final changing = pair.service
            .setPin('5678', changeProof: proof, requestIsCurrent: () => current)
            .then((result) {
              settled = true;
              return result;
            });
        await writeEntered!.future.timeout(const Duration(seconds: 2));
        current = false;
        await Future<void>.delayed(Duration.zero);
        expect(settled, isFalse);
        pausedWriteKey = null;
        releaseWrite!.complete();
        expect(await changing, isFalse);
        expect(await pair.service.verifyPin('1234'), isTrue);
        expect(
          secureStore.containsKey('app_lock_pin_verifier_transaction_v1'),
          isFalse,
        );
        expect(
          secureStore.containsKey('app_lock_pin_verifier_candidate_v1'),
          isFalse,
        );
        expect(await pair.service.setPin('9876', changeProof: proof), isFalse);
      },
    );
  }

  for (final scenario in lockStartupCases()) {
    test('startup after ${scenario.name}', () async {
      final storage = SecureStorageService(
        localDataIdentity: LocalDataIdentity.authenticated('first'),
        argon2idParameters: _testArgon2idParameters,
      );
      if (scenario.verifier) {
        await storage.saveAppLockPinVerifier('123456');
        await storage.writeAppLockPinThrottle(
          failedAttempts: 3,
          nextAllowedAt: now.add(const Duration(seconds: 4)),
        );
      }
      SharedPreferences.setMockInitialValues({...scenario.preferences});
      final pair = createService(identity: scenario.identity);
      await waitForStartupAppLock(
        pair.container,
      ).timeout(const Duration(seconds: 3));
      expect(pair.service.settings.mode, scenario.expected);
      final enabled = scenario.expected != AppLockMode.disabled;
      expect(pair.service.isLocked, enabled);
      expect(pair.container.read(isAppLockedProvider), enabled);
      final retained = enabled && scenario.verifier;
      expect(await storage.hasAppLockPinVerifier(), retained);
      expect(
        (await storage.readAppLockPinThrottle())?.failedAttempts,
        retained ? 3 : null,
      );
      if (scenario.expected == AppLockMode.pin) {
        expect(await pair.service.getPinLength(), 6);
        expect(
          await pair.service.unlock(biometricAuthenticated: true),
          isFalse,
        );
        expect(await pair.service.unlock(pin: '123456'), isFalse);
        expect(pair.service.blockedPinRetryDelay, const Duration(seconds: 4));
        now = now.add(const Duration(seconds: 4));
        expect(await pair.service.unlock(pin: '123456'), isTrue);
        expect(await storage.readAppLockPinThrottle(), isNull);
      }
    });
  }

  test('the stored PIN remains consistent across restarts', () async {
    final initial = createService();
    await waitForStartupAppLock(initial.container);
    await initial.service.setPin('123456', forSetup: true);
    await initial.service.setMode(AppLockMode.pin);
    await initial.service.setMode(AppLockMode.biometric);
    SharedPreferences.setMockInitialValues({});
    for (var start = 0; start < 2; start++) {
      final pair = createService();
      await waitForStartupAppLock(pair.container);
      expect(pair.service.settings.mode, AppLockMode.pin);
      expect(pair.service.isLocked, isTrue);
      expect(await pair.service.unlock(), isFalse);
      expect(await pair.service.unlock(pin: '123456'), isTrue);
    }
  });

  for (final withPin in [false, true]) {
    test('startup retries a protected read (PIN: $withPin)', () async {
      if (withPin) {
        await SecureStorageService(
          argon2idParameters: _testArgon2idParameters,
        ).saveAppLockPinVerifier('123456');
      }
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      failReadKey = 'app_lock_pin_verifier_v1';
      final pair = createService();
      await expectLater(
        waitForStartupAppLock(
          pair.container,
        ).timeout(const Duration(seconds: 3)),
        throwsA(isA<SecureStorageException>()),
      );
      expect(pair.container.read(isAppLockedProvider), isTrue);
      expect(pair.container.read(isAppLockResolvedProvider), isFalse);
      expect(await pair.service.unlock(), isFalse);
      expect(await pair.service.hasPin(), isFalse);
      expect(secureStore.containsKey('app_lock_pin_verifier_v1'), withPin);
      expect(
        logs,
        contains(contains('storage.secure_storage_key_check.degraded')),
      );
      failReadKey = null;
      await waitForStartupAppLock(
        pair.container,
      ).timeout(const Duration(seconds: 3));
      expect(pair.container.read(isAppLockedProvider), withPin);
    });
  }

  test(
    'first setup stopped before activation does not lock a new installation',
    () async {
      final initial = createService();
      await waitForStartupAppLock(initial.container);
      expect(await initial.service.setPin('123456', forSetup: true), isTrue);
      final pair = createService();
      await waitForStartupAppLock(pair.container);
      expect(pair.service.isLocked, isFalse);
      expect(await pair.service.verifyPin('123456'), isFalse);
    },
  );

  test('cancelling the first setup clears the staged PIN', () async {
    final pair = createService();
    await waitForStartupAppLock(pair.container);
    expect(await pair.service.setPin('123456', forSetup: true), isTrue);
    expect(secureStore.containsKey('app_lock_pin_verifier_v1'), isTrue);
    await pair.service.discardUnconfirmedPinSetup();
    expect(secureStore, isEmpty);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('app_lock_pin_requires_fresh_setup'), isFalse);

    SharedPreferences.setMockInitialValues({});
    final next = createService();
    await waitForStartupAppLock(next.container);
    expect(next.service.isLocked, isFalse);
    expect(await next.service.hasPin(), isFalse);
  });

  test('checking PIN availability preserves an active device PIN', () async {
    final storage = SecureStorageService(
      argon2idParameters: _testArgon2idParameters,
    );
    await storage.saveAppLockPinVerifier('123456');
    await storage.writeAppLockPinThrottle(
      failedAttempts: 2,
      nextAllowedAt: now.add(const Duration(seconds: 2)),
    );
    final records = Map.of(secureStore);
    final pair = createService();
    await waitForStartupAppLock(pair.container);
    await pair.service.discardUnconfirmedPinSetup();
    expect(await pair.service.hasPin(), isTrue);
    expect(secureStore, records);
    expect(pair.service.isLocked, isTrue);
    now = now.add(const Duration(seconds: 2));
    expect(await pair.service.unlock(pin: '123456'), isTrue);
  });

  test('checking PIN availability preserves the wait time', () async {
    final storage = SecureStorageService(
      argon2idParameters: _testArgon2idParameters,
    );
    await storage.writeAppLockPinThrottle(
      failedAttempts: 2,
      nextAllowedAt: now.add(const Duration(seconds: 2)),
    );
    final pair = createService();
    await waitForStartupAppLock(pair.container);
    expect(await pair.service.hasPin(), isFalse);
    expect((await storage.readAppLockPinThrottle())?.failedAttempts, 2);
    expect(pair.service.isLocked, isFalse);
  });

  test('existing PIN uses the change flow', () async {
    final storage = SecureStorageService(
      argon2idParameters: _testArgon2idParameters,
    );
    await storage.saveAppLockPinVerifier('123456');
    final pair = createService();
    await waitForStartupAppLock(pair.container);
    await expectLater(
      pair.service.setMode(AppLockMode.disabled),
      throwsStateError,
    );
    expect(await pair.service.setPin('654321', forSetup: true), isFalse);
    expect(await pair.service.unlock(pin: '123456'), isTrue);
  });

  for (final mode in [null, -1]) {
    test('legacy PIN migrates on first unlock (mode $mode)', () async {
      final hash = sha256.convert(utf8.encode('2468')).toString();
      SharedPreferences.setMockInitialValues({
        'app_lock_mode': ?mode,
        'app_lock_pin_hash': hash,
        'app_lock_pin_length': 4,
      });
      final pair = createService();
      await waitForStartupAppLock(pair.container);
      expect(pair.service.settings.mode, AppLockMode.pin);
      expect(pair.service.isLocked, isTrue);
      expect(await pair.service.unlock(pin: '0000'), isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.get('app_lock_pin_hash'), hash);
      expect(secureStore.containsKey('app_lock_pin_verifier_v1'), isFalse);
      now = now.add(const Duration(seconds: 1));
      expect(await pair.service.unlock(pin: '2468'), isTrue);
      expect(prefs.get('app_lock_pin_hash'), isNull);
      expect(secureStore.containsKey('app_lock_pin_verifier_v1'), isTrue);
    });
  }

  for (final length in <Object?>[null, 3, 7, '6', 6.0]) {
    test('legacy PIN requires a valid length ($length)', () async {
      final hash = sha256.convert(utf8.encode('123456')).toString();
      SharedPreferences.setMockInitialValues({
        'app_lock_pin_hash': hash,
        'app_lock_pin_length': ?length,
      });
      final pair = createService();
      await waitForStartupAppLock(pair.container);
      expect(await pair.service.getPinLength(), 4);
      expect(pair.service.isLocked, isFalse);
      expect(pair.service.settings.mode, AppLockMode.disabled);
      expect(await pair.service.hasPin(), isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.get('app_lock_pin_hash'), hash);
    });
  }

  test('PIN reads agree on a non-boolean setup flag', () async {
    SharedPreferences.setMockInitialValues({
      'app_lock_pin_requires_fresh_setup': 'false',
    });
    await SecureStorageService(
      argon2idParameters: _testArgon2idParameters,
    ).saveAppLockPinVerifier('123456');
    final pair = createService();
    await waitForStartupAppLock(pair.container);
    expect(pair.service.isLocked, isTrue);
    expect(await pair.service.hasPin(), isTrue);
    expect(await pair.service.getPinLength(), 6);
    expect(await pair.service.unlock(pin: '123456'), isTrue);
  });

  test('PIN setup accepts an unspecified mode stored as a double', () async {
    SharedPreferences.setMockInitialValues({'app_lock_mode': 1.0});
    final pair = createService();
    await waitForStartupAppLock(pair.container);
    expect(await pair.service.setPin('123456', forSetup: true), isTrue);
    await pair.service.setMode(AppLockMode.pin);
    expect(await pair.service.verifyPin('123456'), isTrue);
  });

  for (final record in [
    0.0,
    2.0,
    '0',
    -1,
    AppLockMode.pin.index,
    AppLockMode.values.length + AppLockMode.pin.index,
    AppLockMode.values.length * 2,
  ]) {
    test('PIN startup ignores invalid activation record $record', () async {
      SharedPreferences.setMockInitialValues({
        'app_lock_pin_setup_activation_previous_mode': record,
      });
      await SecureStorageService(
        argon2idParameters: _testArgon2idParameters,
      ).saveAppLockPinVerifier('123456');
      final pair = createService();
      await waitForStartupAppLock(pair.container);
      expect(pair.service.isLocked, isTrue);
      expect(await pair.service.unlock(pin: '123456'), isTrue);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('app_lock_mode', AppLockMode.pin.index);
      final next = createService();
      await waitForStartupAppLock(next.container);
      expect(
        next.container.read(appLockServiceProvider).appPinAvailable,
        isTrue,
      );
    });
  }

  for (final rollback in [false, true]) {
    test(
      'startup clears staged setup before reuse (rollback $rollback)',
      () async {
        SharedPreferences.setMockInitialValues({
          if (rollback)
            'app_lock_pin_setup_activation_previous_mode':
                AppLockMode.values.length + AppLockMode.disabled.index
          else
            'app_lock_pin_requires_fresh_setup': true,
        });
        secureStore['app_lock_pin_verifier_v1'] = '{';
        await SecureStorageService().writeAppLockPinThrottle(
          failedAttempts: 2,
          nextAllowedAt: now.add(const Duration(seconds: 2)),
        );
        final pair = createService();
        await waitForStartupAppLock(
          pair.container,
        ).timeout(const Duration(seconds: 3));
        expect(pair.service.isLocked, isFalse);
        expect(secureStore, isEmpty);
        final prefs = await SharedPreferences.getInstance();
        expect(
          prefs.containsKey('app_lock_pin_setup_activation_previous_mode'),
          isFalse,
        );
        expect(prefs.containsKey('app_lock_pin_requires_fresh_setup'), isFalse);
        expect(await pair.service.hasPin(), isFalse);
        expect(await pair.service.setPin('654321', forSetup: true), isTrue);
        await pair.service.setMode(AppLockMode.pin);
        final next = createService();
        await waitForStartupAppLock(next.container);
        expect(next.service.isLocked, isTrue);
        expect(await next.service.unlock(pin: '654321'), isTrue);
      },
    );
  }

  test('checking PIN availability retries staged cleanup', () async {
    SharedPreferences.setMockInitialValues({
      'app_lock_pin_requires_fresh_setup': true,
    });
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    failDeleteKey = 'app_lock_pin_verifier_v1';
    secureStore[failDeleteKey!] = '{';
    final pair = createService();
    await waitForStartupAppLock(pair.container);
    expect(pair.service.isLocked, isFalse);
    expect(secureStore.containsKey(failDeleteKey), isTrue);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.get('app_lock_pin_requires_fresh_setup'), isTrue);
    expect(
      logs,
      contains(contains('storage.secure_storage_key_check.degraded')),
    );
    failDeleteKey = null;
    expect(await pair.service.hasPin(), isFalse);
    expect(secureStore, isEmpty);
    expect(prefs.containsKey('app_lock_pin_requires_fresh_setup'), isFalse);
  });

  test('rollback alone retains staged status', () async {
    SharedPreferences.setMockInitialValues({
      'app_lock_pin_setup_activation_previous_mode':
          AppLockMode.values.length + AppLockMode.disabled.index,
    });
    await SecureStorageService(
      argon2idParameters: _testArgon2idParameters,
    ).saveAppLockPinVerifier('123456');
    final pair = createService();
    await waitForStartupAppLock(pair.container);
    expect(pair.service.isLocked, isFalse);
    expect(await pair.service.verifyPin('123456'), isFalse);
    await pair.service.setMode(AppLockMode.biometric);
    final next = createService();
    await waitForStartupAppLock(next.container);
    expect(next.service.settings.mode, AppLockMode.biometric);
    expect(next.service.isLocked, isTrue);
  });

  test(
    'first activation with the setup flag removed uses the confirmed PIN',
    () async {
      final initial = createService();
      await waitForStartupAppLock(initial.container);
      expect(await initial.service.setPin('123456', forSetup: true), isTrue);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(
        'app_lock_pin_setup_activation_previous_mode',
        AppLockMode.disabled.index,
      );
      await prefs.remove('app_lock_pin_requires_fresh_setup');
      final pair = createService();
      await waitForStartupAppLock(pair.container);
      expect(pair.service.isLocked, isTrue);
      expect(await pair.service.unlock(pin: '123456'), isTrue);
    },
  );

  for (final previous in [AppLockMode.disabled, AppLockMode.biometric]) {
    test('biometric choice keeps the confirmed PIN after $previous', () async {
      SharedPreferences.setMockInitialValues({_activationKey: previous.index});
      await SecureStorageService(
        argon2idParameters: _testArgon2idParameters,
      ).saveAppLockPinVerifier('123456');
      final pair = createService();
      await waitForStartupAppLock(pair.container);
      expect(pair.service.settings.mode, AppLockMode.pin);
      expect(await pair.service.unlock(pin: '123456'), isTrue);
      await pair.service.setMode(AppLockMode.biometric);
      final next = createService();
      await waitForStartupAppLock(next.container);
      expect(next.service.isLocked, isTrue);
      expect(next.service.settings.mode, AppLockMode.biometric);
      expect(
        next.container.read(appLockServiceProvider).appPinAvailable,
        isTrue,
      );
      expect(await next.service.verifyPin('123456'), isTrue);
    });
  }

  for (final refuseRemoval in [true, false]) {
    test(
      'interrupted biometric choice retains PIN mode (removal refused $refuseRemoval)',
      () async {
        final original = SharedPreferencesStorePlatform.instance;
        final store = _InterruptedModeStore(refuseRemoval: refuseRemoval);
        SharedPreferencesStorePlatform.instance = store;
        SharedPreferences.resetStatic();
        addTearDown(() {
          SharedPreferencesStorePlatform.instance = original;
          SharedPreferences.resetStatic();
        });
        await SecureStorageService(
          argon2idParameters: _testArgon2idParameters,
        ).saveAppLockPinVerifier('123456');
        final pair = createService();
        await waitForStartupAppLock(pair.container);
        expect(await pair.service.unlock(pin: '123456'), isTrue);
        await expectLater(
          pair.service.setMode(AppLockMode.biometric),
          throwsStateError,
        );
        expect(pair.service.settings.mode, AppLockMode.pin);
        final persisted = await store.getAll();
        expect(persisted.containsKey('flutter.app_lock_mode'), isFalse);
        expect(persisted.containsKey('flutter.$_activationKey'), refuseRemoval);
        SharedPreferences.resetStatic();
        final next = createService();
        await waitForStartupAppLock(next.container);
        expect(next.service.settings.mode, AppLockMode.pin);
        expect(next.service.isLocked, isTrue);
        expect(await next.service.unlock(pin: '123456'), isTrue);
      },
    );
  }

  test('two starts retain the same attempt count and deadline', () async {
    final storage = SecureStorageService(
      argon2idParameters: _testArgon2idParameters,
    );
    await storage.saveAppLockPinVerifier('123456');
    final deadline = now.add(const Duration(seconds: 4));
    await storage.writeAppLockPinThrottle(
      failedAttempts: 3,
      nextAllowedAt: deadline,
    );
    SharedPreferences.setMockInitialValues({
      'app_lock_pin_setup_activation_previous_mode':
          AppLockMode.biometric.index,
    });
    for (var start = 0; start < 2; start++) {
      final pair = createService();
      await waitForStartupAppLock(pair.container);
      expect(pair.service.isLocked, isTrue);
      expect(await pair.service.unlock(pin: '123456'), isFalse);
      expect(pair.service.blockedPinRetryDelay, deadline.difference(now));
      final throttle = await storage.readAppLockPinThrottle();
      expect(throttle?.failedAttempts, 3);
      expect(throttle?.nextAllowedAt, deadline);
      now = now.add(const Duration(seconds: 1));
      if (start == 1) {
        now = deadline;
        expect(await pair.service.unlock(pin: '123456'), isTrue);
        expect(await storage.readAppLockPinThrottle(), isNull);
      }
    }
  });

  test('wrong PIN delay survives service restart', () async {
    var pair = createService();
    await waitUntilResolved(pair.container);
    await pair.service.setPin('1234');
    await pair.service.setMode(AppLockMode.pin);
    pair.service.lock();

    expect(await pair.service.unlock(pin: '0000'), isFalse);
    expect(pair.service.isLocked, isTrue);
    final throttle =
        jsonDecode(secureStore['app_lock_pin_throttle_v1']!)
            as Map<String, dynamic>;
    expect(throttle['failed_attempts'], 1);

    pair.container.dispose();
    containers.remove(pair.container);
    pair = createService();
    await waitUntilResolved(pair.container);
    expect(await pair.service.unlock(pin: '1234'), isFalse);
    expect(pair.service.isLocked, isTrue);

    now = now.add(const Duration(seconds: 1));
    expect(await pair.service.unlock(pin: '1234'), isTrue);
    expect(secureStore.containsKey('app_lock_pin_throttle_v1'), isFalse);
  });

  test('PIN refused inside the delay reports the time left', () async {
    final pair = createService();
    await waitUntilResolved(pair.container);
    await pair.service.setPin('1234');
    await pair.service.setMode(AppLockMode.pin);
    pair.service.lock();

    expect(await pair.service.unlock(pin: '0000'), isFalse);
    expect(pair.service.blockedPinRetryDelay, isNull);
    now = now.add(const Duration(seconds: 1));
    expect(await pair.service.unlock(pin: '0000'), isFalse);
    expect(pair.service.blockedPinRetryDelay, isNull);

    now = now.add(const Duration(milliseconds: 500, microseconds: 1));
    expect(await pair.service.unlock(pin: '1234'), isFalse);
    expect(
      pair.service.blockedPinRetryDelay,
      const Duration(milliseconds: 1500),
    );
    expect(pair.service.isLocked, isTrue);
    final throttle =
        jsonDecode(secureStore['app_lock_pin_throttle_v1']!)
            as Map<String, dynamic>;
    expect(throttle['failed_attempts'], 2);

    now = now.add(pair.service.blockedPinRetryDelay!);
    expect(await pair.service.unlock(pin: '1234'), isTrue);
    expect(pair.service.blockedPinRetryDelay, isNull);
  });

  test('storage failure in the PIN check reports no delay', () async {
    final pair = createService();
    await waitUntilResolved(pair.container);
    await pair.service.setPin('1234');
    await pair.service.setMode(AppLockMode.pin);
    pair.service.lock();

    expect(await pair.service.unlock(pin: '0000'), isFalse);
    expect(await pair.service.verifyPin('1234'), isFalse);
    expect(pair.service.blockedPinRetryDelay, isNotNull);

    failReadKey = 'app_lock_pin_throttle_v1';
    expect(await pair.service.verifyPin('1234'), isFalse);
    expect(pair.service.blockedPinRetryDelay, isNull);
    expect(pair.service.isLocked, isTrue);
  });

  test('delay beyond the longest back-off is not reported', () async {
    final pair = createService();
    await waitUntilResolved(pair.container);
    await pair.service.setPin('1234');
    await pair.service.setMode(AppLockMode.pin);
    pair.service.lock();

    expect(await pair.service.unlock(pin: '0000'), isFalse);
    // The wall clock moved back after the miss: the stored delay now ends
    // more than 30 s away. The service still refuses until it ends.
    now = now.subtract(const Duration(minutes: 1));
    expect(await pair.service.unlock(pin: '1234'), isFalse);
    expect(pair.service.blockedPinRetryDelay, isNull);
    expect(pair.service.isLocked, isTrue);
  });

  test('concurrent PIN attempts are checked one at a time', () async {
    final pair = createService();
    await waitUntilResolved(pair.container);
    await pair.service.setPin('1234');

    final results = await Future.wait([
      pair.service.verifyPin('0000'),
      pair.service.verifyPin('1234'),
    ]);

    expect(results, [isFalse, isFalse]);
    final throttle =
        jsonDecode(secureStore['app_lock_pin_throttle_v1']!)
            as Map<String, dynamic>;
    expect(throttle['failed_attempts'], 1);
    now = now.add(const Duration(seconds: 1));
    expect(await pair.service.verifyPin('1234'), isTrue);
  });

  test('disabled mode removes an abandoned legacy verifier', () async {
    SharedPreferences.setMockInitialValues({
      'app_lock_mode': AppLockMode.disabled.index,
      'app_lock_pin_hash': sha256.convert(utf8.encode('2468')).toString(),
      'app_lock_pin_length': 4,
    });
    final pair = createService();
    await waitUntilResolved(pair.container);
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getString('app_lock_pin_hash'), isNull);
    expect(await pair.service.hasPin(), isFalse);
  });

  test('legacy hash migrates only after the right PIN', () async {
    const pin = '2468';
    SharedPreferences.setMockInitialValues({
      'app_lock_mode': AppLockMode.pin.index,
      'app_lock_pin_hash': sha256.convert(utf8.encode(pin)).toString(),
      'app_lock_pin_length': pin.length,
    });
    final pair = createService();
    await waitUntilResolved(pair.container);

    expect(await pair.service.verifyPin('0000'), isFalse);
    expect(secureStore.containsKey('app_lock_pin_verifier_v1'), isFalse);
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getString('app_lock_pin_hash'), isNotNull);

    now = now.add(const Duration(seconds: 1));
    expect(await pair.service.verifyPin(pin), isTrue);
    expect(secureStore.containsKey('app_lock_pin_verifier_v1'), isTrue);
    expect(preferences.getString('app_lock_pin_hash'), isNull);
    expect(preferences.getInt('app_lock_pin_length'), pin.length);
  });

  test('restart finishes cleanup after interrupted legacy migration', () async {
    const pin = '1357';
    SharedPreferences.setMockInitialValues({
      'app_lock_mode': AppLockMode.pin.index,
      'app_lock_pin_hash': sha256.convert(utf8.encode(pin)).toString(),
      'app_lock_pin_length': pin.length,
    });
    final storage = SecureStorageService(
      argon2idParameters: _testArgon2idParameters,
    );
    await storage.saveAppLockPinVerifier(pin);
    await storage.writeAppLockPinThrottle(
      failedAttempts: 1,
      nextAllowedAt: now.add(const Duration(seconds: 1)),
    );

    final pair = createService();
    await waitUntilResolved(pair.container);
    expect(await pair.service.verifyPin(pin), isFalse);
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getString('app_lock_pin_hash'), isNotNull);

    now = now.add(const Duration(seconds: 1));
    expect(await pair.service.verifyPin(pin), isTrue);
    expect(preferences.getString('app_lock_pin_hash'), isNull);
    expect(secureStore.containsKey('app_lock_pin_throttle_v1'), isFalse);
  });

  test('failed migration write keeps the legacy hash and lock', () async {
    const pin = '9753';
    SharedPreferences.setMockInitialValues({
      'app_lock_mode': AppLockMode.pin.index,
      'app_lock_pin_hash': sha256.convert(utf8.encode(pin)).toString(),
      'app_lock_pin_length': pin.length,
    });
    final pair = createService();
    await waitUntilResolved(pair.container);
    failWriteKey = 'app_lock_pin_verifier_v1';

    expect(await pair.service.unlock(pin: pin), isFalse);
    expect(pair.service.isLocked, isTrue);
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getString('app_lock_pin_hash'), isNotNull);

    failWriteKey = null;
    now = now.add(const Duration(seconds: 1));
    expect(await pair.service.unlock(pin: pin), isTrue);
    expect(preferences.getString('app_lock_pin_hash'), isNull);
  });

  test('bad secure record never falls back to the legacy hash', () async {
    const pin = '8642';
    SharedPreferences.setMockInitialValues({
      'app_lock_mode': AppLockMode.pin.index,
      'app_lock_pin_hash': sha256.convert(utf8.encode(pin)).toString(),
    });
    secureStore['app_lock_pin_verifier_v1'] = '{broken';
    final pair = createService();
    await waitUntilResolved(pair.container);

    expect(await pair.service.verifyPin(pin), isFalse);
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getString('app_lock_pin_hash'), isNotNull);
    expect(secureStore['app_lock_pin_verifier_v1'], '{broken');
  });

  test('secure storage failure blocks PIN but not biometric unlock', () async {
    final pair = createService();
    await waitUntilResolved(pair.container);
    await pair.service.setPin('1234');
    await pair.service.setMode(AppLockMode.pin);
    pair.service.lock();
    failReadKey = 'app_lock_pin_verifier_v1';

    expect(await pair.service.unlock(pin: '1234'), isFalse);
    expect(pair.service.isLocked, isTrue);
    expect(await pair.service.getPinLength(), 4);
    expect(await pair.service.hasPin(), isFalse);

    await pair.service.setMode(AppLockMode.biometric);
    pair.service.lock();
    expect(await pair.service.unlock(biometricAuthenticated: true), isTrue);
  });

  test('interrupted replacement restores the old PIN after restart', () async {
    final pair = createService();
    await waitUntilResolved(pair.container);
    await pair.service.setPin('1234');
    await pair.service.setMode(AppLockMode.pin);

    final proof = await pair.service.authorizePinChange('1234');
    expect(proof, isNotNull);
    writeCounts.clear();
    failWriteOnCall['app_lock_pin_verifier_commit_v1'] = 1;
    await expectLater(
      pair.service.setPin('567890', changeProof: proof),
      throwsA(isA<AppLockPinUpdateOutcomeUnknownException>()),
    );
    failWriteOnCall.clear();
    final preparedJournal = _expectPinFreeRecord(
      secureStore['app_lock_pin_verifier_transaction_v1']!,
      keys: ['version', 'phase', 'candidate_digest', 'rollback_digest'],
      pins: ['1234', '567890'],
    );
    expect(preparedJournal['version'], 1);
    expect(preparedJournal['phase'], 'prepared');
    secureStore['app_lock_pin_verifier_transaction_v1'] = '{partial';

    final restarted = createService();
    await waitUntilResolved(restarted.container);
    expect(
      secureStore.containsKey('app_lock_pin_verifier_transaction_v1'),
      isFalse,
    );
    expect(
      (jsonDecode(secureStore['app_lock_pin_verifier_v1']!)
          as Map<String, dynamic>)['pin_length'],
      4,
    );
    expect(await restarted.service.getPinLength(), 4);
    expect(await restarted.service.verifyPin('1234'), isTrue);
    expect(await restarted.service.verifyPin('567890'), isFalse);
  });

  test('active verifier readback error rolls back after restart', () async {
    final pair = createService();
    await waitUntilResolved(pair.container);
    await pair.service.setPin('1234');
    await pair.service.setMode(AppLockMode.pin);

    final proof = await pair.service.authorizePinChange('1234');
    expect(proof, isNotNull);
    readCounts.clear();
    // Current-verifier proof validation adds a read before installation.
    failReadOnCall['app_lock_pin_verifier_v1'] = 3;
    await expectLater(
      pair.service.setPin('567890', changeProof: proof),
      throwsA(isA<AppLockPinUpdateOutcomeUnknownException>()),
    );
    failReadOnCall.clear();

    final restarted = createService();
    await waitUntilResolved(restarted.container);
    expect(
      secureStore.containsKey('app_lock_pin_verifier_transaction_v1'),
      isFalse,
    );
    expect(
      (jsonDecode(secureStore['app_lock_pin_verifier_v1']!)
          as Map<String, dynamic>)['pin_length'],
      4,
    );
    expect(await restarted.service.getPinLength(), 4);
    expect(await restarted.service.verifyPin('1234'), isTrue);
    expect(await restarted.service.verifyPin('567890'), isFalse);
  });

  test(
    'committed replacement finishes after an uncertain read and restart',
    () async {
      final pair = createService(
        identity: LocalDataIdentity.authenticated('account-one'),
      );
      await waitUntilResolved(pair.container);
      await pair.service.setPin('1234');
      await pair.service.setMode(AppLockMode.pin);

      final proof = await pair.service.authorizePinChange('1234');
      expect(proof, isNotNull);
      readCounts.clear();
      // The guarded save still faults at the committed marker readback.
      failReadOnCall['app_lock_pin_verifier_commit_v1'] = 2;
      await expectLater(
        pair.service.setPin('567890', changeProof: proof),
        throwsA(isA<AppLockPinUpdateOutcomeUnknownException>()),
      );
      failReadOnCall.clear();
      final committedJournal = _expectPinFreeRecord(
        secureStore['app_lock_pin_verifier_commit_v1']!,
        keys: ['version', 'phase', 'candidate_digest'],
        pins: ['1234', '567890'],
      );
      expect(committedJournal['version'], 1);
      expect(committedJournal['phase'], 'committed');
      secureStore['app_lock_pin_verifier_transaction_v1'] = '{partial';

      final restarted = createService(
        identity: LocalDataIdentity.authenticated('account-two'),
      );
      await waitUntilResolved(restarted.container);
      expect(
        secureStore.containsKey('app_lock_pin_verifier_transaction_v1'),
        isFalse,
      );
      expect(
        (jsonDecode(secureStore['app_lock_pin_verifier_v1']!)
            as Map<String, dynamic>)['pin_length'],
        6,
      );
      expect(await restarted.service.getPinLength(), 6);
      expect(await restarted.service.verifyPin('1234'), isFalse);
      now = now.add(const Duration(seconds: 1));
      expect(await restarted.service.verifyPin('567890'), isTrue);
    },
  );

  test(
    'cancelled slow setup cannot be reused through biometric mode',
    () async {
      final pair = createService();
      await waitUntilResolved(pair.container);
      pausedWriteKey = 'app_lock_pin_verifier_v1';
      writeEntered = Completer<void>();
      releaseWrite = Completer<void>();
      final save = pair.service.setPin('1234', forSetup: true);
      await writeEntered!.future;

      final discarded = pair.service.discardUnconfirmedPinSetup();
      pausedWriteKey = null;
      releaseWrite!.complete();
      expect(await save, isTrue);
      await discarded;
      await pair.service.setMode(AppLockMode.biometric);

      expect(await pair.service.hasPin(), isFalse);
      expect(await pair.service.verifyPin('1234'), isFalse);
      final restarted = createService();
      await waitUntilResolved(restarted.container);
      expect(await restarted.service.hasPin(), isFalse);
      expect(await restarted.service.setPin('567890', forSetup: true), isTrue);
      await restarted.service.setMode(AppLockMode.pin);
      expect(await restarted.service.verifyPin('567890'), isTrue);
      await restarted.service.discardUnconfirmedPinSetup();
      expect(await restarted.service.verifyPin('567890'), isTrue);
    },
  );

  test('disable fences and removes a late staged setup', () async {
    final pair = createService();
    await waitUntilResolved(pair.container);
    await pair.service.setMode(AppLockMode.biometric);
    pausedWriteKey = 'app_lock_pin_verifier_v1';
    writeEntered = Completer<void>();
    releaseWrite = Completer<void>();
    final save = pair.service.setPin('1234', forSetup: true);
    await writeEntered!.future;

    final disabled = pair.service.setMode(AppLockMode.disabled);
    pausedWriteKey = null;
    releaseWrite!.complete();
    expect(await save, isTrue);
    await disabled;

    expect(pair.service.settings.mode, AppLockMode.disabled);
    expect(await pair.service.hasPin(), isFalse);
    expect(await pair.service.verifyPin('1234'), isFalse);
    expect(secureStore.containsKey('app_lock_pin_verifier_v1'), isFalse);
  });

  test('dismissing PIN replacement preserves the committed verifier', () async {
    final pair = createService();
    await waitUntilResolved(pair.container);
    expect(await pair.service.setPin('1234', forSetup: true), isTrue);
    await pair.service.setMode(AppLockMode.pin);
    final proof = await pair.service.authorizePinChange('1234');
    expect(proof, isNotNull);
    pausedWriteKey = 'app_lock_pin_verifier_v1';
    writeEntered = Completer<void>();
    releaseWrite = Completer<void>();
    final replacement = pair.service.setPin('567890', changeProof: proof);
    await writeEntered!.future;

    await pair.service.discardUnconfirmedPinSetup();
    expect(secureStore.containsKey('app_lock_pin_verifier_v1'), isTrue);
    pausedWriteKey = null;
    releaseWrite!.complete();
    expect(await replacement, isTrue);

    expect(await pair.service.getPinLength(), 6);
    expect(await pair.service.verifyPin('567890'), isTrue);
    expect(secureStore.containsKey('app_lock_pin_verifier_v1'), isTrue);
  });

  test('disabled cleanup failure never revives the abandoned PIN', () async {
    final pair = createService();
    await waitUntilResolved(pair.container);
    await pair.service.setPin('1234');
    await pair.service.setMode(AppLockMode.pin);

    failDeleteKey = 'app_lock_pin_verifier_v1';
    await pair.service.setMode(AppLockMode.disabled);
    expect(pair.service.settings.mode, AppLockMode.disabled);
    expect(secureStore.containsKey('app_lock_pin_verifier_v1'), isTrue);

    final restarted = createService();
    await waitUntilResolved(restarted.container);
    expect(restarted.service.settings.mode, AppLockMode.disabled);
    expect(restarted.service.isLocked, isFalse);
    expect(await restarted.service.hasPin(), isFalse);

    await restarted.service.setMode(AppLockMode.biometric);
    expect(await restarted.service.hasPin(), isFalse);
    expect(await restarted.service.verifyPin('1234'), isFalse);

    failDeleteKey = null;
    expect(await restarted.service.setPin('567890', forSetup: true), isTrue);
    await restarted.service.setMode(AppLockMode.pin);
    expect(await restarted.service.verifyPin('1234'), isFalse);
    now = now.add(const Duration(seconds: 1));
    expect(await restarted.service.verifyPin('567890'), isTrue);
    expect(secureStore.containsKey('app_lock_pin_verifier_v1'), isTrue);
    expect(secureStore.containsKey('app_lock_pin_throttle_v1'), isFalse);
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getString('app_lock_pin_hash'), isNull);
    expect(preferences.getInt('app_lock_pin_length'), 6);
  });

  test('app lock modes are mutually exclusive', () {
    for (final mode in AppLockMode.values) {
      final settings = AppLockSettings(mode: mode);
      expect(settings.requiresPin, mode == AppLockMode.pin);
      expect(settings.requiresBiometric, mode == AppLockMode.biometric);
      expect(settings.requiresPin && settings.requiresBiometric, isFalse);
    }
  });

  test('biometric success cannot bypass PIN mode', () async {
    var biometricCalls = 0;
    final storage = SecureStorageService(
      argon2idParameters: _testArgon2idParameters,
    );
    final container = ProviderContainer(
      overrides: [
        appLockServiceProvider.overrideWith(
          () => _PinModeAppLockService(
            secureStorage: storage,
            biometricAuthenticator: () async {
              biometricCalls++;
              return true;
            },
          ),
        ),
      ],
    );
    containers.add(container);
    final service = container.read(appLockServiceProvider.notifier);
    await service.setPin('1234');

    expect(await service.unlock(biometricAuthenticated: true), isFalse);
    expect(service.isLocked, isTrue);
    expect(await service.unlock(pin: '1234'), isTrue);
    expect(biometricCalls, 0);
  });
}

final class _PinModeAppLockService extends AppLockService {
  _PinModeAppLockService({
    required super.secureStorage,
    required super.biometricAuthenticator,
  });

  @override
  AppLockState build() {
    return const AppLockState(
      settings: AppLockSettings(mode: AppLockMode.pin),
      isLocked: true,
      biometricsAvailable: true,
      isResolved: true,
    );
  }
}
