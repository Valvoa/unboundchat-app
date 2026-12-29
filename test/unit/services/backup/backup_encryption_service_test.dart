// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/backup/backup_encryption_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;
import 'package:unboundchat/services/storage/secure_storage_service.dart';

const _testArgon2idParameters = crypto_isolate.Argon2idParameters(
  memoryKiB: 64,
  iterations: 1,
  parallelism: 1,
);
void main() {
  late BackupEncryptionService service;

  setUp(() {
    service = BackupEncryptionService(
      argon2idParameters: _testArgon2idParameters,
    );
  });

  /// Small (<64KB) payload that exercises the in-process AES path,
  /// not the background-isolate path.
  Uint8List smallPayload(int length) =>
      Uint8List.fromList(List<int>.generate(length, (i) => i % 256));

  Future<BackupEncryptionKeyMaterial> keyMaterial(String password) async {
    final salt = service.generateSalt();
    final passphraseBytes = await crypto_isolate.deriveArgon2idKeyInBackground(
      secret: Uint8List.fromList(utf8.encode(password)),
      salt: salt,
      parameters: service.argon2idParameters,
    );
    final deviceSalt = service.generateSalt();
    final deviceKey = await service.deriveKey(
      'device-local-secret',
      deviceSalt,
    );
    return BackupEncryptionKeyMaterial(
      passphraseKdfSalt: base64Encode(salt),
      passphraseWrappingKey: base64Encode(passphraseBytes),
      deviceWrappingKey: base64Encode(await deviceKey.extractBytes()),
      passphraseKdf: BackupPassphraseKdf.argon2id,
      argon2idParameters: service.argon2idParameters,
      argon2idProfileVersion: service.currentArgon2idProfileVersion,
    );
  }

  Future<BackupEncryptionKeyMaterial> migratedKeyMaterial(
    String password,
  ) async {
    final salt = service.generateSalt();
    final legacyKey = await service.deriveKey(password, salt);
    final legacyBytes = Uint8List.fromList(await legacyKey.extractBytes());
    final passphraseBytes = await crypto_isolate.deriveArgon2idKeyInBackground(
      secret: legacyBytes,
      salt: salt,
      parameters: service.argon2idParameters,
    );
    final deviceSalt = service.generateSalt();
    final deviceKey = await service.deriveKey(
      'device-local-secret',
      deviceSalt,
    );
    return BackupEncryptionKeyMaterial(
      passphraseKdfSalt: base64Encode(salt),
      passphraseWrappingKey: base64Encode(passphraseBytes),
      deviceWrappingKey: base64Encode(await deviceKey.extractBytes()),
      passphraseKdf: BackupPassphraseKdf.argon2idAfterPbkdf2Sha256,
      argon2idParameters: service.argon2idParameters,
      argon2idProfileVersion: service.currentArgon2idProfileVersion,
    );
  }

  Future<Uint8List> legacyWrappedBackup(
    Uint8List archive,
    String passphrase,
  ) async {
    final salt = service.generateSalt();
    final wrappingKey = await service.deriveKey(passphrase, salt);
    final dataKey = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
    final encryptedArchive = await service.encrypt(archive, SecretKey(dataKey));
    final wrappedKey = await service.encrypt(dataKey, wrappingKey);
    final metadata = utf8.encode(
      jsonEncode({
        'version': 1,
        'algorithm': 'AES-256-GCM',
        'kdf': 'PBKDF2-SHA256',
        'kdf_iterations': 100000,
        'key_length': 32,
        'passphrase_salt': base64Encode(salt),
        'wraps': [
          {'type': 'passphrase', 'wrapped_key': base64Encode(wrappedKey)},
        ],
      }),
    );
    final result = Uint8List(
      BackupFileHeader.headerSize +
          4 +
          metadata.length +
          encryptedArchive.length,
    );
    result.setRange(
      0,
      BackupFileHeader.headerSize,
      const BackupFileHeader(
        fileVersion: BackupFileHeader.versionWrappedEncrypted,
      ).toBytes(),
    );
    ByteData.sublistView(
      result,
      BackupFileHeader.headerSize,
      BackupFileHeader.headerSize + 4,
    ).setUint32(0, metadata.length);
    result.setRange(
      BackupFileHeader.headerSize + 4,
      BackupFileHeader.headerSize + 4 + metadata.length,
      metadata,
    );
    result.setRange(
      BackupFileHeader.headerSize + 4 + metadata.length,
      result.length,
      encryptedArchive,
    );
    return result;
  }

  Uint8List rewriteWrappedMetadata(
    Uint8List file,
    void Function(Map<String, dynamic>) mutate,
  ) {
    final oldLength = ByteData.sublistView(
      file,
      BackupFileHeader.headerSize,
      BackupFileHeader.headerSize + 4,
    ).getUint32(0);
    const oldStart = BackupFileHeader.headerSize + 4;
    final oldEnd = oldStart + oldLength;
    final metadata =
        jsonDecode(utf8.decode(file.sublist(oldStart, oldEnd)))
            as Map<String, dynamic>;
    mutate(metadata);
    final encoded = utf8.encode(jsonEncode(metadata));
    final rewritten = Uint8List(
      BackupFileHeader.headerSize + 4 + encoded.length + file.length - oldEnd,
    );
    rewritten.setRange(0, BackupFileHeader.headerSize, file);
    ByteData.sublistView(
      rewritten,
      BackupFileHeader.headerSize,
      BackupFileHeader.headerSize + 4,
    ).setUint32(0, encoded.length);
    rewritten.setRange(
      BackupFileHeader.headerSize + 4,
      BackupFileHeader.headerSize + 4 + encoded.length,
      encoded,
    );
    rewritten.setRange(
      BackupFileHeader.headerSize + 4 + encoded.length,
      rewritten.length,
      file.sublist(oldEnd),
    );
    return rewritten;
  }

  group('operation-scoped backup media key', () {
    test(
      'portable derivation survives both wraps and differs for a new backup',
      () async {
        final material = await keyMaterial('synthetic-passphrase');
        final info = Uint8List.fromList(
          utf8.encode('synthetic-asset-generation-1'),
        );
        final aes = AesGcm.with256bits();
        late BackupDataKeyScope retained;
        late SecretKey retainedKey;
        late SecretBox portable;
        final backup = await service.createWrappedEncryptedBackupScoped(
          keyMaterial: material,
          buildArchive: (keys) async {
            retained = keys;
            await keys.withDerivedKey(
              info: info,
              use: (key) async {
                retainedKey = key;
                portable = await aes.encrypt([1, 2, 3], secretKey: key);
              },
            );
            return smallPayload(32);
          },
        );
        expect(retainedKey.isDestroyed, isTrue);
        var called = false;
        await expectLater(
          retained.withDerivedKey(
            info: info,
            use: (_) async {
              called = true;
            },
          ),
          throwsStateError,
        );
        expect(called, isFalse);
        for (final device in [false, true]) {
          await service.consumeBackupDataScoped(
            fileData: backup,
            securityKey: device ? null : 'synthetic-passphrase',
            keyMaterial: device ? material : null,
            consume: (archive, keys) async {
              expect(archive, smallPayload(32));
              await keys!.withDerivedKey(
                info: info,
                use: (key) async {
                  expect(await aes.decrypt(portable, secretKey: key), [
                    1,
                    2,
                    3,
                  ]);
                },
              );
            },
          );
        }
        await service.createWrappedEncryptedBackupScoped(
          keyMaterial: material,
          buildArchive: (keys) async {
            await keys.withDerivedKey(
              info: info,
              use: (key) async {
                await expectLater(
                  aes.decrypt(portable, secretKey: key),
                  throwsA(isA<SecretBoxAuthenticationError>()),
                );
              },
            );
            return smallPayload(32);
          },
        );
      },
    );

    test(
      'closing rejects new work and waits for an already running derivation',
      () async {
        final material = await keyMaterial('synthetic-passphrase');
        final entered = Completer<void>();
        final release = Completer<void>();
        late BackupDataKeyScope scope;
        late SecretKey derived;
        late Future<void> inFlight;
        final info = Uint8List.fromList([1, 2, 3]);
        final backup = service.createWrappedEncryptedBackupScoped(
          keyMaterial: material,
          buildArchive: (keys) async {
            scope = keys;
            inFlight = keys.withDerivedKey(
              info: info,
              use: (key) async {
                derived = key;
                entered.complete();
                await release.future;
              },
            );
            await entered.future;
            return smallPayload(16);
          },
        );
        await entered.future;
        await Future<void>.delayed(Duration.zero);
        expect(derived.isDestroyed, isFalse);
        await expectLater(
          scope.withDerivedKey(info: info, use: (_) async {}),
          throwsStateError,
        );
        expect(
          await backup
              .then((_) => true)
              .timeout(
                const Duration(milliseconds: 30),
                onTimeout: () => false,
              ),
          isFalse,
        );
        release.complete();
        await inFlight;
        await backup;
        expect(derived.isDestroyed, isTrue);
      },
    );

    test('failed capture closes a retained scope', () async {
      late BackupDataKeyScope scope;
      await expectLater(
        service.createWrappedEncryptedBackupScoped(
          keyMaterial: await keyMaterial('synthetic-passphrase'),
          buildArchive: (keys) async {
            scope = keys;
            throw StateError('synthetic_capture_failure');
          },
        ),
        throwsStateError,
      );
      await expectLater(
        scope.withDerivedKey(info: Uint8List.fromList([1]), use: (_) async {}),
        throwsStateError,
      );
    });
  });

  group('BackupEncryptionService.generateSalt', () {
    test('produces a 32-byte salt', () {
      final salt = service.generateSalt();
      expect(salt.length, 32);
    });

    test('produces different salts on each call', () {
      final a = service.generateSalt();
      final b = service.generateSalt();
      // Equal-length comparison; collisions of 32 random bytes are
      // statistically impossible.
      expect(a, isNot(equals(b)));
    });
  });

  group('BackupEncryptionService.encrypt/decrypt', () {
    test('round-trips a small payload exactly', () async {
      final salt = service.generateSalt();
      final key = await service.deriveKey('correct-horse-battery-staple', salt);

      final plaintext = smallPayload(1024);
      final ciphertext = await service.encrypt(plaintext, key);
      final recovered = await service.decrypt(ciphertext, key);

      expect(recovered, equals(plaintext));
    });

    test('encrypted output is structurally larger than input '
        '(nonce + mac overhead)', () async {
      final salt = service.generateSalt();
      final key = await service.deriveKey('passphrase', salt);

      final plaintext = smallPayload(100);
      final ciphertext = await service.encrypt(plaintext, key);

      // Nonce (12) + ciphertext (100) + mac (16) = 128
      expect(ciphertext.length, plaintext.length + 12 + 16);
    });

    test('two encryptions of the same plaintext produce different '
        'ciphertexts (random nonce)', () async {
      final salt = service.generateSalt();
      final key = await service.deriveKey('passphrase', salt);
      final plaintext = smallPayload(64);

      final a = await service.encrypt(plaintext, key);
      final b = await service.encrypt(plaintext, key);

      expect(a, isNot(equals(b)));
    });

    test('decrypt with wrong key throws invalidSecurityKey', () async {
      final salt = service.generateSalt();
      final rightKey = await service.deriveKey('right-key', salt);
      final wrongKey = await service.deriveKey('wrong-key', salt);

      final ciphertext = await service.encrypt(smallPayload(64), rightKey);

      await expectLater(
        () => service.decrypt(ciphertext, wrongKey),
        throwsA(
          isA<BackupException>().having(
            (e) => e.type,
            'type',
            BackupErrorType.invalidSecurityKey,
          ),
        ),
      );
    });

    test('decrypt of too-short data throws corruptedBackup', () async {
      final salt = service.generateSalt();
      final key = await service.deriveKey('passphrase', salt);

      // 12 (nonce) + 16 (mac) = 28; anything shorter is structurally invalid.
      final tooShort = Uint8List(20);
      await expectLater(
        () => service.decrypt(tooShort, key),
        throwsA(
          isA<BackupException>().having(
            (e) => e.type,
            'type',
            BackupErrorType.corruptedBackup,
          ),
        ),
      );
    });

    test('decrypt fails on tampered ciphertext', () async {
      final salt = service.generateSalt();
      final key = await service.deriveKey('passphrase', salt);

      final ciphertext = await service.encrypt(smallPayload(64), key);
      // Flip a byte in the ciphertext body (after nonce, before mac).
      ciphertext[20] = ciphertext[20] ^ 0xFF;

      await expectLater(
        () => service.decrypt(ciphertext, key),
        throwsA(
          isA<BackupException>().having(
            (e) => e.type,
            'type',
            BackupErrorType.invalidSecurityKey,
          ),
        ),
      );
    });
  });

  group('legacy direct-PBKDF2 backup compatibility', () {
    test('round-trips through extractBackupData with the same key', () async {
      const passphrase = 'shared-secret';
      final archive = smallPayload(2048);

      final encrypted = await service.createLegacyEncryptedBackupForTesting(
        archiveData: archive,
        securityKey: passphrase,
      );
      final recovered = await service.extractBackupData(
        fileData: encrypted,
        securityKey: passphrase,
      );

      expect(recovered, equals(archive));
    });

    test('isBackupEncrypted reports true for an encrypted backup', () async {
      final encrypted = await service.createLegacyEncryptedBackupForTesting(
        archiveData: smallPayload(128),
        securityKey: 'k',
      );

      expect(service.isBackupEncrypted(encrypted), isTrue);
    });

    test('extracting an encrypted backup without a key throws', () async {
      final encrypted = await service.createLegacyEncryptedBackupForTesting(
        archiveData: smallPayload(128),
        securityKey: 'k',
      );

      await expectLater(
        () => service.extractBackupData(fileData: encrypted, securityKey: null),
        throwsA(isA<BackupException>()),
      );
    });

    test('extracting an encrypted backup with the wrong key throws '
        'invalidSecurityKey', () async {
      final encrypted = await service.createLegacyEncryptedBackupForTesting(
        archiveData: smallPayload(128),
        securityKey: 'right',
      );

      await expectLater(
        () => service.extractBackupData(
          fileData: encrypted,
          securityKey: 'wrong',
        ),
        throwsA(
          isA<BackupException>().having(
            (e) => e.type,
            'type',
            BackupErrorType.invalidSecurityKey,
          ),
        ),
      );
    });
  });

  group('BackupEncryptionService.createWrappedEncryptedBackup', () {
    test(
      'creates a v2 encrypted backup that restores with passphrase',
      () async {
        const passphrase = 'shared-secret';
        final archive = smallPayload(2048);
        final material = await keyMaterial(passphrase);

        final encrypted = await service.createWrappedEncryptedBackup(
          archiveData: archive,
          keyMaterial: material,
        );

        expect(
          service.getBackupFileVersion(encrypted),
          BackupFileHeader.versionWrappedEncrypted,
        );
        expect(service.isBackupEncrypted(encrypted), isTrue);

        final recovered = await service.extractBackupData(
          fileData: encrypted,
          securityKey: passphrase,
        );

        expect(recovered, equals(archive));

        final metadataLength = ByteData.sublistView(
          encrypted,
          BackupFileHeader.headerSize,
          BackupFileHeader.headerSize + 4,
        ).getUint32(0);
        final metadata =
            jsonDecode(
                  utf8.decode(
                    encrypted.sublist(
                      BackupFileHeader.headerSize + 4,
                      BackupFileHeader.headerSize + 4 + metadataLength,
                    ),
                  ),
                )
                as Map<String, dynamic>;
        expect(metadata['version'], 2);
        expect(metadata['kdf'], 'ARGON2ID');
        expect(metadata['memory_kib'], _testArgon2idParameters.memoryKiB);
        expect(metadata['iterations'], _testArgon2idParameters.iterations);
        expect(metadata['kdf_version'], 1);
        expect(metadata['key_length'], 32);
      },
    );

    test('legacy PBKDF2 wrapped backup remains readable', () async {
      const passphrase = 'legacy-passphrase';
      final archive = smallPayload(768);
      final encrypted = await legacyWrappedBackup(archive, passphrase);

      final recovered = await service.extractBackupData(
        fileData: encrypted,
        securityKey: passphrase,
      );

      expect(recovered, archive);
    });

    test(
      'migrated PBKDF2 material creates portable Argon2id backups',
      () async {
        const passphrase = 'legacy-passphrase';
        final archive = smallPayload(1024);
        final encrypted = await service.createWrappedEncryptedBackup(
          archiveData: archive,
          keyMaterial: await migratedKeyMaterial(passphrase),
        );

        final recovered = await service.extractBackupData(
          fileData: encrypted,
          securityKey: passphrase,
        );

        expect(recovered, archive);
      },
    );

    test(
      'v2 encrypted backup restores with local device key material',
      () async {
        final archive = smallPayload(1024);
        final material = await keyMaterial('passphrase');

        final encrypted = await service.createWrappedEncryptedBackup(
          archiveData: archive,
          keyMaterial: material,
        );
        final recovered = await service.extractBackupData(
          fileData: encrypted,
          keyMaterial: material,
        );

        expect(recovered, equals(archive));
      },
    );

    test('wrong local device key material throws invalidSecurityKey', () async {
      final encrypted = await service.createWrappedEncryptedBackup(
        archiveData: smallPayload(128),
        keyMaterial: await keyMaterial('passphrase'),
      );
      final wrongMaterial = await keyMaterial('passphrase');

      await expectLater(
        () => service.extractBackupData(
          fileData: encrypted,
          keyMaterial: wrongMaterial,
        ),
        throwsA(
          isA<BackupException>().having(
            (e) => e.type,
            'type',
            BackupErrorType.invalidSecurityKey,
          ),
        ),
      );
    });

    test('wrong v2 passphrase throws invalidSecurityKey', () async {
      final encrypted = await service.createWrappedEncryptedBackup(
        archiveData: smallPayload(128),
        keyMaterial: await keyMaterial('right'),
      );

      await expectLater(
        () => service.extractBackupData(
          fileData: encrypted,
          securityKey: 'wrong',
        ),
        throwsA(
          isA<BackupException>().having(
            (e) => e.type,
            'type',
            BackupErrorType.invalidSecurityKey,
          ),
        ),
      );
    });
    test('reader dispatches immutable KDF profile version', () async {
      const passphrase = 'profile-version';
      final archive = smallPayload(512);
      final encrypted = await service.createWrappedEncryptedBackup(
        archiveData: archive,
        keyMaterial: await keyMaterial(passphrase),
      );
      const futureWriterProfile = crypto_isolate.Argon2idParameters(
        memoryKiB: 128,
        iterations: 1,
        parallelism: 1,
      );
      final reader = BackupEncryptionService(
        argon2idParameters: futureWriterProfile,
        currentArgon2idProfileVersion: 2,
        supportedArgon2idProfiles: const {
          1: _testArgon2idParameters,
          2: futureWriterProfile,
        },
      );

      expect(
        await reader.extractBackupData(
          fileData: encrypted,
          securityKey: passphrase,
        ),
        archive,
      );
    });

    test(
      'writer labels and restores its current KDF profile version',
      () async {
        const passphrase = 'future-profile';
        const futureProfile = crypto_isolate.Argon2idParameters(
          memoryKiB: 128,
          iterations: 1,
          parallelism: 1,
        );
        final writer = BackupEncryptionService(
          argon2idParameters: futureProfile,
          currentArgon2idProfileVersion: 2,
          supportedArgon2idProfiles: const {
            1: _testArgon2idParameters,
            2: futureProfile,
          },
        );
        final material = await writer.createKeyMaterialFromPassphrase(
          passphrase,
        );
        final encrypted = await writer.createWrappedEncryptedBackup(
          archiveData: smallPayload(256),
          keyMaterial: material,
        );
        final metadataLength = ByteData.sublistView(
          encrypted,
          BackupFileHeader.headerSize,
          BackupFileHeader.headerSize + 4,
        ).getUint32(0);
        final metadata =
            jsonDecode(
                  utf8.decode(
                    encrypted.sublist(
                      BackupFileHeader.headerSize + 4,
                      BackupFileHeader.headerSize + 4 + metadataLength,
                    ),
                  ),
                )
                as Map<String, dynamic>;

        expect(material.argon2idProfileVersion, 2);
        expect(metadata['kdf_version'], 2);
        expect(writer.createWrappedEncryptionInfo(material).kdfVersion, 2);
        expect(
          await writer.extractBackupData(
            fileData: encrypted,
            securityKey: passphrase,
          ),
          smallPayload(256),
        );
      },
    );

    test('malformed wrapped key is a typed corruption error', () async {
      final encrypted = await service.createWrappedEncryptedBackup(
        archiveData: smallPayload(128),
        keyMaterial: await keyMaterial('passphrase'),
      );
      final malformed = rewriteWrappedMetadata(encrypted, (metadata) {
        final wraps = metadata['wraps'] as List<dynamic>;
        (wraps.first as Map<String, dynamic>)['wrapped_key'] = '***';
      });

      await expectLater(
        () => service.extractBackupData(
          fileData: malformed,
          securityKey: 'passphrase',
        ),
        throwsA(
          isA<BackupException>().having(
            (error) => error.type,
            'type',
            BackupErrorType.corruptedBackup,
          ),
        ),
      );
    });

    test('unknown KDF profile version fails closed', () async {
      final encrypted = await service.createWrappedEncryptedBackup(
        archiveData: smallPayload(128),
        keyMaterial: await keyMaterial('passphrase'),
      );
      final unknown = rewriteWrappedMetadata(
        encrypted,
        (metadata) => metadata['kdf_version'] = 999,
      );

      await expectLater(
        () => service.extractBackupData(
          fileData: unknown,
          securityKey: 'passphrase',
        ),
        throwsA(
          isA<BackupException>().having(
            (error) => error.type,
            'type',
            BackupErrorType.incompatibleVersion,
          ),
        ),
      );
    });
  });

  group('BackupEncryptionService.createUnencryptedBackup', () {
    test('round-trips through extractBackupData with no key', () async {
      final archive = smallPayload(1024);

      final unencrypted = service.createUnencryptedBackup(archiveData: archive);
      final recovered = await service.extractBackupData(
        fileData: unencrypted,
        securityKey: null,
      );

      expect(recovered, equals(archive));
    });

    test('isBackupEncrypted reports false for an unencrypted backup', () {
      final unencrypted = service.createUnencryptedBackup(
        archiveData: smallPayload(128),
      );

      expect(service.isBackupEncrypted(unencrypted), isFalse);
    });

    test('extracting an unencrypted backup ignores a provided key', () async {
      final archive = smallPayload(256);
      final unencrypted = service.createUnencryptedBackup(archiveData: archive);

      final recovered = await service.extractBackupData(
        fileData: unencrypted,
        securityKey: 'this-is-unused',
      );

      expect(recovered, equals(archive));
    });
    test('unknown low file version is rejected as incompatible', () async {
      final unknown = Uint8List(BackupFileHeader.headerSize + 1);
      unknown.setRange(
        0,
        BackupFileHeader.headerSize,
        const BackupFileHeader(fileVersion: 0).toBytes(),
      );

      await expectLater(
        () => service.extractBackupData(fileData: unknown),
        throwsA(
          isA<BackupException>().having(
            (error) => error.type,
            'type',
            BackupErrorType.incompatibleVersion,
          ),
        ),
      );
    });
  });

  group('BackupEncryptionService.isBackupEncrypted', () {
    test('returns true for data without a valid header (fail-safe)', () {
      // A short buffer can't contain a BackupFileHeader; the safer answer
      // is "assume encrypted" so unencrypted code paths never silently
      // run on suspect data.
      final junk = Uint8List.fromList(List.filled(4, 0));
      expect(service.isBackupEncrypted(junk), isTrue);
    });
  });
}
