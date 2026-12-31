// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/engagement_analytics_service.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_secret_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';

const _testArgon2idParameters = crypto_isolate.Argon2idParameters(
  memoryKiB: 64,
  iterations: 1,
  parallelism: 1,
);
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Map<String, String> secureStore;
  late SecureStorageService service;
  late String? failReadKey;
  late String? failWriteKey;
  late String? failWriteAttemptsKey;
  late int failWriteAttemptsRemaining;
  late String? failDeleteAttemptsKey;
  late int failDeleteAttemptsRemaining;
  void Function()? afterMutation;

  test(
    'Windows comparisons leave current and legacy storage untouched',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final storage = SecureStorageService(
        localDataIdentity: LocalDataIdentity.authenticated('synthetic-owner'),
        syncIdentityComparisonReadsForTesting: false,
      );
      const slot = 'sync_pending_encryption_identity';
      final physical = storage.physicalKeyForTesting(slot);
      final current = <String, String>{};
      final legacy = {physical: 'legacy-value'};
      final requests = <(String, bool)>[];
      const channel = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            final args = call.arguments as Map;
            expect(args['key'], physical);
            final compatible =
                args['options']['useBackwardCompatibility'] != 'false';
            requests.add((call.method, compatible));
            if (call.method == 'containsKey') {
              return current.containsKey(physical) ||
                  compatible && legacy.containsKey(physical);
            }
            expect(call.method, 'read');
            if (compatible) {
              final old = legacy.remove(physical);
              if (old != null) current.putIfAbsent(physical, () => old);
            }
            return current[physical];
          });
      Future<String?> compare() =>
          readSyncIdentityComparison(storage, slot, requireCurrent: () {});

      await expectLater(compare(), throwsA(isA<SecureStorageException>()));
      expect(requests, [('read', false), ('containsKey', true)]);
      expect(legacy, {physical: 'legacy-value'});
      expect(current, isEmpty);

      requests.clear();
      expect(await storage.read(slot), 'legacy-value');
      expect(requests, [('read', true)]);
      expect(legacy, isEmpty);
      expect(current, {physical: 'legacy-value'});

      requests.clear();
      legacy[physical] = 'obsolete-copy';
      expect(await compare(), 'legacy-value');
      expect(requests, [('read', false)]);
      expect(legacy, {physical: 'obsolete-copy'});
      expect(current, {physical: 'legacy-value'});

      requests.clear();
      current.clear();
      legacy.clear();
      expect(await compare(), isNull);
      expect(requests, [('read', false), ('containsKey', true)]);
    },
  );

  test(
    'backup import refuses whitespace-only credentials before changing storage',
    () async {
      await service.saveApiKey(ApiProvider.openRouter, 'existing-key');
      await expectLater(
        service.importAllApiKeys({'api_key_openrouter': ' \t\r\n'}),
        throwsA(isA<SecureStorageException>()),
      );
      expect(await service.exportAllApiKeys(), {
        'api_key_openrouter': 'existing-key',
      });
    },
  );

  // Separate widget-test zones must not inherit an idle lock's old Future.
  for (var run = 0; run < 2; run++) {
    testWidgets('an idle key boundary releases its async zone ($run)', (
      tester,
    ) async {
      await service.saveApiKey(ApiProvider.openRouter, 'zone-key');
      expect(await service.exportAllApiKeys(), {
        'api_key_openrouter': 'zone-key',
      });
      await service.deleteAllApiKeys();
      expect(await service.exportAllApiKeys(), isEmpty);
    });
  }

  test(
    'saving a key completes while engagement telemetry is pending',
    () async {
      final telemetry = _HeldEngagement();
      final storage = SecureStorageService(engagement: telemetry);
      var saved = false;
      final saving = storage
          .saveApiKey(ApiProvider.openRouter, 'test-key')
          .then((_) => saved = true);
      await telemetry.entered.future;
      await Future<void>.delayed(Duration.zero);
      final completedBeforeTelemetry = saved;
      telemetry.release.complete();
      await saving;
      expect(completedBeforeTelemetry, isTrue);
      expect(await storage.getApiKey(ApiProvider.openRouter), 'test-key');
    },
  );

  test(
    'late telemetry failure cannot turn a saved key into a failure',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final telemetry = _HeldEngagement();
      final storage = SecureStorageService(engagement: telemetry);
      final saving = storage.saveApiKey(ApiProvider.openRouter, 'test-key');
      await telemetry.entered.future;
      telemetry.release.completeError(StateError('PRIVATE_TELEMETRY_CANARY'));
      await saving;
      await Future<void>.delayed(Duration.zero);
      expect(await storage.getApiKey(ApiProvider.openRouter), 'test-key');
      expect(logs.join(), contains('event=analytics.engagement_rpc.degraded'));
      expect(logs.join(), contains('errorCode=operation_invalid_state'));
      expect(logs.join(), contains('errorRuntimeType='));
      expect(logs.join(), isNot(contains('PRIVATE_TELEMETRY_CANARY')));
    },
  );

  test('compare and replace refuses a newer local edit', () async {
    await service.saveApiKey(ApiProvider.openRouter, 'old');
    final expected = await service.exportAllApiKeys();
    await service.saveApiKey(ApiProvider.openRouter, 'new');
    var agreed = false;
    expect(
      await service.compareAndReplaceApiKeys(
        expected,
        {},
        onAgreed: () async {
          agreed = true;
        },
      ),
      isFalse,
    );
    expect(await service.getApiKey(ApiProvider.openRouter), 'new');
    expect(agreed, isFalse);
  });

  test(
    'shared partition boundary orders imports before queued UI edits',
    () async {
      final other = SecureStorageService();
      await service.saveApiKey(ApiProvider.openRouter, 'old');
      final entered = Completer<void>();
      final release = Completer<void>();
      final replacing = service.compareAndReplaceApiKeys(
        {'api_key_openrouter': 'old'},
        {'api_key_openai': 'remote'},
        onAgreed: () async {
          entered.complete();
          await release.future;
        },
      );
      await entered.future;
      final saving = other.saveApiKey(ApiProvider.openRouter, 'new');
      final deleting = other.deleteApiKey(ApiProvider.openAi);
      release.complete();
      expect(await replacing, isTrue);
      await saving;
      await deleting;
      expect(await service.exportAllApiKeys(), {'api_key_openrouter': 'new'});
    },
  );

  test(
    'compare replacement rolls back storage failure before agreement',
    () async {
      await service.saveApiKey(ApiProvider.openRouter, 'old');
      failWriteAttemptsKey = service.physicalKeyForTesting('api_key_openai');
      failWriteAttemptsRemaining = 1;
      var agreed = false;
      await expectLater(
        service.compareAndReplaceApiKeys(
          {'api_key_openrouter': 'old'},
          {'api_key_openai': 'remote'},
          onAgreed: () async {
            agreed = true;
          },
        ),
        throwsA(isA<SecureStorageException>()),
      );
      expect(await service.exportAllApiKeys(), {'api_key_openrouter': 'old'});
      expect(agreed, isFalse);
    },
  );

  test(
    'every import kill point recovers a whole set before reads or edits',
    () async {
      const before = {'api_key_openrouter': 'old', 'api_key_openai': 'old-ai'};
      const after = {
        'api_key_openai': 'new-ai',
        'api_key_google': 'new-google',
      };
      await service.importAllApiKeys(before);
      final cuts = <Map<String, String>>[Map.of(secureStore)];
      afterMutation = () => cuts.add(Map.of(secureStore));
      await service.compareAndReplaceApiKeys(before, after);
      afterMutation = null;
      for (var cut = 0; cut < cuts.length; cut++) {
        for (final edit in [false, true]) {
          SecureStorageReadCache.clearAll();
          secureStore = Map.of(cuts[cut]);
          final restarted = SecureStorageService();
          if (edit) {
            await restarted.deleteApiKey(ApiProvider.openAi);
            final keys = await restarted.exportAllApiKeys();
            expect(
              keys.containsKey('api_key_openai'),
              isFalse,
              reason: 'cut $cut',
            );
            expect(
              keys,
              anyOf(
                equals({'api_key_openrouter': 'old'}),
                equals({'api_key_google': 'new-google'}),
              ),
              reason: 'cut $cut after edit',
            );
          } else {
            expect(
              await restarted.exportAllApiKeys(),
              anyOf(equals(before), equals(after)),
              reason: 'cut $cut',
            );
          }
        }
      }
    },
  );

  test('a locked account does not block another partition', () async {
    final other = SecureStorageService(
      localDataIdentity: LocalDataIdentity.authenticated('other-account'),
    );
    final entered = Completer<void>();
    final release = Completer<void>();
    final replacing = service.compareAndReplaceApiKeys(
      {},
      {},
      onAgreed: () async {
        entered.complete();
        await release.future;
      },
    );
    await entered.future;
    await other.saveApiKey(ApiProvider.google, 'other-key');
    expect(await other.exportAllApiKeys(), {'api_key_google': 'other-key'});
    release.complete();
    await replacing;
    expect(await service.exportAllApiKeys(), isEmpty);
  });

  setUp(() {
    SecureStorageReadCache.clearAll();
    secureStore = <String, String>{};
    service = SecureStorageService(argon2idParameters: _testArgon2idParameters);
    failReadKey = null;
    failWriteKey = null;
    failWriteAttemptsKey = null;
    failWriteAttemptsRemaining = 0;
    failDeleteAttemptsKey = null;
    failDeleteAttemptsRemaining = 0;

    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          final args =
              (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
          switch (call.method) {
            case 'read':
              if (args['key'] == failReadKey) {
                throw PlatformException(
                  code: 'read_failed',
                  message: 'forced secure-storage read failure',
                );
              }
              return secureStore[args['key'] as String?];
            case 'write':
              final key = args['key'] as String;
              final failingAttempt =
                  key == failWriteAttemptsKey && failWriteAttemptsRemaining > 0;
              if (failingAttempt) {
                failWriteAttemptsRemaining--;
              }
              if (key == failWriteKey || failingAttempt) {
                throw PlatformException(
                  code: 'write_failed',
                  message: 'forced secure-storage write failure',
                );
              }
              secureStore[key] = args['value'] as String;
              afterMutation?.call();
              return null;
            case 'delete':
              final key = args['key'] as String;
              if (key == failDeleteAttemptsKey &&
                  failDeleteAttemptsRemaining > 0) {
                failDeleteAttemptsRemaining--;
                throw PlatformException(
                  code: 'delete_failed',
                  message: 'forced secure-storage delete failure',
                );
              }
              secureStore.remove(key);
              afterMutation?.call();
              return null;
            case 'readAll':
              return Map<String, String>.from(secureStore);
            case 'deleteAll':
              secureStore.clear();
              return null;
            case 'containsKey':
              return secureStore.containsKey(args['key'] as String);
            default:
              return null;
          }
        });
  });

  tearDown(() {
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('backup encryption secret handling', () {
    test(
      'saveBackupEncryptionKey stores atomic Argon2id material only',
      () async {
        secureStore.addAll({
          'backup_encryption_key': 'obsolete raw password',
          'backup_v2_passphrase_kdf_salt': 'obsolete salt',
          'backup_v2_passphrase_wrapping_key': 'obsolete passphrase key',
          'backup_v2_device_wrapping_key': 'obsolete device key',
        });
        await service.saveBackupEncryptionKey('correct horse');

        expect(secureStore.containsKey('backup_encryption_key'), isFalse);
        expect(
          secureStore.containsKey('backup_v2_passphrase_kdf_salt'),
          isFalse,
        );
        expect(
          secureStore.containsKey('backup_v2_passphrase_wrapping_key'),
          isFalse,
        );
        expect(
          secureStore.containsKey('backup_v2_device_wrapping_key'),
          isFalse,
        );
        final material = secureStore['backup_v3_key_material'];
        expect(material, isNotNull);
        final materialMap = jsonDecode(material!) as Map<String, dynamic>;
        expect(materialMap['kdf'], 'argon2id');
        expect(materialMap['memory_kib'], _testArgon2idParameters.memoryKiB);
        expect(materialMap['iterations'], _testArgon2idParameters.iterations);

        expect(secureStore.containsKey('backup_encryption_verifier'), isFalse);
        expect(materialMap['kdf_version'], 1);
      },
    );

    test('verifyBackupEncryptionPassword uses v3 material', () async {
      await service.saveBackupEncryptionKey('correct horse');

      expect(
        await service.verifyBackupEncryptionPassword('correct horse'),
        isTrue,
      );
      expect(
        await service.verifyBackupEncryptionPassword('wrong horse'),
        isFalse,
      );
    });

    test('v3 material verifies without the separate verifier record', () async {
      await service.saveBackupEncryptionKey('correct horse');
      secureStore.remove('backup_encryption_verifier');

      expect(
        await service.verifyBackupEncryptionPassword('correct horse'),
        isTrue,
      );
      expect(
        await service.verifyBackupEncryptionPassword('wrong horse'),
        isFalse,
      );
    });

    test(
      'legacy raw key is migrated to verifier on first verification',
      () async {
        secureStore['backup_encryption_key'] = 'legacy secret';
        expect(secureStore.containsKey('backup_encryption_verifier'), isFalse);

        expect(
          await service.verifyBackupEncryptionPassword('legacy secret'),
          isTrue,
        );

        expect(secureStore['backup_encryption_key'], 'legacy secret');
        expect(secureStore['backup_encryption_verifier'], isNotNull);
        expect(
          await service.verifyBackupEncryptionPassword('not legacy secret'),
          isFalse,
        );
      },
    );

    test(
      'ensureBackupV2KeyMaterial migrates raw password to Argon2id',
      () async {
        secureStore['backup_encryption_key'] = 'legacy secret';

        await service.ensureBackupV2KeyMaterial();

        expect(secureStore.containsKey('backup_encryption_key'), isFalse);
        expect(secureStore.containsKey('backup_encryption_verifier'), isFalse);
        final material =
            jsonDecode(secureStore['backup_v3_key_material']!)
                as Map<String, dynamic>;
        expect(material['kdf'], 'argon2id');
        expect(
          await service.verifyBackupEncryptionPassword('legacy secret'),
          isTrue,
        );
      },
    );

    test('legacy PBKDF2 wrapping material is hardened in place', () async {
      secureStore.addAll({
        'backup_v2_passphrase_kdf_salt': base64Encode(List<int>.filled(32, 1)),
        'backup_v2_passphrase_wrapping_key': base64Encode(
          List<int>.filled(32, 2),
        ),
        'backup_v2_device_wrapping_key': base64Encode(List<int>.filled(32, 3)),
      });

      await service.ensureBackupV2KeyMaterial();

      final material =
          jsonDecode(secureStore['backup_v3_key_material']!)
              as Map<String, dynamic>;
      expect(material['kdf'], 'argon2idAfterPbkdf2Sha256');
      expect(material['prehash'], 'PBKDF2-SHA256');
      expect(material['prehash_iterations'], 100000);
      expect(
        secureStore.containsKey('backup_v2_passphrase_wrapping_key'),
        isFalse,
      );
      expect(secureStore.containsKey('backup_v2_passphrase_kdf_salt'), isFalse);
      expect(secureStore.containsKey('backup_v2_device_wrapping_key'), isFalse);

      final restored = await service.getBackupEncryptionKeyMaterial();
      expect(
        restored!.passphraseKdf,
        BackupPassphraseKdf.argon2idAfterPbkdf2Sha256,
      );
    });

    test('failed Argon2id migration leaves legacy raw key for retry', () async {
      secureStore['backup_encryption_key'] = 'legacy secret';
      failWriteKey = 'backup_v3_key_material';

      await expectLater(
        service.ensureBackupV2KeyMaterial(),
        throwsA(isA<SecureStorageException>()),
      );

      expect(secureStore['backup_encryption_key'], 'legacy secret');
      expect(secureStore.containsKey('backup_v2_keywrap_migrated_at'), isFalse);
      expect(await service.hasBackupEncryptionKey(), isTrue);
    });

    test('saving a new backup key preserves same-device recovery', () async {
      await service.saveBackupEncryptionKey('old secret');
      final oldMaterial =
          jsonDecode(secureStore['backup_v3_key_material']!)
              as Map<String, dynamic>;

      await service.saveBackupEncryptionKey('new secret');

      final newMaterial =
          jsonDecode(secureStore['backup_v3_key_material']!)
              as Map<String, dynamic>;
      expect(secureStore.containsKey('backup_encryption_key'), isFalse);
      expect(secureStore.containsKey('backup_encryption_verifier'), isFalse);
      expect(
        newMaterial['device_wrapping_key'],
        oldMaterial['device_wrapping_key'],
      );
      expect(
        newMaterial['passphrase_wrapping_key'],
        isNot(oldMaterial['passphrase_wrapping_key']),
      );
      expect(
        await service.verifyBackupEncryptionPassword('old secret'),
        isFalse,
      );
      expect(
        await service.verifyBackupEncryptionPassword('new secret'),
        isTrue,
      );
    });

    test('failed authoritative key write leaves the old key active', () async {
      await service.saveBackupEncryptionKey('old secret');
      failWriteKey = 'backup_v3_key_material';

      await expectLater(
        service.saveBackupEncryptionKey('new secret'),
        throwsA(isA<SecureStorageException>()),
      );

      expect(
        await service.verifyBackupEncryptionPassword('old secret'),
        isTrue,
      );
      expect(
        await service.verifyBackupEncryptionPassword('new secret'),
        isFalse,
      );
    });

    test(
      'cleanup failure does not misreport an active key as failed',
      () async {
        secureStore['backup_encryption_key'] = 'obsolete raw password';
        failDeleteAttemptsKey = 'backup_encryption_key';
        failDeleteAttemptsRemaining = 3;

        await service.saveBackupEncryptionKey('new secret');

        expect(
          await service.verifyBackupEncryptionPassword('new secret'),
          isTrue,
        );
        expect(secureStore['backup_encryption_key'], 'obsolete raw password');
      },
    );

    test('deleteBackupEncryptionKey deletes verifier too', () async {
      await service.saveBackupEncryptionKey('secret');

      await service.deleteBackupEncryptionKey();

      expect(secureStore.containsKey('backup_encryption_key'), isFalse);
      expect(secureStore.containsKey('backup_encryption_verifier'), isFalse);
      expect(secureStore.containsKey('backup_v2_passphrase_kdf_salt'), isFalse);
      expect(
        secureStore.containsKey('backup_v2_passphrase_wrapping_key'),
        isFalse,
      );
      expect(secureStore.containsKey('backup_v2_device_wrapping_key'), isFalse);
      expect(secureStore.containsKey('backup_v3_key_material'), isFalse);
      expect(await service.verifyBackupEncryptionPassword('secret'), isFalse);
    });

    test(
      'getBackupEncryptionKeyMaterial returns complete Argon2id material',
      () async {
        await service.saveBackupEncryptionKey('correct horse');

        final material = await service.getBackupEncryptionKeyMaterial();

        expect(material, isNotNull);
        expect(material!.passphraseKdfSalt, isNotEmpty);
        expect(material.passphraseWrappingKey, isNotEmpty);
        expect(material.deviceWrappingKey, isNotEmpty);
        expect(material.passphraseKdf, BackupPassphraseKdf.argon2id);
        expect(material.argon2idParameters, _testArgon2idParameters);
        expect(material.argon2idProfileVersion, 1);
        expect(secureStore.containsKey('backup_encryption_key'), isFalse);
      },
    );

    test(
      'malformed V3 material logs decode degradation and blocks configuration',
      () async {
        final logLines = <String>[];
        AppLogger.instance.installSessionSink(logLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        secureStore['backup_v3_key_material'] = '{malformed';

        await expectLater(
          service.hasBackupEncryptionKey(),
          throwsA(isA<BackupEncryptionConfigurationReadException>()),
        );

        final events = logLines
            .where(
              (line) => line.contains(
                LogEvents.storageBackupKeyMaterialDecodeDegraded.id,
              ),
            )
            .toList();
        expect(events, hasLength(1));
        expect(events.single, contains('version=v3'));
        expect(events.single, contains('errorType=FormatException'));
        expect(events.single, isNot(contains('{malformed')));
      },
    );

    test(
      'malformed V2 material logs decode degradation and blocks configuration',
      () async {
        final logLines = <String>[];
        AppLogger.instance.installSessionSink(logLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        secureStore.addAll({
          'backup_v2_passphrase_kdf_salt': 'not-base64',
          'backup_v2_passphrase_wrapping_key': 'not-base64',
          'backup_v2_device_wrapping_key': 'not-base64',
        });

        await expectLater(
          service.hasBackupEncryptionKey(),
          throwsA(isA<BackupEncryptionConfigurationReadException>()),
        );

        final events = logLines
            .where(
              (line) => line.contains(
                LogEvents.storageBackupKeyMaterialDecodeDegraded.id,
              ),
            )
            .toList();
        expect(events, hasLength(1));
        expect(events.single, contains('version=v2'));
        expect(events.single, contains('errorType=FormatException'));
        expect(events.single, isNot(contains('not-base64')));
      },
    );

    for (final corruption in ['empty', 'version', 'profile', 'key']) {
      test('V3 $corruption cannot fall back to legacy material', () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await service.saveBackupEncryptionKey('synthetic passphrase');
        final material =
            jsonDecode(secureStore['backup_v3_key_material']!)
                as Map<String, dynamic>;
        switch (corruption) {
          case 'version':
            material['version'] = 99;
          case 'profile':
            material['kdf_version'] = 99;
          case 'key':
            material['device_wrapping_key'] = base64Encode([1]);
        }
        secureStore['backup_v3_key_material'] = corruption == 'empty'
            ? ''
            : jsonEncode(material);
        secureStore['backup_encryption_key'] = 'synthetic legacy passphrase';
        await expectLater(
          service.hasBackupEncryptionKey(),
          throwsA(isA<BackupEncryptionConfigurationReadException>()),
        );
        await expectLater(
          service.getBackupEncryptionKeyMaterial(),
          throwsA(isA<SecureStorageException>()),
        );
        expect(
          secureStore['backup_encryption_key'],
          'synthetic legacy passphrase',
        );
        expect(
          lines.where(
            (line) =>
                line.contains(
                  LogEvents.storageBackupKeyMaterialDecodeDegraded.id,
                ) &&
                line.contains(
                  'errorCode=backup_encryption_configuration_read_failed',
                ),
          ),
          hasLength(2),
        );
      });
    }

    test('partial V2 material is a configuration failure', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      secureStore['backup_v2_device_wrapping_key'] = base64Encode(
        List<int>.filled(32, 3),
      );
      await expectLater(
        service.hasBackupEncryptionKey(),
        throwsA(isA<BackupEncryptionConfigurationReadException>()),
      );
      expect(
        lines.where(
          (line) =>
              line.contains(
                LogEvents.storageBackupKeyMaterialDecodeDegraded.id,
              ) &&
              line.contains('version=v2') &&
              line.contains(
                'errorCode=backup_encryption_configuration_read_failed',
              ),
        ),
        hasLength(1),
      );
    });

    test(
      'malformed verifier logs decode degradation and rejects password',
      () async {
        final logLines = <String>[];
        AppLogger.instance.installSessionSink(logLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        secureStore['backup_encryption_verifier'] = '{malformed';

        expect(
          await service.verifyBackupEncryptionPassword('candidate'),
          isFalse,
        );

        final events = logLines
            .where(
              (line) => line.contains(
                LogEvents.storageBackupVerifierDecodeDegraded.id,
              ),
            )
            .toList();
        expect(events, hasLength(1));
        expect(events.single, contains('errorType=FormatException'));
        expect(events.single, isNot(contains('{malformed')));
        expect(events.single, isNot(contains('candidate')));
      },
    );

    test('stored KDF profile remains readable after writer upgrade', () async {
      await service.saveBackupEncryptionKey('correct horse');
      const futureProfile = crypto_isolate.Argon2idParameters(
        memoryKiB: 128,
        iterations: 1,
        parallelism: 1,
      );
      final upgraded = SecureStorageService(
        argon2idParameters: futureProfile,
        currentArgon2idProfileVersion: 2,
        supportedArgon2idProfiles: const {
          1: _testArgon2idParameters,
          2: futureProfile,
        },
      );

      final material = await upgraded.getBackupEncryptionKeyMaterial();

      expect(material, isNotNull);
      expect(material!.argon2idParameters, _testArgon2idParameters);
      expect(material.argon2idProfileVersion, 1);
      expect(
        await upgraded.verifyBackupEncryptionPassword('correct horse'),
        isTrue,
      );

      await upgraded.saveBackupEncryptionKey('upgraded secret');
      final updated = await upgraded.getBackupEncryptionKeyMaterial();
      final storedMaterial =
          jsonDecode(secureStore['backup_v3_key_material']!)
              as Map<String, dynamic>;

      expect(updated, isNotNull);
      expect(updated!.argon2idProfileVersion, 2);
      expect(updated.argon2idParameters, futureProfile);
      expect(storedMaterial['kdf_version'], 2);
      expect(
        await upgraded.verifyBackupEncryptionPassword('upgraded secret'),
        isTrue,
      );
      expect(
        await upgraded.verifyBackupEncryptionPassword('correct horse'),
        isFalse,
      );
    });

    test('legacy verifier migration labels the current KDF profile', () async {
      secureStore['backup_encryption_key'] = 'correct horse';
      const futureProfile = crypto_isolate.Argon2idParameters(
        memoryKiB: 128,
        iterations: 1,
        parallelism: 1,
      );
      final upgraded = SecureStorageService(
        argon2idParameters: futureProfile,
        currentArgon2idProfileVersion: 2,
        supportedArgon2idProfiles: const {
          1: _testArgon2idParameters,
          2: futureProfile,
        },
      );

      expect(
        await upgraded.verifyBackupEncryptionPassword('correct horse'),
        isTrue,
      );
      final verifier =
          jsonDecode(secureStore['backup_encryption_verifier']!)
              as Map<String, dynamic>;
      expect(verifier['kdf_version'], 2);
    });
  });

  group('API key export', () {
    test('exportAllApiKeys ignores connector secret keys', () async {
      final connectorSecret = ConnectorSecretRef.forScopes(
        provider: ConnectorProviderType.gmail,
        accountUuid: 'account-local-1',
        kind: ConnectorSecretKind.oauthAccessToken,
        scopeNames: const ['https://www.googleapis.com/auth/gmail.readonly'],
      );

      await service.saveApiKey(ApiProvider.openRouter, 'openrouter-key');
      await service.write(connectorSecret.storageKey, 'connector-secret');

      final exported = await service.exportAllApiKeys();

      expect(exported, {'api_key_openrouter': 'openrouter-key'});
      expect(exported.containsKey(connectorSecret.storageKey), isFalse);
      expect(exported.values, isNot(contains('connector-secret')));
    });

    test(
      'importAllApiKeys rejects unknown secure-storage keys before clearing',
      () async {
        await service.saveApiKey(ApiProvider.openRouter, 'existing-key');

        await expectLater(
          service.importAllApiKeys({
            'api_key_openai': 'replacement-key',
            'sync_encryption_salt_v2': 'archive-controlled-value',
          }),
          throwsA(
            isA<SecureStorageException>().having(
              (error) => error.message,
              'message',
              contains('unsupported API key entry'),
            ),
          ),
        );

        expect(secureStore['api_key_openrouter'], 'existing-key');
        expect(secureStore.containsKey('api_key_openai'), isFalse);
        expect(secureStore.containsKey('sync_encryption_salt_v2'), isFalse);
      },
    );

    test('importAllApiKeys rolls back an interrupted clear exactly', () async {
      secureStore.addAll({
        'api_key_openrouter': 'old-openrouter',
        'api_key_openai': 'old-openai',
        'api_key_google': 'old-google',
        'unrelated_secret': 'must-remain',
      });
      final initialStore = Map<String, String>.from(secureStore);
      failDeleteAttemptsKey = 'api_key_openai';
      failDeleteAttemptsRemaining = Platform.isWindows ? 3 : 1;

      await expectLater(
        service.importAllApiKeys({
          'api_key_openrouter': 'new-openrouter',
          'api_key_openai': 'new-openai',
        }),
        throwsA(isA<SecureStorageException>()),
      );

      expect(secureStore, initialStore);
    });

    test('importAllApiKeys rolls back interrupted writes exactly', () async {
      secureStore.addAll({
        'api_key_openrouter': 'old-openrouter',
        'api_key_google': 'old-google',
        'unrelated_secret': 'must-remain',
      });
      final initialStore = Map<String, String>.from(secureStore);
      failWriteAttemptsKey = 'api_key_google';
      failWriteAttemptsRemaining = Platform.isWindows ? 3 : 1;

      await expectLater(
        service.importAllApiKeys({
          'api_key_openrouter': 'new-openrouter',
          'api_key_openai': 'new-openai',
          'api_key_google': 'new-google',
        }, clearExisting: false),
        throwsA(isA<SecureStorageException>()),
      );

      expect(secureStore, initialStore);
    });
  });

  group('local data identity namespace', () {
    test('Guest keeps every physical key unprefixed', () async {
      const guest = LocalDataIdentity.guest();
      final guestStorage = SecureStorageService(localDataIdentity: guest);

      await guestStorage.write('generic_key', 'generic-value');
      await guestStorage.saveApiKey(ApiProvider.openRouter, 'guest-api-key');

      expect(secureStore['generic_key'], 'generic-value');
      expect(secureStore['api_key_openrouter'], 'guest-api-key');
      expect(
        guestStorage.physicalKeyForTesting('backup_encryption_key'),
        'backup_encryption_key',
      );
    });

    test(
      'authenticated accounts isolate physical keys without raw ids',
      () async {
        const firstRawId = 'raw-user-one@example.test';
        const secondRawId = 'raw-user-two@example.test';
        final firstIdentity = LocalDataIdentity.authenticated(firstRawId);
        final secondIdentity = LocalDataIdentity.authenticated(secondRawId);
        final firstStorage = SecureStorageService(
          localDataIdentity: firstIdentity,
        );
        final secondStorage = SecureStorageService(
          localDataIdentity: secondIdentity,
        );

        await firstStorage.saveApiKey(ApiProvider.openRouter, 'first-key');
        await secondStorage.saveApiKey(ApiProvider.openRouter, 'second-key');
        await firstStorage.write('generic_key', 'first-generic');
        await secondStorage.write('generic_key', 'second-generic');

        final firstPhysical = firstStorage.physicalKeyForTesting(
          'api_key_openrouter',
        );
        final secondPhysical = secondStorage.physicalKeyForTesting(
          'api_key_openrouter',
        );
        expect(firstPhysical, isNot(secondPhysical));
        expect(firstPhysical, isNot(contains(firstRawId)));
        expect(secondPhysical, isNot(contains(secondRawId)));
        expect(secureStore[firstPhysical], 'first-key');
        expect(secureStore[secondPhysical], 'second-key');
        expect(await firstStorage.read('generic_key'), 'first-generic');
        expect(await secondStorage.read('generic_key'), 'second-generic');
        expect(await firstStorage.exportAllApiKeys(), {
          'api_key_openrouter': 'first-key',
        });
        expect(
          (await firstStorage.exportAllApiKeys()).keys,
          isNot(contains(firstPhysical)),
        );
      },
    );
    test(
      'account namespace deletion removes orphans and preserves other scopes',
      () async {
        final deletedIdentity = LocalDataIdentity.authenticated(
          'deleted-account',
        );
        final otherIdentity = LocalDataIdentity.authenticated('other-account');
        final deletedStorage = SecureStorageService(
          localDataIdentity: deletedIdentity,
        );
        final deletedPrefix = 'unboundchat.${deletedIdentity.namespace}.';
        final otherPrefix = 'unboundchat.${otherIdentity.namespace}.';
        secureStore.addAll({
          '${deletedPrefix}api_key_openrouter': 'secret',
          '${deletedPrefix}connector_orphan_v0': 'orphan',
          '${deletedPrefix}sync_unknown_future_key': 'future',
          '${deletedPrefix}backup_provider_token': 'backup',
          '${deletedPrefix}pending_backup_restore_transaction_v1': 'journal',
          '${otherPrefix}api_key_openrouter': 'other',
          'api_key_openrouter': 'guest',
          'unboundchat.pending_local_account_erasure_user_id_v1': 'intent',
        });

        const witness = 'synced_keys_witness_v1';
        await deletedStorage.write(witness, 'scope');
        expect(secureStore['$deletedPrefix$witness'], 'scope');
        expect(await deletedStorage.exportAllApiKeys(), {
          'api_key_openrouter': 'secret',
        });
        await deletedStorage.deleteAccountNamespace();
        expect(await deletedStorage.read(witness), isNull);

        expect(
          secureStore.keys.where((key) => key.startsWith(deletedPrefix)),
          isEmpty,
        );
        expect(secureStore['${otherPrefix}api_key_openrouter'], 'other');
        expect(secureStore['api_key_openrouter'], 'guest');
        expect(
          secureStore['unboundchat.pending_local_account_erasure_user_id_v1'],
          'intent',
        );
      },
    );

    test('Guest cannot invoke namespace-wide deletion', () async {
      await expectLater(
        service.deleteAccountNamespace(),
        throwsA(isA<SecureStorageException>()),
      );
    });
  });

  group('storage read failure fallbacks', () {
    test(
      'hasApiKey reports a read failure and recovers without data loss',
      () async {
        secureStore['api_key_openrouter'] = 'still-present';
        expect(await service.hasApiKey(ApiProvider.openRouter), isTrue);
        failReadKey = 'api_key_openrouter';

        await expectLater(
          service.hasApiKey(ApiProvider.openRouter),
          throwsA(isA<ApiKeyConfigurationReadException>()),
        );
        expect(secureStore['api_key_openrouter'], 'still-present');

        failReadKey = null;
        expect(await service.hasApiKey(ApiProvider.openRouter), isTrue);
        expect(secureStore['api_key_openrouter'], 'still-present');
      },
    );

    test(
      'backup encryption read failure is distinct from no configured key',
      () async {
        expect(await service.hasBackupEncryptionKey(), isFalse);

        // A remembered absence must not hide a later backend failure.
        failReadKey = 'backup_encryption_key';

        await expectLater(
          service.hasBackupEncryptionKey(),
          throwsA(isA<BackupEncryptionConfigurationReadException>()),
        );
      },
    );

    test('containsKey returns false when the storage backend throws', () async {
      failReadKey = 'generic_test_key';

      expect(await service.containsKey('generic_test_key'), isFalse);
    });
  });
}

class _HeldEngagement extends EngagementAnalyticsService {
  _HeldEngagement() : super(analytics: AnalyticsService());
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> recordApiKeyAdded(String provider) {
    entered.complete();
    return release.future;
  }
}
