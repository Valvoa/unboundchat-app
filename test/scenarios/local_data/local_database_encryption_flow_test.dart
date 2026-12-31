// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/app_directories.dart';

import '../../helpers/test_data_builders.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'SQLCipher migration encrypts disk bytes and exports portable plaintext',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'sqlcipher-round-trip-',
      );
      addTearDown(() => tempDir.delete(recursive: true));
      final source = File('${tempDir.path}/chatapp.sqlite');
      final snapshot = File('${tempDir.path}/snapshot.sqlite');
      final encryptedSnapshot = File(
        '${tempDir.path}/encrypted-snapshot.sqlite',
      );
      final plaintext = sqlite.sqlite3.open(source.path);
      plaintext.execute('CREATE TABLE messages (body TEXT NOT NULL)');
      plaintext.execute("INSERT INTO messages VALUES ('private message')");
      plaintext.execute('PRAGMA user_version = 40');
      plaintext.close();

      final keys = _MemoryKeyStore();
      final manager = DatabaseEncryptionManager(
        keyStore: keys,
        driver: const SqlCipherDatabaseDriver(),
        random: Random(11),
      );
      final key = await manager.prepare(
        source,
        const LocalDataIdentity.guest(),
      );

      final header = String.fromCharCodes(
        await source.openRead(0, 'SQLite format 3\u0000'.length).first,
      );
      expect(header, isNot('SQLite format 3\u0000'));

      final encrypted = sqlite.sqlite3.open(
        source.path,
        mode: sqlite.OpenMode.readOnly,
      );
      unlockSqlCipherDatabase(encrypted, key);
      expect(
        encrypted.select('SELECT body FROM messages').single['body'],
        'private message',
      );
      encrypted.close();

      await manager.createPortableSnapshot(
        source,
        snapshot,
        const LocalDataIdentity.guest(),
      );
      final portable = sqlite.sqlite3.open(
        snapshot.path,
        mode: sqlite.OpenMode.readOnly,
      );
      expect(
        portable.select('SELECT body FROM messages').single['body'],
        'private message',
      );
      portable.close();
      expect(
        String.fromCharCodes(
          await snapshot.openRead(0, 'SQLite format 3\u0000'.length).first,
        ),
        'SQLite format 3\u0000',
      );
      await manager.createEncryptedSnapshot(
        source,
        encryptedSnapshot,
        const LocalDataIdentity.guest(),
      );
      expect(
        String.fromCharCodes(
          await encryptedSnapshot
              .openRead(0, 'SQLite format 3\u0000'.length)
              .first,
        ),
        isNot('SQLite format 3\u0000'),
      );
      final encryptedRecovery = sqlite.sqlite3.open(
        encryptedSnapshot.path,
        mode: sqlite.OpenMode.readOnly,
      );
      unlockSqlCipherDatabase(encryptedRecovery, key);
      expect(
        encryptedRecovery.select('SELECT body FROM messages').single['body'],
        'private message',
      );
      encryptedRecovery.close();
      final encryptedFingerprint = await sha256.bind(source.openRead()).first;
      await keys.delete(const LocalDataIdentity.guest());
      await expectLater(
        manager.prepare(source, const LocalDataIdentity.guest()),
        throwsA(isA<DatabaseEncryptionException>()),
      );
      expect(
        (await sha256.bind(source.openRead()).first).toString(),
        encryptedFingerprint.toString(),
      );
    },
    // Under a second of work, but its durable SQLite writes wait for the disk:
    // a merge-gate host was measured standing almost still for 33 seconds
    // here, and a scenario file is never retried.
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'managed database backup restore remains encrypted end to end',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'sqlcipher-managed-database-',
      );
      final previousPathProvider = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _TestPathProvider(tempDir.path);
      AppDirectories.clearCache();
      FlutterSecureStorage.setMockInitialValues({});
      final bodyJoined = Completer<void>();
      final ownedDatabases = <AppDatabase>[];
      addTearDown(() async {
        // A test timeout does not cancel its async body or native operations.
        // Join that body before closing owners or removing their fixture root.
        await bodyJoined.future;
        Object? closeError;
        StackTrace? closeStack;
        for (final database in ownedDatabases) {
          try {
            await database.close();
          } on Object catch (error, stack) {
            closeError ??= error;
            closeStack ??= stack;
          }
        }
        AppDirectories.clearCache();
        PathProviderPlatform.instance = previousPathProvider;
        if (closeError == null &&
            !AppDatabase.hasRestoreNativeCloseDebtWithinForTesting(tempDir) &&
            await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
        if (closeError != null) {
          Error.throwWithStackTrace(closeError, closeStack!);
        }
      });
      try {
        final identity = LocalDataIdentity.authenticated('sqlcipher-user');
        final databaseFile = await AppDatabase.getDatabaseFile(
          identity: identity,
        );
        final portableBackup = File('${tempDir.path}/portable-backup.sqlite');
        final encryptedRecovery = File(
          '${tempDir.path}/encrypted-recovery.sqlite',
        );
        final database = AppDatabase(identity: identity);
        ownedDatabases.add(database);
        await insertTestConversation(database, title: 'restore me');
        await database.createAtRestRecoverySnapshot(encryptedRecovery);
        expect(
          String.fromCharCodes(
            await encryptedRecovery
                .openRead(0, 'SQLite format 3\u0000'.length)
                .first,
          ),
          isNot('SQLite format 3\u0000'),
        );
        final recoveryTitles = await AppDatabase.inspectFileReadOnly(
          encryptedRecovery,
          (snapshot) async =>
              (await snapshot.select(snapshot.conversations).get())
                  .map((row) => row.title)
                  .toList(),
          encryptedIdentity: identity,
        );
        expect(recoveryTitles, ['restore me']);
        await database.createConsistentSnapshot(portableBackup);
        await insertTestConversation(database, title: 'discard me');
        String? preparedFingerprint;

        await database.closeAndReplace(
          portableBackup,
          onPreparedCandidate: (fingerprint) async {
            preparedFingerprint = fingerprint;
          },
        );
        ownedDatabases.remove(database);
        final publishedFingerprint = await sha256
            .bind(databaseFile.openRead())
            .first;
        expect(preparedFingerprint, publishedFingerprint.toString());
        expect(
          String.fromCharCodes(
            await databaseFile
                .openRead(0, 'SQLite format 3\u0000'.length)
                .first,
          ),
          isNot('SQLite format 3\u0000'),
        );
        expect(
          String.fromCharCodes(
            await portableBackup
                .openRead(0, 'SQLite format 3\u0000'.length)
                .first,
          ),
          'SQLite format 3\u0000',
        );

        expect(await AppDatabase.finalizeInProcessInstalledRestores(), isTrue);
        final reopened = AppDatabase(identity: identity);
        ownedDatabases.add(reopened);
        final conversations = await reopened
            .select(reopened.conversations)
            .get();
        expect(conversations.map((row) => row.title), ['restore me']);
        await reopened.close();
        ownedDatabases.remove(reopened);
        final reopenedFingerprint = await sha256
            .bind(databaseFile.openRead())
            .first;
        expect(reopenedFingerprint.toString(), preparedFingerprint);
      } finally {
        bodyJoined.complete();
      }
    },
  );

  test(
    'authenticated startup encrypts a quarantined plaintext Guest database',
    () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'sqlcipher-guest-migration-',
      );
      final previousPathProvider = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _TestPathProvider(tempDir.path);
      AppDirectories.clearCache();
      FlutterSecureStorage.setMockInitialValues({});
      addTearDown(() async {
        AppDirectories.clearCache();
        PathProviderPlatform.instance = previousPathProvider;
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final guest = AppDatabase.unencryptedForTesting();
      await insertTestConversation(guest, title: 'quarantined Guest');
      await guest.close();
      final guestFile = await AppDatabase.getDatabaseFile();
      expect(
        String.fromCharCodes(
          await guestFile.openRead(0, 'SQLite format 3\u0000'.length).first,
        ),
        'SQLite format 3\u0000',
      );

      final account = AppDatabase(
        identity: LocalDataIdentity.authenticated('active-account'),
      );
      await account.customSelect('SELECT 1').getSingle();
      await account.close();

      expect(
        String.fromCharCodes(
          await guestFile.openRead(0, 'SQLite format 3\u0000'.length).first,
        ),
        isNot('SQLite format 3\u0000'),
      );
      final guestKey = await DatabaseEncryptionManager.instance.readKey(
        const LocalDataIdentity.guest(),
      );
      expect(guestKey, isNotNull);
      final encryptedGuest = sqlite.sqlite3.open(
        guestFile.path,
        mode: sqlite.OpenMode.readOnly,
      );
      unlockSqlCipherDatabase(encryptedGuest, guestKey!);
      expect(
        encryptedGuest
            .select('SELECT title FROM conversations')
            .single['title'],
        'quarantined Guest',
      );
      encryptedGuest.close();
    },
  );
}

final class _TestPathProvider extends PathProviderPlatform {
  _TestPathProvider(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;

  @override
  Future<String?> getTemporaryPath() async => root;
}

final class _MemoryKeyStore implements DatabaseEncryptionKeyStore {
  final _values = <LocalDataIdentity, String>{};

  @override
  Future<void> delete(LocalDataIdentity identity) async {
    _values.remove(identity);
  }

  @override
  Future<String?> read(LocalDataIdentity identity) async => _values[identity];

  @override
  Future<void> write(LocalDataIdentity identity, String keyHex) async {
    _values[identity] = keyHex;
  }
}
