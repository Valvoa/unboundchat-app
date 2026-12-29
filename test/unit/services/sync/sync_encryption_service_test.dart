// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;
import 'package:unboundchat/services/sync/sync_encryption_service.dart';

import '../../../helpers/test_data_builders.dart';
import '../../../helpers/service_failure_logs.dart';
import '../../../helpers/mock_secure_storage_service.dart';

const _testArgon2idParameters = crypto_isolate.Argon2idParameters(
  memoryKiB: 64,
  iterations: 1,
  parallelism: 1,
);

void main() {
  late SyncEncryptionService service;
  late MockSecureStorageService mockStorage;
  late ProviderContainer container;

  setUp(() {
    mockStorage = MockSecureStorageService();
    final provider =
        NotifierProvider<SyncEncryptionService, SyncEncryptionState>(
          () => SyncEncryptionService(
            secureStorage: mockStorage,
            argon2idParameters: _testArgon2idParameters,
          ),
        );
    container = ProviderContainer();
    service = container.read(provider.notifier);

    // Stub storage calls made by _persistKey and _clearPersistedKey
    when(() => mockStorage.write(any(), any())).thenAnswer((_) async {});
    when(() => mockStorage.delete(any())).thenAnswer((_) async {});
    when(() => mockStorage.read(any())).thenAnswer((_) async => null);
  });

  tearDown(() => container.dispose());

  /// Initialize with a test passphrase and return the salt
  Future<Uint8List> initService({
    String passphrase = 'test-passphrase-123',
    bool argon2idWritesEnabled = true,
  }) async {
    final salt = service.generateSalt();
    await service.initializeWithPassphrase(passphrase, salt);
    service.setArgon2idWritesEnabled(argon2idWritesEnabled);
    return salt;
  }

  Future<EncryptedSyncData> encryptLegacyJson(
    Map<String, dynamic> data,
    String passphrase,
    Uint8List salt,
  ) async {
    final keyBytes = await crypto_isolate.deriveKeyInBackground(
      passphrase: passphrase,
      salt: salt,
      iterations: 100000,
      keyLengthBytes: 32,
    );
    final nonce = Uint8List.fromList(List<int>.generate(12, (i) => i));
    final plaintext = service.padForTesting(
      Uint8List.fromList(utf8.encode(jsonEncode(data))),
    );
    final box = await AesGcm.with256bits().encrypt(
      plaintext,
      secretKey: SecretKey(keyBytes),
      nonce: nonce,
    );
    final combined = Uint8List(box.cipherText.length + box.mac.bytes.length)
      ..setRange(0, box.cipherText.length, box.cipherText)
      ..setRange(
        box.cipherText.length,
        box.cipherText.length + box.mac.bytes.length,
        box.mac.bytes,
      );
    return EncryptedSyncData(
      encryptedContent: base64Encode(combined),
      nonce: base64Encode(nonce),
    );
  }

  group('sweep key acquisition', () {
    for (final fresh in [false, true]) {
      test('clear cancels in-flight initialization fresh=$fresh', () async {
        final logs = captureServiceFailureLogs();
        final pending = fresh
            ? service.initializeNewPassphrase('test-passphrase')
            : service.initializeWithPassphrase(
                'test-passphrase',
                service.generateSalt(),
              );
        await service.clearKey();
        await pending;
        expect(service.isInitialized, isFalse);
        verifyNever(() => mockStorage.write(any(), any()));
        expect(logs, contains(contains('step=acquisition_superseded')));
      });
    }

    test('restore waits for a pending clear before reading storage', () async {
      final stored = <String, String>{};
      final deleteStarted = Completer<void>();
      final releaseDelete = Completer<void>();
      when(() => mockStorage.write(any(), any())).thenAnswer((call) async {
        stored[call.positionalArguments[0] as String] =
            call.positionalArguments[1] as String;
      });
      when(() => mockStorage.read(any())).thenAnswer(
        (call) async => stored[call.positionalArguments[0] as String],
      );
      when(() => mockStorage.delete(any())).thenAnswer((call) async {
        if (!deleteStarted.isCompleted) {
          deleteStarted.complete();
          await releaseDelete.future;
        }
        stored.remove(call.positionalArguments[0] as String);
      });
      await initService();
      final clear = service.clearKey();
      await deleteStarted.future;
      var completed = false;
      final restore = service.tryRestoreKey().then((outcome) {
        completed = true;
        return outcome;
      });
      await Future<void>.delayed(Duration.zero);
      final readBeforeClearCompleted = completed;
      releaseDelete.complete();
      await clear;
      final outcome = await restore;
      expect(readBeforeClearCompleted, isFalse);
      expect(outcome.hasUsableKey, isFalse);
      expect(service.isInitialized, isFalse);
      expect(stored, isEmpty);
    });

    test('clear during persistence prevents publication', () async {
      final logs = captureServiceFailureLogs();
      final writeStarted = Completer<void>();
      final releaseWrite = Completer<void>();
      final stored = <String, String>{};
      when(() => mockStorage.write(any(), any())).thenAnswer((call) async {
        final key = call.positionalArguments[0] as String;
        if (key == 'sync_key_material_v2') {
          writeStarted.complete();
          await releaseWrite.future;
        }
        stored[key] = call.positionalArguments[1] as String;
      });
      when(() => mockStorage.delete(any())).thenAnswer((call) async {
        stored.remove(call.positionalArguments[0] as String);
      });
      final initialize = service.initializeWithPassphrase(
        'test-passphrase',
        service.generateSalt(),
      );
      await writeStarted.future;
      final clear = service.clearKey();
      releaseWrite.complete();
      await initialize;
      await clear;
      expect(service.isInitialized, isFalse);
      expect(stored, isEmpty);
      expect(logs, contains(contains('step=acquisition_superseded')));
    });

    for (final legacy in [false, true]) {
      test('clear cancels in-flight restore legacy=$legacy', () async {
        final stored = <String, String>{};
        when(() => mockStorage.write(any(), any())).thenAnswer((call) async {
          stored[call.positionalArguments[0] as String] =
              call.positionalArguments[1] as String;
        });
        when(() => mockStorage.delete(any())).thenAnswer((call) async {
          stored.remove(call.positionalArguments[0] as String);
        });
        await initService();
        final snapshot = Map<String, String>.from(stored);
        await service.clearKey();
        stored.addAll(snapshot);
        if (legacy) stored.remove('sync_key_material_v2');
        final readStarted = Completer<void>();
        final releaseRead = Completer<void>();
        when(() => mockStorage.read(any())).thenAnswer((call) async {
          final key = call.positionalArguments[0] as String;
          final value = stored[key];
          if (key == (legacy ? 'sync_key_salt' : 'sync_key_material_v2')) {
            readStarted.complete();
            await releaseRead.future;
          }
          return value;
        });
        final logs = captureServiceFailureLogs();
        final restore = service.tryRestoreKey();
        await readStarted.future;
        await service.clearKey();
        releaseRead.complete();
        expect((await restore).hasUsableKey, isFalse);
        expect(service.isInitialized, isFalse);
        expect(stored, isEmpty);
        expect(logs, contains(contains('step=acquisition_superseded')));
      });
    }
  });

  group('SyncEncryptionService', () {
    group('initialization', () {
      test('isInitialized is false before setup', () {
        expect(service.isInitialized, isFalse);
      });

      test('isInitialized is true after initializeWithPassphrase', () async {
        await initService();
        expect(service.isInitialized, isTrue);
      });

      test('initializeNewPassphrase returns salt and initializes', () async {
        final salt = await service.initializeNewPassphrase('my-passphrase');
        expect(salt.length, 32);
        expect(service.isInitialized, isTrue);
      });

      test(
        'disposed passphrase initialization abandons its derived keys',
        () async {
          final staleProvider =
              NotifierProvider<SyncEncryptionService, SyncEncryptionState>(
                () => SyncEncryptionService(
                  secureStorage: mockStorage,
                  argon2idParameters: _testArgon2idParameters,
                ),
              );
          final staleContainer = ProviderContainer();
          final staleService = staleContainer.read(staleProvider.notifier);
          final initialization = staleService.initializeWithPassphrase(
            'stale-account-passphrase',
            staleService.generateSalt(),
          );

          staleContainer.dispose();

          await expectLater(initialization, completes);
          verifyNever(() => mockStorage.write(any(), any()));
        },
      );

      test('clearKey resets to uninitialized', () async {
        await initService();
        expect(service.isInitialized, isTrue);
        final persistedDeletion = service.clearKey();
        expect(service.isInitialized, isFalse);
        await persistedDeletion;
      });
    });

    group('encryptJson / decryptJson roundtrip', () {
      test('roundtrip produces identical data', () async {
        await initService();
        final original = {
          'title': 'Hello World',
          'count': 42,
          'nested': {
            'list': [1, 2, 3],
          },
        };

        final encrypted = await service.encryptJson(original);
        final decrypted = await service.decryptJson(encrypted);

        expect(decrypted, equals(original));
      });

      test(
        'new ciphertext is versioned and legacy ciphertext still decrypts',
        () async {
          const passphrase = 'migration-passphrase';
          final salt = service.generateSalt();
          await service.initializeWithPassphrase(passphrase, salt);
          service.setArgon2idWritesEnabled(true);
          final current = await service.encryptJson({'format': 'current'});
          final legacy = await encryptLegacyJson(
            {'format': 'legacy'},
            passphrase,
            salt,
          );

          expect(current.encryptedContent, startsWith('v2:'));
          expect(legacy.encryptedContent, isNot(startsWith('v2:')));
          expect(await service.decryptJson(current), {'format': 'current'});
          expect(await service.decryptJson(legacy), {'format': 'legacy'});
        },
      );

      test('empty map roundtrips correctly', () async {
        await initService();
        final original = <String, dynamic>{};

        final encrypted = await service.encryptJson(original);
        final decrypted = await service.decryptJson(encrypted);

        expect(decrypted, equals(original));
      });

      test('large payload roundtrips correctly', () async {
        await initService();
        // Create a payload larger than the 64KB block size
        final largeContent = 'x' * 100000; // 100KB of data
        final original = {'content': largeContent};

        final encrypted = await service.encryptJson(original);
        final decrypted = await service.decryptJson(encrypted);

        expect(decrypted['content'], equals(largeContent));
      });

      test('unicode content roundtrips correctly', () async {
        await initService();
        final original = {
          'emoji': '\u{1F600}\u{1F680}\u{1F30D}',
          'cjk': '\u4F60\u597D\u4E16\u754C',
          'arabic': '\u0645\u0631\u062D\u0628\u0627',
        };

        final encrypted = await service.encryptJson(original);
        final decrypted = await service.decryptJson(encrypted);

        expect(decrypted, equals(original));
      });
    });

    group('v3 authenticated row context', () {
      SyncCiphertextContext context({
        String owner = '00000000-0000-4000-8000-000000000001',
        String type = 'sync_messages',
        String id = 'message-1',
        int revision = 7,
      }) => SyncCiphertextContext(
        ownerUserId: owner,
        recordType: type,
        recordId: id,
        revision: revision,
      );

      test('round trips only with the exact canonical context', () async {
        await initService();
        service.setAadWritesEnabled(true);
        final expected = context();
        final encrypted = await service.encryptJson({
          'content': 'bound',
        }, context: expected);

        expect(encrypted.encryptedContent, startsWith('v3:'));
        expect(await service.decryptJson(encrypted, context: expected), {
          'content': 'bound',
        });

        for (final changed in [
          context(owner: '00000000-0000-4000-8000-000000000002'),
          context(type: 'sync_conversations'),
          context(id: 'message-2'),
          context(revision: 8),
        ]) {
          await expectLater(
            service.decryptJson(encrypted, context: changed),
            throwsA(isA<SyncEncryptionException>()),
          );
        }
      });

      test('v3 never retries without associated data', () async {
        await initService();
        service.setAadWritesEnabled(true);
        final encrypted = await service.encryptJson({
          'content': 'bound',
        }, context: context());

        await expectLater(
          service.decryptJson(encrypted),
          throwsA(
            isA<SyncEncryptionException>().having(
              (error) => error.message,
              'message',
              contains('context is required'),
            ),
          ),
        );
      });

      test('large isolate payload authenticates associated data', () async {
        await initService();
        service.setAadWritesEnabled(true);
        final expected = context(type: 'sync_attachments.blob');
        final payload = {'bytes': 'x' * (70 * 1024)};

        final encrypted = await service.encryptJson(payload, context: expected);
        expect(
          await service.decryptJson(encrypted, context: expected),
          payload,
        );
        await expectLater(
          service.decryptJson(encrypted, context: context(revision: 8)),
          throwsA(isA<SyncEncryptionException>()),
        );
      });

      test('rejects incomplete or negative contexts', () {
        expect(() => context(owner: ''), throwsArgumentError);
        expect(() => context(type: ''), throwsArgumentError);
        expect(() => context(id: ''), throwsArgumentError);
        expect(() => context(revision: -1), throwsArgumentError);
      });
    });

    group('encryption properties', () {
      test('different passphrases produce different ciphertext', () async {
        final data = {'msg': 'secret'};
        final salt = service.generateSalt();

        // Encrypt with passphrase A
        await service.initializeWithPassphrase('passA', salt);
        final encA = await service.encryptJson(data);

        // Encrypt with passphrase B (same salt)
        await service.clearKey();
        await service.initializeWithPassphrase('passB', salt);
        final encB = await service.encryptJson(data);

        // Ciphertext should differ
        expect(encA.encryptedContent, isNot(equals(encB.encryptedContent)));
      });

      test(
        'same plaintext produces different ciphertext (random nonce)',
        () async {
          await initService();
          final data = {'msg': 'same data'};

          final enc1 = await service.encryptJson(data);
          final enc2 = await service.encryptJson(data);

          // Each encryption uses a fresh random nonce
          expect(enc1.nonce, isNot(equals(enc2.nonce)));
          expect(enc1.encryptedContent, isNot(equals(enc2.encryptedContent)));
        },
      );

      test(
        'padding uses high-entropy bytes instead of a timestamp pattern',
        () {
          final padded = service.padForTesting(Uint8List.fromList([0x2A]));
          final padding = padded.sublist(9);
          final secondPadding = service
              .padForTesting(Uint8List.fromList([0x2A]))
              .sublist(9);

          expect(padding.toSet().length, greaterThan(100));
          expect(secondPadding, isNot(equals(padding)));
        },
      );

      test(
        'rollout kill switch keeps new ciphertext legacy-readable',
        () async {
          await initService(argon2idWritesEnabled: false);

          final encrypted = await service.encryptJson({'key': 'value'});

          expect(encrypted.encryptedContent, isNot(startsWith('v2:')));
          expect(await service.decryptJson(encrypted), {'key': 'value'});
        },
      );

      test('legacy 16-byte account salts remain derivable', () async {
        final salt = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));

        await service.initializeWithPassphrase('legacy-account', salt);
        service.setArgon2idWritesEnabled(true);
        final encrypted = await service.encryptJson({'key': 'value'});

        expect(encrypted.encryptedContent, startsWith('v2:'));
        expect(await service.decryptJson(encrypted), {'key': 'value'});
      });

      test('EncryptedSyncData JSON serialization roundtrips', () async {
        await initService();
        final encrypted = await service.encryptJson({'key': 'value'});

        final json = encrypted.toJson();
        final restored = EncryptedSyncData.fromJson(json);

        expect(restored.encryptedContent, encrypted.encryptedContent);
        expect(restored.nonce, encrypted.nonce);
      });
    });

    group('decryption failure', () {
      test('wrong passphrase fails decryption', () async {
        final salt = service.generateSalt();

        // Encrypt with correct passphrase
        await service.initializeWithPassphrase('correct-pass', salt);
        final encrypted = await service.encryptJson({'secret': 'data'});

        // Try to decrypt with wrong passphrase
        await service.clearKey();
        await service.initializeWithPassphrase('wrong-pass', salt);

        expect(
          () => service.decryptJson(encrypted),
          throwsA(isA<SyncEncryptionException>()),
        );
      });

      test('corrupted ciphertext fails decryption', () async {
        await initService();
        final encrypted = await service.encryptJson({'data': 'test'});

        // Corrupt the ciphertext by modifying base64
        final bytes = base64Decode(
          encrypted.encryptedContent.substring('v2:'.length),
        );
        bytes[0] ^= 0xFF; // Flip bits
        final corrupted = EncryptedSyncData(
          encryptedContent: 'v2:${base64Encode(bytes)}',
          nonce: encrypted.nonce,
        );

        expect(
          () => service.decryptJson(corrupted),
          throwsA(isA<SyncEncryptionException>()),
        );
      });

      test('encryption without initialization throws', () async {
        expect(
          () => service.encryptJson({'data': 'test'}),
          throwsA(isA<SyncEncryptionException>()),
        );
      });
    });

    group('verifyPassphrase', () {
      test('returns true for any well-formed passphrase', () async {
        // verifyPassphrase only checks that key derivation succeeds
        final salt = service.generateSalt();
        final result = await service.verifyPassphrase('any-passphrase', salt);
        expect(result, isTrue);
      });
    });

    group('key persistence', () {
      test('initializeWithPassphrase persists key to storage', () async {
        await initService();

        // Verify write was called for both derived key and salt
        verify(() => mockStorage.write(any(), any())).called(3);
      });

      group('candidate key before verification', () {
        late Map<String, String> stored;

        setUp(() {
          stored = <String, String>{};
          when(() => mockStorage.write(any(), any())).thenAnswer((
            invocation,
          ) async {
            stored[invocation.positionalArguments[0] as String] =
                invocation.positionalArguments[1] as String;
          });
          when(() => mockStorage.read(any())).thenAnswer(
            (invocation) async =>
                stored[invocation.positionalArguments[0] as String],
          );
        });

        // A second notifier on the same storage is the app after a kill.
        SyncEncryptionService restartedService() {
          final restarted = ProviderContainer();
          addTearDown(restarted.dispose);
          return restarted.read(
            NotifierProvider<SyncEncryptionService, SyncEncryptionState>(
              () => SyncEncryptionService(
                secureStorage: mockStorage,
                argon2idParameters: _testArgon2idParameters,
              ),
            ).notifier,
          );
        }

        test('a staged candidate is not restored after a kill', () async {
          final salt = service.generateSalt();

          await service.stageCandidateWithPassphrase('candidate', salt);

          expect(service.isInitialized, isTrue);
          expect(stored, isEmpty);
          final restarted = restartedService();
          expect(
            await restarted.tryRestoreKey(),
            SyncKeyRestoreOutcome.materialAbsent,
          );
          expect(restarted.isInitialized, isFalse);
        });

        test('a staged candidate leaves the stored key in place', () async {
          final salt = service.generateSalt();
          await service.initializeWithPassphrase('verified', salt);
          final verifier = await service.encryptVerifier();
          final persisted = Map<String, String>.of(stored);

          await service.stageCandidateWithPassphrase('candidate', salt);

          expect(stored, persisted);
          final restarted = restartedService();
          expect(
            await restarted.tryRestoreKey(),
            SyncKeyRestoreOutcome.restored,
          );
          expect(await restarted.tryDecryptVerifier(verifier), isTrue);
        });

        test('a verified candidate is restored after a restart', () async {
          final salt = service.generateSalt();
          await service.stageCandidateWithPassphrase('candidate', salt);
          final verifier = await service.encryptVerifier();

          await service.persistVerifiedKeys();

          final restarted = restartedService();
          expect(
            await restarted.tryRestoreKey(),
            SyncKeyRestoreOutcome.restored,
          );
          expect(await restarted.tryDecryptVerifier(verifier), isTrue);
        });

        test('a key cleared before persisting is not written', () async {
          final salt = service.generateSalt();
          await service.stageCandidateWithPassphrase('candidate', salt);
          await service.clearKey();

          await expectLater(
            service.persistVerifiedKeys(),
            throwsA(isA<SyncEncryptionException>()),
          );
          expect(stored, isEmpty);
        });

        test('persisting after legacy retirement keeps the legacy key '
            'retired', () async {
          final salt = service.generateSalt();
          await service.stageCandidateWithPassphrase('candidate', salt);
          await service.retireLegacyKey();
          final retired = Map<String, String>.of(stored);

          await service.persistVerifiedKeys();

          expect(stored, retired);
          expect(stored['sync_key_material_v2'], isNot(contains('legacy_key')));
        });
      });

      test(
        'a failed legacy key write keeps the previous compatibility pair',
        () async {
          final logs = captureServiceFailureLogs();
          final stored = {
            'sync_derived_key': base64Encode(List.filled(32, 1)),
            'sync_key_salt': base64Encode(List.filled(16, 2)),
          };
          final previous = Map.of(stored);
          when(() => mockStorage.write(any(), any())).thenAnswer((call) async {
            final key = call.positionalArguments[0] as String;
            if (key == 'sync_derived_key') {
              throw StateError('forced compatibility failure');
            }
            stored[key] = call.positionalArguments[1] as String;
          });

          final salt = await initService();

          expect(service.isInitialized, isTrue);
          expect(
            stored,
            containsPair('sync_derived_key', previous['sync_derived_key']),
          );
          expect(
            stored,
            containsPair('sync_key_salt', previous['sync_key_salt']),
          );
          final current = jsonDecode(stored['sync_key_material_v2']!);
          expect(current['salt'], base64Encode(salt));
          verifyNever(() => mockStorage.write('sync_key_salt', any()));
          expect(logs, contains(contains('step=compatibility_update')));
        },
      );

      test(
        'authoritative record failure does not touch legacy fields',
        () async {
          when(
            () => mockStorage.write('sync_key_material_v2', any()),
          ).thenThrow(StateError('forced authoritative failure'));

          await expectLater(
            initService(),
            throwsA(isA<SyncEncryptionException>()),
          );

          expect(service.isInitialized, isFalse);
          verifyNever(() => mockStorage.write('sync_derived_key', any()));
          verifyNever(() => mockStorage.write('sync_key_salt', any()));
        },
      );

      test('clearKey deletes persisted key', () async {
        await initService();
        await service.clearKey();

        verify(() => mockStorage.delete(any())).called(3);
      });

      test('clearKey propagates persisted deletion failures', () async {
        final failureLogs = captureServiceFailureLogs();

        await initService();
        when(
          () => mockStorage.delete('sync_key_material_v2'),
        ).thenThrow(StateError('forced persisted deletion failure'));

        final persistedDeletion = service.clearKey();

        expect(service.isInitialized, isFalse);
        await expectLater(persistedDeletion, throwsA(isA<StateError>()));

        await Future<void>.delayed(Duration.zero);
        expectServiceFailureLog(
          failureLogs,
          event: 'sync.key_mutation.degraded',
          source: 'sync_encryption_service',
        );
      });

      test(
        'a delayed clear cannot delete key material from a later persist',
        () async {
          final stored = <String, String>{};
          final deleteStarted = Completer<void>();
          final releaseDelete = Completer<void>();

          when(() => mockStorage.write(any(), any())).thenAnswer((
            invocation,
          ) async {
            stored[invocation.positionalArguments[0] as String] =
                invocation.positionalArguments[1] as String;
          });
          when(() => mockStorage.delete(any())).thenAnswer((invocation) async {
            final key = invocation.positionalArguments[0] as String;
            if (key == 'sync_key_material_v2' && !deleteStarted.isCompleted) {
              deleteStarted.complete();
              await releaseDelete.future;
            }
            stored.remove(key);
          });

          await initService(passphrase: 'old-passphrase');
          final clear = service.clearKey();
          await deleteStarted.future;

          final newSalt = service.generateSalt();
          final reinitialize = service.initializeWithPassphrase(
            'new-passphrase',
            newSalt,
          );

          // Give the later initialization time to reach persistence while the
          // earlier clear remains blocked.
          await Future<void>.delayed(const Duration(milliseconds: 200));
          releaseDelete.complete();
          await clear;
          await reinitialize;

          final material =
              jsonDecode(stored['sync_key_material_v2']!)
                  as Map<String, dynamic>;
          expect(material['salt'], base64Encode(newSalt));
          expect(stored['sync_key_salt'], base64Encode(newSalt));
          expect(stored['sync_derived_key'], isNotNull);
        },
      );

      test(
        'tryRestoreKey reports absent when no key material exists',
        () async {
          final result = await service.tryRestoreKey();
          expect(result, SyncKeyRestoreOutcome.materialAbsent);
        },
      );

      test('tryRestoreKey restores key from storage', () async {
        // Set up mock to return valid key and salt
        final keyBytes = Uint8List(32);
        final saltBytes = Uint8List(32);
        for (var i = 0; i < 32; i++) {
          keyBytes[i] = i;
          saltBytes[i] = i + 100;
        }

        when(
          () => mockStorage.read('sync_derived_key'),
        ).thenAnswer((_) async => base64Encode(keyBytes));
        when(
          () => mockStorage.read('sync_key_salt'),
        ).thenAnswer((_) async => base64Encode(saltBytes));

        final result = await service.tryRestoreKey();
        expect(result, SyncKeyRestoreOutcome.restored);
        expect(service.isInitialized, isTrue);
      });
      test('tryRestoreKey accepts a persisted 16-byte account salt', () async {
        final keyBytes = Uint8List.fromList(List<int>.generate(32, (i) => i));
        final saltBytes = Uint8List.fromList(
          List<int>.generate(16, (i) => i + 1),
        );
        when(
          () => mockStorage.read('sync_derived_key'),
        ).thenAnswer((_) async => base64Encode(keyBytes));
        when(
          () => mockStorage.read('sync_key_salt'),
        ).thenAnswer((_) async => base64Encode(saltBytes));

        expect(await service.tryRestoreKey(), SyncKeyRestoreOutcome.restored);
        expect(service.isInitialized, isTrue);
      });

      test('legacy persisted key is migrated to a versioned record', () async {
        final keyBytes = Uint8List.fromList(List<int>.generate(32, (i) => i));
        final saltBytes = Uint8List.fromList(
          List<int>.generate(32, (i) => i + 100),
        );
        String? migrated;
        when(
          () => mockStorage.read('sync_derived_key'),
        ).thenAnswer((_) async => base64Encode(keyBytes));
        when(
          () => mockStorage.read('sync_key_salt'),
        ).thenAnswer((_) async => base64Encode(saltBytes));
        when(() => mockStorage.write('sync_key_material_v2', any())).thenAnswer(
          (invocation) async {
            migrated = invocation.positionalArguments[1] as String;
          },
        );

        expect(await service.tryRestoreKey(), SyncKeyRestoreOutcome.restored);
        final record = jsonDecode(migrated!) as Map<String, dynamic>;
        expect(record['version'], 2);
        expect(record['kdf'], 'ARGON2ID');
        expect(record['prehash'], 'PBKDF2-SHA256');
        expect(record['memory_kib'], _testArgon2idParameters.memoryKiB);
      });
      test(
        'retireLegacyKey removes the PBKDF2 key and remains restorable',
        () async {
          final stored = <String, String>{};
          final operations = <String>[];
          when(() => mockStorage.read(any())).thenAnswer(
            (invocation) async =>
                stored[invocation.positionalArguments[0] as String],
          );
          when(() => mockStorage.write(any(), any())).thenAnswer((
            invocation,
          ) async {
            final key = invocation.positionalArguments[0] as String;
            stored[key] = invocation.positionalArguments[1] as String;
            operations.add('write:$key');
          });
          when(() => mockStorage.delete(any())).thenAnswer((invocation) async {
            final key = invocation.positionalArguments[0] as String;
            stored.remove(key);
            operations.add('delete:$key');
          });

          const passphrase = 'migration-passphrase';
          final salt = service.generateSalt();
          await service.initializeWithPassphrase(passphrase, salt);
          final legacy = await encryptLegacyJson(
            {'format': 'legacy'},
            passphrase,
            salt,
          );
          service.setArgon2idWritesEnabled(true);
          final current = await service.encryptJson({'format': 'current'});

          await service.retireLegacyKey();

          final record =
              jsonDecode(stored['sync_key_material_v2']!)
                  as Map<String, dynamic>;
          expect(record['version'], 3);
          expect(record.containsKey('legacy_key'), isFalse);
          expect(stored.containsKey('sync_derived_key'), isFalse);
          expect(
            operations.lastIndexOf('write:sync_derived_key'),
            lessThan(operations.lastIndexOf('delete:sync_derived_key')),
          );
          expect(await service.decryptJson(current), {'format': 'current'});
          await expectLater(
            service.decryptJson(legacy),
            throwsA(isA<SyncEncryptionException>()),
          );
        },
      );

      test('invalid versioned key material reports unusable', () async {
        final logs = captureServiceFailureLogs();
        when(
          () => mockStorage.read('sync_key_material_v2'),
        ).thenAnswer((_) async => '{"version":2,"kdf":"PBKDF2-SHA256"}');

        expect(
          await service.tryRestoreKey(),
          SyncKeyRestoreOutcome.materialUnusable,
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=sync.encryption_key.degraded'),
              contains('step=restore_decode'),
              contains('errorCode='),
              contains('errorRuntimeType='),
            ),
          ),
        );
        verifyNever(() => mockStorage.read('sync_derived_key'));
      });

      test('invalid legacy key length emits a degraded trace', () async {
        final emittedLines = <String>[];
        AppLogger.instance.installSessionSink(emittedLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        when(
          () => mockStorage.read('sync_derived_key'),
        ).thenAnswer((_) async => base64Encode(Uint8List(31)));
        when(
          () => mockStorage.read('sync_key_salt'),
        ).thenAnswer((_) async => base64Encode(Uint8List(32)));

        expect(
          await service.tryRestoreKey(),
          SyncKeyRestoreOutcome.materialUnusable,
        );
        expect(
          emittedLines,
          contains(
            allOf(
              contains('event=sync.encryption_key.degraded'),
              contains('step=restore_legacy_invalid'),
            ),
          ),
        );
      });
    });

    // ============ encryptMessage / decryptMessage ============
    group('encryptMessage / decryptMessage', () {
      test('push payload excludes local UI drafts', () async {
        await initService();
        final message = buildTestMessage(
          content: 'Public answer',
        ).copyWith(uiBlockState: const Value('PRIVATE-DRAFT'));
        final payload = await service.decryptJson(
          await service.encryptMessage(message),
        );
        expect(payload.containsKey('ui_block_state'), isFalse);
        expect(payload.containsKey('uiBlockState'), isFalse);
        expect(jsonEncode(payload), isNot(contains('PRIVATE-DRAFT')));
      });

      test(
        'outbound ciphertext contains no original authority and leaves local row intact',
        () async {
          await initService();
          service.setAadWritesEnabled(true);
          const original =
              '{"hermesTransferBinding":{"grant":"native-device"},"keep":null,"nested":{"hermesTransferBinding":1}}';
          final message = buildTestMessage(
            content: 'local history',
            requestMetadata: original,
          );
          final context = SyncCiphertextContext(
            ownerUserId: 'portable-user',
            recordType: 'sync_messages',
            recordId: 'portable-message',
            revision: 1,
          );
          final encrypted = await service.encryptMessage(
            message,
            context: context,
          );
          // Inspect plaintext from the emitted ciphertext before the inbound scrubber.
          final emitted = await service.decryptJson(
            encrypted,
            context: context,
          );
          expect(
            emitted['request_metadata'],
            '{"keep":null,"nested":{"hermesTransferBinding":1}}',
          );
          expect(emitted['content'], 'local history');
          expect(message.requestMetadata, original);
        },
      );

      for (final legacy in [false, true]) {
        test(
          'authenticated ${legacy ? 'legacy' : 'current'} inbound metadata drops old authority',
          () async {
            const passphrase = 'portable-inbound-test';
            final salt = await initService(passphrase: passphrase);
            final data = <String, dynamic>{
              'content': 'old cloud history',
              'request_metadata':
                  '{"hermesTransferBinding":{"grant":"old"},"keep":[null,1]}',
            };
            final encrypted = legacy
                ? await encryptLegacyJson(data, passphrase, salt)
                : await service.encryptJson(data);
            expect(
              (await service.decryptJson(encrypted))['request_metadata'],
              data['request_metadata'],
            );
            final inbound = await service.decryptMessage(encrypted);
            expect(inbound['request_metadata'], '{"keep":[null,1]}');
            expect(inbound['content'], 'old cloud history');
          },
        );
      }

      test(
        'inbound absent, null, invalid and wrong-type metadata retain prior shape',
        () async {
          await initService();
          for (final data in <Map<String, dynamic>>[
            {'content': 'absent'},
            {'request_metadata': null},
            {'request_metadata': 7},
            {'request_metadata': '{broken'},
            {'request_metadata': ' { "ordinary" : null } '},
          ]) {
            final encrypted = await service.encryptJson(data);
            expect(await service.decryptMessage(encrypted), data);
          }
        },
      );

      test('roundtrips all fields', () async {
        await initService();
        final msg = buildTestMessage(
          content: 'Hello encrypted world',
          thinkingContent: 'Thinking...',
          role: MessageRole.assistant,
          status: MessageStatus.sent,
          modelId: 'openai/gpt-4o',
          tokenCount: 150,
          promptTokens: 50,
          completionTokens: 100,
          generationId: 'gen-abc',
          cost: 0.0025,
          webSearchUsed: true,
          searchCost: 0.005,
          toolCalls: '[{"name":"memory_store"}]',
          toolCallId: 'tc-123',
          requestMetadata: '{"agentRunSyncId":"run-sync-123"}',
        );

        final encrypted = await service.encryptMessage(msg);
        final decrypted = await service.decryptMessage(encrypted);

        expect(decrypted['content'], 'Hello encrypted world');
        expect(decrypted['thinking_content'], 'Thinking...');
        expect(decrypted['role'], 'assistant');
        expect(decrypted['status'], 'sent');
        expect(decrypted['model_id'], 'openai/gpt-4o');
        expect(decrypted['token_count'], 150);
        expect(decrypted['prompt_tokens'], 50);
        expect(decrypted['completion_tokens'], 100);
        expect(decrypted['generation_id'], 'gen-abc');
        expect(decrypted['cost'], 0.0025);
        expect(decrypted['web_search_used'], isTrue);
        expect(decrypted['search_cost'], 0.005);
        expect(decrypted['tool_calls'], '[{"name":"memory_store"}]');
        expect(decrypted['tool_call_id'], 'tc-123');
        expect(
          decrypted['request_metadata'],
          '{"agentRunSyncId":"run-sync-123"}',
        );
      });

      test('roundtrips message with citations list', () async {
        await initService();
        final msg = buildTestMessage(content: 'See [1]', webSearchUsed: true);
        final citations = [
          buildTestCitation(
            url: 'https://example.com/article',
            title: 'Example Article',
            snippet: 'Relevant excerpt',
            startIndex: 4,
            endIndex: 7,
            citationIndex: 1,
          ),
        ];

        final encrypted = await service.encryptMessage(
          msg,
          citations: citations,
        );
        final decrypted = await service.decryptMessage(encrypted);

        final citList = decrypted['citations'] as List<dynamic>;
        expect(citList, hasLength(1));
        final c = citList.first as Map<String, dynamic>;
        expect(c['url'], 'https://example.com/article');
        expect(c['title'], 'Example Article');
        expect(c['snippet'], 'Relevant excerpt');
        expect(c['start_index'], 4);
        expect(c['end_index'], 7);
        expect(c['citation_index'], 1);
      });

      test('roundtrips message with null optional fields', () async {
        await initService();
        final msg = buildTestMessage(content: 'Simple');

        final encrypted = await service.encryptMessage(msg);
        final decrypted = await service.decryptMessage(encrypted);

        expect(decrypted['content'], 'Simple');
        expect(decrypted['thinking_content'], isNull);
        expect(decrypted['model_id'], isNull);
        expect(decrypted['cost'], isNull);
        expect(decrypted['tool_calls'], isNull);
        expect(decrypted.containsKey('citations'), isFalse);
      });

      test('writes the message time as a UTC instant', () async {
        await initService();
        final msg = buildTestMessage(
          createdAt: DateTime.fromMillisecondsSinceEpoch(0),
        );

        final encrypted = await service.encryptMessage(msg);
        final decrypted = await service.decryptMessage(encrypted);

        final raw = decrypted['created_at'] as String;
        expect(raw, endsWith('Z'));
        expect(DateTime.parse(raw).millisecondsSinceEpoch, 0);
      });
    });

    // ============ encryptConversation / decryptConversation ============
    group('encryptConversation / decryptConversation', () {
      test('roundtrips all fields', () async {
        await initService();
        final conv = buildTestConversation(
          title: 'Encrypted Chat',
          emoji: '\u{1F512}',
          isBookmarked: true,
          isAgentic: true,
          modelId: 'anthropic/claude-3.5-sonnet',
          providerId: 'openrouter',
          lastReadAt: DateTime(2025, 3, 1),
        );

        final encrypted = await service.encryptConversation(
          conv,
          folderSyncId: 'folder-uuid-1',
          systemPromptName: 'Default Assistant',
          systemPromptSyncId: 'persona-uuid-1',
        );
        final decrypted = await service.decryptConversation(encrypted);

        expect(decrypted['title'], 'Encrypted Chat');
        expect(decrypted['emoji'], '\u{1F512}');
        expect(decrypted['is_bookmarked'], isTrue);
        expect(decrypted['is_agentic'], isTrue);
        expect(decrypted['model_id'], 'anthropic/claude-3.5-sonnet');
        expect(decrypted['provider_id'], 'openrouter');
        expect(decrypted['folder_sync_id'], 'folder-uuid-1');
        expect(decrypted['system_prompt_name'], 'Default Assistant');
        expect(decrypted['system_prompt_sync_id'], 'persona-uuid-1');
        expect(decrypted['last_read_at'], isNotNull);
      });

      test(
        'omits missing persona identity while keeping the legacy name',
        () async {
          await initService();
          final encrypted = await service.encryptConversation(
            buildTestConversation(),
            systemPromptName: 'Legacy persona',
          );
          final decrypted = await service.decryptConversation(encrypted);

          expect(decrypted['system_prompt_name'], 'Legacy persona');
          expect(decrypted.containsKey('system_prompt_sync_id'), isFalse);
        },
      );

      test('roundtrips with null folderSyncId and systemPromptName', () async {
        await initService();
        final conv = buildTestConversation(title: 'Standalone');

        final encrypted = await service.encryptConversation(conv);
        final decrypted = await service.decryptConversation(encrypted);

        expect(decrypted['title'], 'Standalone');
        expect(decrypted['folder_sync_id'], isNull);
        expect(decrypted.containsKey('system_prompt_name'), isFalse);
        // No persona is an explicit null so clearing one propagates.
        expect(decrypted.containsKey('system_prompt_sync_id'), isTrue);
        expect(decrypted['system_prompt_sync_id'], isNull);
      });

      test('writes conversation times as UTC instants', () async {
        await initService();
        final epoch = DateTime.fromMillisecondsSinceEpoch(0);
        final conv = buildTestConversation(
          createdAt: epoch,
          updatedAt: epoch,
          lastReadAt: epoch,
        );

        final encrypted = await service.encryptConversation(conv);
        final decrypted = await service.decryptConversation(encrypted);

        for (final key in ['created_at', 'updated_at', 'last_read_at']) {
          final raw = decrypted[key] as String;
          expect(raw, endsWith('Z'), reason: key);
          expect(DateTime.parse(raw).millisecondsSinceEpoch, 0, reason: key);
        }
      });
    });

    // ============ encryptFolder / decryptFolder ============
    group('encryptFolder / decryptFolder', () {
      test('roundtrips folder name, icon, timestamps', () async {
        await initService();
        final folder = buildTestFolder(
          name: 'Work Projects',
          icon: '\u{1F4BC}',
        );

        final encrypted = await service.encryptFolder(folder);
        final decrypted = await service.decryptFolder(encrypted);

        expect(decrypted['name'], 'Work Projects');
        expect(decrypted['icon'], '\u{1F4BC}');
        expect(decrypted['created_at'], isNotNull);
        expect(decrypted['updated_at'], isNotNull);
      });

      test('roundtrips folder with null icon', () async {
        await initService();
        final folder = buildTestFolder(name: 'No Icon');

        final encrypted = await service.encryptFolder(folder);
        final decrypted = await service.decryptFolder(encrypted);

        expect(decrypted['name'], 'No Icon');
        expect(decrypted['icon'], isNull);
      });
    });

    // ============ encryptToolData / decryptToolData ============
    group('encryptToolData / decryptToolData', () {
      test('roundtrips with category, data, tags', () async {
        await initService();
        final td = buildTestToolData(
          category: 'meal',
          data: '{"food":"pizza","calories":800}',
          tags: '["lunch","italian"]',
        );

        final encrypted = await service.encryptToolData(td);
        final decrypted = await service.decryptToolData(encrypted);

        expect(decrypted['category'], 'meal');
        expect(decrypted['data'], '{"food":"pizza","calories":800}');
        expect(decrypted['tags'], '["lunch","italian"]');
        expect(decrypted['created_at'], isNotNull);
      });

      test('roundtrips with null tags', () async {
        await initService();
        final td = buildTestToolData(
          category: 'note',
          data: '{"text":"hello"}',
        );

        final encrypted = await service.encryptToolData(td);
        final decrypted = await service.decryptToolData(encrypted);

        expect(decrypted['category'], 'note');
        expect(decrypted.containsKey('tags'), isFalse);
      });
    });

    // ============ encryptAgentMemory / decryptAgentMemory ============
    group('encryptAgentMemory / decryptAgentMemory', () {
      AgentMemory buildMemory({
        AgentMemoryScope scope = AgentMemoryScope.conversation,
        int? projectId,
        int? conversationId = 7,
        String? detailsJson = '{"label":"release_notes","priority":2}',
        String? deletedByActor,
        DateTime? deletedAt,
      }) {
        final created = DateTime(2025, 4, 2, 9, 15);
        final updated = DateTime(2025, 4, 3, 11, 45);
        return AgentMemory(
          id: 1,
          memoryUuid: 'mem-uuid-abc',
          type: AgentMemoryType.record,
          title: 'Prefers concise release notes',
          summary: 'Use direct, short summaries for release notes.',
          detailsJson: detailsJson,
          scope: scope,
          projectId: projectId,
          conversationId: conversationId,
          sourceKind: AgentMemorySourceKind.agentRun,
          sourceLabel: 'meal',
          // Local-only FK provenance is intentionally NOT encrypted.
          sourceAgentRunId: 42,
          sourceProjectFileId: null,
          sourceWorkspaceFileId: null,
          provenanceJson: '{"kind":"manual"}',
          confidence: 0.9,
          confidenceReason: 'stated directly by the user',
          isUserVisible: true,
          includeInHydration: true,
          status: AgentMemoryStatus.active,
          createdAt: created,
          updatedAt: updated,
          deletedAt: deletedAt,
          createdBy: 'agent',
          updatedBy: 'user',
          deletedBy: deletedByActor,
          isDeleted: false,
          syncId: 'sync-id-1',
          localRevision: 3,
          pendingSync: true,
        );
      }

      test('roundtrips all user-content fields', () async {
        await initService();
        final memory = buildMemory();

        final encrypted = await service.encryptAgentMemory(memory);
        final decrypted = await service.decryptAgentMemory(encrypted);

        expect(decrypted['memory_uuid'], 'mem-uuid-abc');
        expect(decrypted['type'], 'record');
        expect(decrypted['title'], 'Prefers concise release notes');
        expect(
          decrypted['summary'],
          'Use direct, short summaries for release notes.',
        );
        expect(
          decrypted['details_json'],
          '{"label":"release_notes","priority":2}',
        );
        expect(decrypted['scope'], 'conversation');
        expect(decrypted['source_kind'], 'agentRun');
        expect(decrypted['source_label'], 'meal');
        expect(decrypted['provenance_json'], '{"kind":"manual"}');
        expect(decrypted['confidence'], 0.9);
        expect(decrypted['confidence_reason'], 'stated directly by the user');
        expect(decrypted['is_user_visible'], isTrue);
        expect(decrypted['include_in_hydration'], isTrue);
        expect(decrypted['status'], 'active');
        expect(decrypted['created_at'], isNotNull);
        expect(decrypted['updated_at'], isNotNull);
        expect(decrypted['created_by'], 'agent');
        expect(decrypted['updated_by'], 'user');
        expect(decrypted['deleted_at'], isNull);
        expect(decrypted['deleted_by'], isNull);

        // Routing (project/conversation) and local-only FK provenance are not
        // part of the encrypted payload.
        expect(decrypted.containsKey('project_id'), isFalse);
        expect(decrypted.containsKey('conversation_id'), isFalse);
        expect(decrypted.containsKey('source_agent_run_id'), isFalse);
      });

      test('ciphertext is not plaintext', () async {
        await initService();
        final memory = buildMemory();

        final encrypted = await service.encryptAgentMemory(memory);
        final decodedCipher = utf8.decode(
          base64Decode(encrypted.encryptedContent.substring('v2:'.length)),
          allowMalformed: true,
        );

        expect(encrypted.encryptedContent, isNotEmpty);
        expect(decodedCipher, isNot(contains('Prefers concise release notes')));
        expect(decodedCipher, isNot(contains('release_notes')));
      });

      test('roundtrips a soft-deleted tombstone with null details', () async {
        await initService();
        final memory = buildMemory(
          scope: AgentMemoryScope.global,
          conversationId: null,
          detailsJson: null,
          deletedAt: DateTime(2025, 4, 4, 8),
          deletedByActor: 'user',
        );

        final encrypted = await service.encryptAgentMemory(memory);
        final decrypted = await service.decryptAgentMemory(encrypted);

        expect(decrypted['scope'], 'global');
        expect(decrypted['details_json'], isNull);
        expect(decrypted['deleted_at'], isNotNull);
        expect(decrypted['deleted_by'], 'user');
      });
    });

    group('encryptAgentRun / decryptAgentRun', () {
      AgentRun buildRun() {
        final now = DateTime.utc(2026, 7, 27, 12);
        return AgentRun(
          id: 7,
          parentRunId: 3,
          conversationId: 11,
          assistantMessageId: 13,
          title: 'Terminal research run',
          query: 'Compare the release notes',
          runType: 'research',
          status: AgentRunStatus.completed,
          resultMarkdown: '# Result',
          metadata: '{"sourceCount":2}',
          createdAt: now,
          updatedAt: now.add(const Duration(minutes: 2)),
          completedAt: now.add(const Duration(minutes: 2)),
          syncId: 'run-sync-7',
          localRevision: 1,
          pendingSync: true,
          isDeleted: false,
        );
      }

      AgentRunStep buildStep(
        int index, {
        String? inputJson = '{"query":"release"}',
        String? outputJson = '{"matches":2}',
      }) {
        final now = DateTime.utc(2026, 7, 27, 12);
        return AgentRunStep(
          id: index + 1,
          runId: 7,
          stepIndex: index,
          title: 'Step $index',
          detail: 'Sanitized detail',
          capability: 'web',
          status: AgentRunStepStatus.completed,
          inputJson: inputJson,
          outputJson: outputJson,
          startedAt: now.add(Duration(seconds: index)),
          completedAt: now.add(Duration(seconds: index + 1)),
          createdAt: now,
          updatedAt: now,
        );
      }

      test('roundtrips a run, routing references, and ordered steps', () async {
        await initService();

        final encrypted = await service.encryptAgentRun(
          buildRun(),
          [buildStep(1), buildStep(0)],
          conversationSyncId: 'conversation-sync',
          assistantMessageSyncId: 'message-sync',
          parentRunSyncId: 'parent-run-sync',
        );
        final decrypted = await service.decryptAgentRun(encrypted);
        final steps = decrypted['steps'] as List<dynamic>;

        expect(decrypted['title'], 'Terminal research run');
        expect(decrypted['query'], 'Compare the release notes');
        expect(decrypted['status'], 'completed');
        expect(decrypted['result_markdown'], '# Result');
        expect(decrypted['conversation_sync_id'], 'conversation-sync');
        expect(decrypted['assistant_message_sync_id'], 'message-sync');
        expect(decrypted['parent_run_sync_id'], 'parent-run-sync');
        expect(decrypted.containsKey('progress_label'), isFalse);
        expect(steps.map((step) => step['step_index']), [0, 1]);
        expect(steps.first['capability'], 'web');
      });

      test('marks each step JSON value truncated at 16 KB', () async {
        await initService();
        final oversized = jsonEncode({
          'value': List.filled(20 * 1024, 'x').join(),
        });

        final encrypted = await service.encryptAgentRun(buildRun(), [
          buildStep(0, inputJson: oversized, outputJson: oversized),
        ]);
        final decrypted = await service.decryptAgentRun(encrypted);
        final step = (decrypted['steps'] as List<dynamic>).single;
        final input = step['input_json'] as String;
        final output = step['output_json'] as String;

        expect(utf8.encode(input).length, lessThanOrEqualTo(16 * 1024));
        expect(utf8.encode(output).length, lessThanOrEqualTo(16 * 1024));
        expect(jsonDecode(input)['truncated'], isTrue);
        expect(jsonDecode(output)['truncated'], isTrue);
      });

      test(
        'drops oldest step JSON first when the steps array exceeds 1 MB',
        () async {
          await initService();
          final oversized = jsonEncode({
            'value': List.filled(20 * 1024, 'y').join(),
          });
          final steps = [
            for (var index = 0; index < 40; index++)
              buildStep(index, inputJson: oversized, outputJson: oversized),
          ];

          final encrypted = await service.encryptAgentRun(buildRun(), steps);
          final decrypted = await service.decryptAgentRun(encrypted);
          final decodedSteps = decrypted['steps'] as List<dynamic>;

          expect(decodedSteps.first['input_json'], isNull);
          expect(decodedSteps.first['output_json'], isNull);
          expect(decodedSteps.last['input_json'], isNotNull);
          expect(decodedSteps.last['output_json'], isNotNull);
          expect(
            utf8.encode(jsonEncode(decodedSteps)).length,
            lessThanOrEqualTo(1024 * 1024),
          );
        },
      );
    });

    // ============ encryptAttachmentMetadata / decryptAttachmentMetadata ============
    group('encryptAttachmentMetadata / decryptAttachmentMetadata', () {
      test('roundtrips fileName, type, fileSize, mimeType', () async {
        await initService();

        final encrypted = await service.encryptAttachmentMetadata(
          fileName: 'photo.jpg',
          type: 'image',
          fileSize: 204800,
          mimeType: 'image/jpeg',
        );
        final decrypted = await service.decryptAttachmentMetadata(encrypted);

        expect(decrypted['file_name'], 'photo.jpg');
        expect(decrypted['type'], 'image');
        expect(decrypted['file_size'], 204800);
        expect(decrypted['mime_type'], 'image/jpeg');
      });

      test('roundtrips with null mimeType', () async {
        await initService();

        final encrypted = await service.encryptAttachmentMetadata(
          fileName: 'data.bin',
          type: 'document',
          fileSize: 1024,
        );
        final decrypted = await service.decryptAttachmentMetadata(encrypted);

        expect(decrypted['file_name'], 'data.bin');
        expect(decrypted['mime_type'], isNull);
      });
    });

    // ============ encryptApiKeys / decryptApiKeys ============
    group('encryptApiKeys / decryptApiKeys', () {
      test('roundtrips API key map (multiple providers)', () async {
        await initService();
        final keys = {
          'openrouter': 'sk-or-v1-abc123',
          'openai': 'sk-proj-xyz789',
        };

        final encrypted = await service.encryptApiKeys(keys);
        final decrypted = await service.decryptApiKeys(encrypted);

        expect(decrypted['openrouter'], 'sk-or-v1-abc123');
        expect(decrypted['openai'], 'sk-proj-xyz789');
        expect(decrypted, hasLength(2));
      });

      test('decrypts empty keys map gracefully', () async {
        await initService();

        final encrypted = await service.encryptApiKeys(<String, String>{});
        final decrypted = await service.decryptApiKeys(encrypted);

        expect(decrypted, isEmpty);
      });
    });

    // ============ encryptAttachmentData / decryptAttachmentData ============
    group('encryptAttachmentData / decryptAttachmentData', () {
      test('small file roundtrip via main thread path', () async {
        await initService();
        // 1KB file — well under the 64KB isolate threshold
        final data = Uint8List.fromList(List.generate(1024, (i) => i % 256));

        final encrypted = await service.encryptAttachmentData(data);
        final decrypted = await service.decryptAttachmentData(encrypted);

        expect(decrypted, equals(data));
      });

      test('larger file roundtrip via isolate path', () async {
        await initService();
        // 100KB file — above the 64KB threshold
        final data = Uint8List.fromList(List.generate(100000, (i) => i % 256));

        final encrypted = await service.encryptAttachmentData(data);
        final decrypted = await service.decryptAttachmentData(encrypted);

        expect(decrypted, equals(data));
      });
    });
  });
}
