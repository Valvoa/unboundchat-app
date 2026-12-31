// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/message_portability.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/database/database_work_isolate.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

import '../../../helpers/test_data_builders.dart';

class _TestPathProvider extends PathProviderPlatform {
  _TestPathProvider(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;

  @override
  Future<String?> getTemporaryPath() async => root;
}

Future<void> _createDatabase(File file, {required String title}) async {
  await file.parent.create(recursive: true);
  final database = AppDatabase.forTesting(NativeDatabase(file));
  try {
    await insertTestConversation(database, title: title);
  } finally {
    await database.close();
  }
}

class _RestoreFixtureOwner {
  final _databases = <AppDatabase>[];
  Future<void>? _bodyJoined;

  AppDatabase own(AppDatabase database) {
    _databases.add(database);
    return database;
  }

  Future<void> run(Future<void> Function() body) {
    final work = Future<void>.sync(body);
    // The test runner observes the original error. Teardown observes the same
    // body's settlement even if its original 30-second limit already expired.
    _bodyJoined = work.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {},
    );
    return work;
  }

  Future<void> close(AppDatabase database) async {
    await database.close();
    _databases.remove(database);
  }

  Future<void> dispose() async {
    await _bodyJoined;
    Object? firstError;
    StackTrace? firstStack;
    for (final database in _databases.toList()) {
      try {
        await close(database);
      } on Object catch (error, stack) {
        firstError ??= error;
        firstStack ??= stack;
      }
    }
    if (firstError != null) Error.throwWithStackTrace(firstError, firstStack!);
  }
}

int _databaseWorkInvocations = 0;

Future<R> _countingInlineDatabaseWorkRunner<R>(
  FutureOr<R> Function() computation,
) async {
  _databaseWorkInvocations++;
  return computation();
}

Future<void> _writeInstalledRestoreJournal(File file) async {
  const payload = '1|1|installed';
  await File('${file.path}.restore-journal.1').writeAsString(
    jsonEncode({
      'version': 1,
      'sequence': 1,
      'phase': 'installed',
      'integrity': sha256.convert(utf8.encode(payload)).toString(),
    }),
    flush: true,
  );
}

Future<void> _createMinimalRestoreCandidate(
  File file, {
  int schemaVersion = 4,
  bool brokenRelationships = false,
  bool missingMessagesTable = false,
  bool orphanIndexPage = false,
}) async {
  await file.parent.create(recursive: true);
  final database = sqlite.sqlite3.open(file.path);
  try {
    database.execute('CREATE TABLE conversations (id INTEGER PRIMARY KEY)');
    if (!missingMessagesTable) {
      database.execute(
        'CREATE TABLE messages ('
        'id INTEGER PRIMARY KEY, '
        'conversation_id INTEGER NOT NULL '
        'REFERENCES conversations(id))',
      );
      if (orphanIndexPage) {
        database.execute(
          'CREATE INDEX messages_conversation_idx '
          'ON messages(conversation_id)',
        );
        database.execute('INSERT INTO conversations (id) VALUES (1)');
        database.execute(
          'INSERT INTO messages (id, conversation_id) VALUES (1, 1)',
        );
        database.execute('PRAGMA writable_schema = ON');
        database.execute(
          "DELETE FROM sqlite_schema WHERE name = 'messages_conversation_idx'",
        );
        database.execute('PRAGMA writable_schema = OFF');
      } else if (brokenRelationships) {
        database.execute(
          'INSERT INTO messages (id, conversation_id) VALUES (1, 999)',
        );
      }
    }
    database.execute('PRAGMA user_version = $schemaVersion');
  } finally {
    database.close();
  }
}

Future<void> _expectValidationAccepted(
  File candidate, {
  bool requireCurrentSchema = false,
}) async {
  final invocationsBefore = _databaseWorkInvocations;
  await AppDatabase.validateRestoreCandidate(
    candidate,
    requireCurrentSchema: requireCurrentSchema,
  );
  expect(_databaseWorkInvocations, invocationsBefore + 1);
}

Future<void> _expectValidationFailure(
  File candidate,
  String message, {
  bool requireCurrentSchema = false,
  bool expectOffload = true,
}) async {
  final invocationsBefore = _databaseWorkInvocations;
  await expectLater(
    AppDatabase.validateRestoreCandidate(
      candidate,
      requireCurrentSchema: requireCurrentSchema,
    ),
    throwsA(
      isA<DatabaseRestoreException>()
          .having((error) => error.message, 'message', equals(message))
          .having(
            (error) => error.recoveryState,
            'recoveryState',
            DatabaseRestoreRecoveryState.previousDatabaseAvailable,
          ),
    ),
  );
  expect(_databaseWorkInvocations, invocationsBefore + (expectOffload ? 1 : 0));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late PathProviderPlatform previousPathProvider;
  late _RestoreFixtureOwner fixtureOwner;

  setUp(() async {
    fixtureOwner = _RestoreFixtureOwner();
    AppDatabase.invalidateRestoreNativeCloseProofForTesting = null;
    resetDatabaseWorkRunnerForTesting();
    _databaseWorkInvocations = 0;
    root = await Directory.systemTemp.createTemp('unbound-restore-test-');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPathProvider(root.path);
    AppDirectories.clearCache();
  });

  tearDown(() async {
    var joined = false;
    try {
      await fixtureOwner.dispose();
      joined = true;
    } finally {
      AppDatabase.invalidateRestoreNativeCloseProofForTesting = null;
      resetDatabaseWorkRunnerForTesting();
      AppDirectories.clearCache();
      PathProviderPlatform.instance = previousPathProvider;
      if (joined &&
          !AppDatabase.hasRestoreNativeCloseDebtWithinForTesting(root) &&
          await root.exists()) {
        await root.delete(recursive: true);
      }
    }
  });

  test(
    'fresh creation failure rolls back schema and seeds',
    () => fixtureOwner.run(() async {
      final file = File(p.join(root.path, 'creation-rollback.sqlite'));
      final obstruction = AppDatabase.customIndexNamesForTesting.last;
      final native = sqlite.sqlite3.open(file.path);
      try {
        native.execute('CREATE TABLE "$obstruction" (sentinel INTEGER)');
        native.execute('INSERT INTO "$obstruction" VALUES (73)');
      } finally {
        native.close();
      }
      final database = fixtureOwner.own(
        AppDatabase.forTesting(NativeDatabase(file)),
      );
      await expectLater(
        database.customSelect('SELECT 1').get(),
        throwsA(isA<sqlite.SqliteException>()),
      );
      await fixtureOwner.close(database);
      final readback = sqlite.sqlite3.open(file.path);
      try {
        expect(
          readback
              .select(
                "SELECT name FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%'",
              )
              .map((row) => row['name']),
          [obstruction],
        );
        expect(
          readback
              .select('SELECT sentinel FROM "$obstruction"')
              .single['sentinel'],
          73,
        );
        expect(
          readback.select('PRAGMA user_version').single['user_version'],
          0,
        );
      } finally {
        readback.close();
      }
    }),
  );

  test(
    'failed index reconvergence preserves previous indexes and data',
    () => fixtureOwner.run(() async {
      final file = File(p.join(root.path, 'index-rollback.sqlite'));
      await _createDatabase(file, title: 'preserved conversation');
      final database = fixtureOwner.own(
        AppDatabase.forTesting(NativeDatabase(file)),
      );
      final obstruction = AppDatabase.customIndexNamesForTesting.first;
      await database.customStatement('DROP INDEX "$obstruction"');
      await database.customStatement(
        'CREATE TABLE "$obstruction" (sentinel INTEGER)',
      );
      await database.customStatement('INSERT INTO "$obstruction" VALUES (73)');
      const indexSql =
          "SELECT name, sql FROM sqlite_schema WHERE type = 'index' ORDER BY name";
      final before = (await database.customSelect(indexSql).get())
          .map((row) => row.data)
          .toList();
      await expectLater(
        database.reconvergeCustomIndexesForTesting(),
        throwsA(isA<sqlite.SqliteException>()),
      );
      expect(
        (await database.customSelect(indexSql).get())
            .map((row) => row.data)
            .toList(),
        before,
      );
      expect(
        (await database.select(database.conversations).get()).single.title,
        'preserved conversation',
      );
      expect(
        (await database
                .customSelect('SELECT sentinel FROM "$obstruction"')
                .getSingle())
            .read<int>('sentinel'),
        73,
      );
      await database.customStatement('DROP TABLE "$obstruction"');
      await database.reconvergeCustomIndexesForTesting();
      final restoredNames = (await database.customSelect(indexSql).get())
          .map((row) => row.read<String>('name'))
          .toSet();
      expect(
        restoredNames.containsAll(AppDatabase.customIndexNamesForTesting),
        isTrue,
      );
    }),
  );

  for (final loseEditReceipt in [false, true]) {
    test(
      'lost ${loseEditReceipt ? 'edit' : 'preparation'} native close receipt retains and fences staged candidate',
      () => fixtureOwner.run(() async {
        final liveFile = await AppDatabase.getDatabaseFile();
        final candidate = File(p.join(root.path, 'lost-close-source.sqlite'));
        final sentinel = File(p.join(root.path, 'unrelated-sentinel'));
        await sentinel.writeAsString('unaffected');
        await _createDatabase(liveFile, title: 'original conversation');
        await _createDatabase(candidate, title: 'candidate conversation');
        final original = await liveFile.readAsBytes();
        var actualCloseReceipts = 0;
        AppDatabase.invalidateRestoreNativeCloseProofForTesting = () {
          actualCloseReceipts++;
          return actualCloseReceipts == (loseEditReceipt ? 2 : 1);
        };
        final database = fixtureOwner.own(
          AppDatabase.forTesting(NativeDatabase(liveFile)),
        );
        final unknown = isA<DatabaseRestoreException>().having(
          (error) => error.recoveryState,
          'recovery state',
          DatabaseRestoreRecoveryState.recoveryOutcomeUnknown,
        );
        await expectLater(
          database.closeAndReplace(
            candidate,
            editPreparedCandidate: loseEditReceipt
                ? (prepared) async {
                    await insertTestConversation(
                      prepared,
                      title: 'edited candidate',
                    );
                    // The original edit worker captured its adapter before this callback.
                    AppDatabase.invalidateRestoreNativeCloseProofForTesting =
                        null;
                  }
                : null,
          ),
          throwsA(unknown),
        );
        expect(actualCloseReceipts, loseEditReceipt ? 2 : 1);
        AppDatabase.invalidateRestoreNativeCloseProofForTesting = null;
        final staged = File('${liveFile.path}.restore-staged');
        expect(await staged.exists(), isTrue);
        final stagedBytes = await staged.readAsBytes();
        expect(await liveFile.readAsBytes(), original);
        expect(
          AppDatabase.hasRestoreNativeCloseDebtWithinForTesting(root),
          isTrue,
        );
        await expectLater(
          AppDatabase.reconcilePendingRestore(liveFile),
          throwsA(unknown),
        );
        await expectLater(
          AppDatabase.prepareRestoreCandidateForTesting(staged),
          throwsA(unknown),
        );
        await expectLater(
          database.closeAndReplace(candidate),
          throwsA(unknown),
        );
        expect(actualCloseReceipts, loseEditReceipt ? 2 : 1);
        expect(await staged.readAsBytes(), stagedBytes);
        expect(await liveFile.readAsBytes(), original);
        expect(await sentinel.readAsString(), 'unaffected');
        expect(
          await File('${liveFile.path}.restore-journal.0').exists(),
          isFalse,
        );
        expect(
          await File('${liveFile.path}.restore-journal.1').exists(),
          isFalse,
        );
      }),
    );
  }

  test('owned encrypted sanitizer atomically migrates 60 and refuses wrong key', () async {
    final identity = LocalDataIdentity.authenticated(
      '11111111-1111-4111-8111-111111111111',
    );
    final canonical = await AppDatabase.getDatabaseFile(identity: identity);
    await canonical.parent.create(recursive: true);
    final plaintext = File(p.join(root.path, 'old-portable.sqlite'));
    await _createDatabase(plaintext, title: 'portable history');
    final plain = sqlite.sqlite3.open(plaintext.path);
    try {
      plain.execute('PRAGMA user_version = 60');
      plain.execute(
        "UPDATE messages SET request_metadata = '{\"hermesTransferBinding\":{},\"other\":7}'",
      );
      // _createDatabase contains only a conversation; add one actual message.
      plain.execute(
        "INSERT INTO messages (conversation_id, role, status, content, request_metadata) "
        "VALUES (1, 'user', 'sent', 'kept', '{\"hermesTransferBinding\":{},\"other\":7}')",
      );
    } finally {
      plain.close();
    }
    const correct =
        '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
    const wrong =
        'fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210';
    const driver = SqlCipherDatabaseDriver();
    await driver.exportEncryptedCopy(plaintext, canonical, correct);
    var currentKey = correct;
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          channel,
          (call) async => call.method == 'read' ? currentKey : null,
        );
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
    final before = await AppDatabase.captureRestoreFileProof(canonical);
    await expectLater(
      AppDatabase.editClosedRestoreCandidate(
        canonical,
        identity,
        (db) async {
          await stripDeviceLocalMessageAuthority(db);
          await db.customStatement(
            "INSERT INTO app_data_migrations (migration_key, status, attempts) VALUES ('atomic-fixture', 'completed', 1)",
          );
        },
        requireClosedOwner: () {},
        afterActualPhase: (phase) {
          if (phase == 'beforeCommit') throw StateError('actual SQL rollback');
        },
      ),
      throwsStateError,
    );
    expect(
      (await AppDatabase.captureRestoreFileProof(canonical)).sameBytes(before),
      isTrue,
    );
    await AppDatabase.inspectFileReadOnly(canonical, (db) async {
      expect(
        (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
          'user_version',
        ),
        60,
      );
      expect(
        (await db
                .customSelect('SELECT request_metadata FROM messages')
                .getSingle())
            .read<String>('request_metadata'),
        contains('hermesTransferBinding'),
      );
      expect(
        await db
            .customSelect(
              "SELECT 1 FROM app_data_migrations WHERE migration_key = 'atomic-fixture'",
            )
            .getSingleOrNull(),
        isNull,
      );
    }, encryptedIdentity: identity);
    final phases = <String>[];
    await AppDatabase.editClosedRestoreCandidate(
      canonical,
      identity,
      (db) async {
        await stripDeviceLocalMessageAuthority(db);
        await db.customStatement(
          "INSERT INTO app_data_migrations (migration_key, status, attempts) VALUES ('atomic-fixture', 'completed', 1)",
        );
      },
      requireClosedOwner: () {},
      afterActualPhase: phases.add,
    );
    expect(phases, ['beforeCommit', 'committed', 'checkpointed', 'closed']);
    final joined = await AppDatabase.captureRestoreFileProof(canonical);
    expect(joined.wal, isNull);
    await AppDatabase.inspectFileReadOnly(canonical, (db) async {
      expect(
        (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
          'user_version',
        ),
        AppDatabase.currentSchemaVersion,
      );
      expect(
        await db.columnExists(
          'hermes_message_media',
          'original_transfer_authority',
        ),
        isFalse,
      );
      final message = await db
          .customSelect('SELECT content, request_metadata FROM messages')
          .getSingle();
      expect(message.read<String>('content'), 'kept');
      expect(message.read<String>('request_metadata'), '{"other":7}');
      expect(
        (await db
                .customSelect(
                  "SELECT status FROM app_data_migrations WHERE migration_key = 'atomic-fixture'",
                )
                .getSingle())
            .read<String>('status'),
        'completed',
      );
    }, encryptedIdentity: identity);
    currentKey = wrong;
    var editReached = false;
    await expectLater(
      AppDatabase.editClosedRestoreCandidate(canonical, identity, (db) async {
        editReached = true;
      }, requireClosedOwner: () {}),
      throwsA(isA<Object>()),
    );
    expect(editReached, isFalse);
    expect(
      (await AppDatabase.captureRestoreFileProof(canonical)).sameBytes(joined),
      isTrue,
    );
  });

  for (final crash in [
    'canonicalRemoved',
    'sidecarsRestored',
    'mainRestored',
  ]) {
    test(
      'exact original WAL resumes actual rollback interruption $crash',
      () async {
        const identity = LocalDataIdentity.guest();
        final canonical = await AppDatabase.getDatabaseFile(identity: identity);
        await canonical.parent.create(recursive: true);
        final source = File(p.join(root.path, 'original-wal.sqlite'));
        await _createDatabase(source, title: 'original');
        final native = sqlite.sqlite3.open(source.path);
        final rollback = File('${canonical.path}.restore-rollback');
        try {
          native.execute('PRAGMA journal_mode = WAL');
          native.execute(
            "UPDATE conversations SET title = 'original committed WAL'",
          );
          native.execute(
            "INSERT INTO messages (conversation_id, role, status, content, request_metadata) "
            "VALUES (1, 'user', 'sent', 'original content', '{\"hermesTransferBinding\":{\"original\":true}}')",
          );
          await source.copy(rollback.path);
          await File('${source.path}-wal').copy('${rollback.path}-wal');
        } finally {
          native.close();
        }
        await _createDatabase(canonical, title: 'portable candidate');
        await _writeInstalledRestoreJournal(canonical);
        final original = (await AppDatabase.inspectPreservedInstalledRestore(
          canonical,
          identity,
        ))!;
        expect(original.wal, isNotNull);
        final reached = <String>[];
        await expectLater(
          AppDatabase.rollbackOwnedInstalledRestore(
            canonical,
            identity,
            original,
            requireClosedOwner: () {},
            afterActualPhase: (phase) {
              reached.add(phase);
              if (phase == crash) {
                throw StateError('interrupted actual file phase');
              }
            },
          ),
          throwsStateError,
        );
        expect(reached.last, crash);
        await AppDatabase.rollbackOwnedInstalledRestore(
          canonical,
          identity,
          original,
          requireClosedOwner: () {},
        );
        expect(
          (await AppDatabase.captureRestoreFileProof(
            canonical,
          )).sameBytes(original),
          isTrue,
        );
        await AppDatabase.inspectFileReadOnly(canonical, (db) async {
          expect(
            (await db
                    .customSelect('SELECT title FROM conversations')
                    .getSingle())
                .read<String>('title'),
            'original committed WAL',
          );
          final message = await db
              .customSelect('SELECT content, request_metadata FROM messages')
              .getSingle();
          expect(message.read<String>('content'), 'original content');
          expect(
            message.read<String>('request_metadata'),
            contains('hermesTransferBinding'),
          );
        });
        expect(await rollback.exists(), isFalse);
        expect(
          await File('${canonical.path}.restore-journal.1').exists(),
          isFalse,
        );
      },
    );
  }

  test(
    'real native read transaction retains checkpoint debt until settlement',
    () async {
      const identity = LocalDataIdentity.guest();
      final file = await AppDatabase.getDatabaseFile(identity: identity);
      await _createDatabase(file, title: 'held actual reader');
      final setup = sqlite.sqlite3.open(file.path);
      try {
        setup.execute('PRAGMA journal_mode = WAL');
      } finally {
        setup.close();
      }
      sqlite.Database? reader;
      var committed = false;
      try {
        await expectLater(
          AppDatabase.editClosedRestoreCandidate(
            file,
            identity,
            (db) async {
              await db.customStatement(
                "INSERT INTO app_data_migrations (migration_key, status, attempts) VALUES ('held-reader-fixture', 'completed', 1)",
              );
            },
            requireClosedOwner: () {},
            afterActualPhase: (phase) {
              if (phase != 'committed') return;
              committed = true;
              reader = sqlite.sqlite3.open(
                file.path,
                mode: sqlite.OpenMode.readOnly,
              );
              reader!.execute('BEGIN');
              expect(
                reader!
                    .select(
                      "SELECT status FROM app_data_migrations WHERE migration_key = 'held-reader-fixture'",
                    )
                    .single['status'],
                'completed',
              );
            },
          ),
          throwsStateError,
        );
        expect(committed, isTrue);
        expect(await File('${file.path}-wal').exists(), isTrue);
      } finally {
        reader?.close();
      }
      final phases = <String>[];
      await AppDatabase.editClosedRestoreCandidate(
        file,
        identity,
        (db) async {
          expect(
            (await db
                    .customSelect(
                      "SELECT status FROM app_data_migrations WHERE migration_key = 'held-reader-fixture'",
                    )
                    .getSingle())
                .read<String>('status'),
            'completed',
          );
        },
        requireClosedOwner: () {},
        afterActualPhase: phases.add,
      );
      expect(phases, ['beforeCommit', 'committed', 'checkpointed', 'closed']);
      expect(await File('${file.path}-wal').exists(), isFalse);
    },
  );

  test(
    'owned edit refuses missing closed owner before touching real file',
    () async {
      const identity = LocalDataIdentity.guest();
      final file = await AppDatabase.getDatabaseFile(identity: identity);
      await _createDatabase(file, title: 'owner guarded');
      final before = await AppDatabase.captureRestoreFileProof(file);
      var reached = false;
      await expectLater(
        AppDatabase.editClosedRestoreCandidate(file, identity, (db) async {
          reached = true;
        }, requireClosedOwner: () => throw StateError('owner retired')),
        throwsStateError,
      );
      expect(reached, isFalse);
      expect(
        (await AppDatabase.captureRestoreFileProof(file)).sameBytes(before),
        isTrue,
      );
    },
  );

  test(
    'restore validation routes through the seam and preserves every outcome',
    () async {
      databaseWorkRunnerForTesting = _countingInlineDatabaseWorkRunner;

      final intact = File(p.join(root.path, 'intact.sqlite'));
      await _createDatabase(intact, title: 'intact conversation');
      // Structural assertion: the counter proves wiring through the seam, not
      // UI smoothness. The isolate event-loop test owns that separate claim.
      await _expectValidationAccepted(intact);

      final empty = File(p.join(root.path, 'empty.sqlite'));
      await empty.writeAsBytes(const []);
      await _expectValidationFailure(
        empty,
        'The backup does not contain a database',
        expectOffload: false,
      );

      final invalid = File(p.join(root.path, 'invalid.sqlite'));
      await invalid.writeAsBytes(List<int>.generate(64, (index) => index));
      await _expectValidationFailure(invalid, 'The backup database is invalid');

      final corrupt = File(p.join(root.path, 'corrupt.sqlite'));
      await _createMinimalRestoreCandidate(corrupt, orphanIndexPage: true);
      await _expectValidationFailure(
        corrupt,
        'The backup database failed its integrity check',
      );

      final brokenRelationships = File(
        p.join(root.path, 'broken-relationships.sqlite'),
      );
      await _createMinimalRestoreCandidate(
        brokenRelationships,
        brokenRelationships: true,
      );
      await _expectValidationFailure(
        brokenRelationships,
        'The backup database contains broken relationships',
      );

      final futureSchema = File(p.join(root.path, 'future-schema.sqlite'));
      await _createMinimalRestoreCandidate(
        futureSchema,
        schemaVersion: AppDatabase.currentSchemaVersion + 1,
      );
      await _expectValidationFailure(
        futureSchema,
        'The backup database schema is not supported',
      );

      final missingTable = File(p.join(root.path, 'missing-table.sqlite'));
      await _createMinimalRestoreCandidate(
        missingTable,
        missingMessagesTable: true,
      );
      await _expectValidationFailure(
        missingTable,
        'The backup does not contain an UnboundChat database',
      );

      final olderSchema = File(p.join(root.path, 'older-schema.sqlite'));
      await _createMinimalRestoreCandidate(olderSchema);
      await _expectValidationFailure(
        olderSchema,
        'The backup database schema is not supported',
        requireCurrentSchema: true,
      );
    },
  );

  test(
    'rejects truncated input before closing or replacing the live database',
    () async {
      final liveFile = await AppDatabase.getDatabaseFile();
      await _createDatabase(liveFile, title: 'live conversation');
      final database = AppDatabase.forTesting(NativeDatabase(liveFile));
      addTearDown(database.close);
      expect(
        (await database.select(database.conversations).get()).single.title,
        'live conversation',
      );

      final invalid = File(p.join(root.path, 'truncated.sqlite'));
      await invalid.writeAsBytes(List<int>.generate(64, (i) => i));

      await expectLater(
        database.closeAndReplace(invalid),
        throwsA(isA<DatabaseRestoreException>()),
      );
      final rows = await database.select(database.conversations).get();
      expect(rows.single.title, 'live conversation');
      expect(await liveFile.readAsBytes(), isNotEmpty);
    },
  );

  test(
    'read-only snapshot failure preserves an existing validated destination',
    () async {
      final source = File(p.join(root.path, 'invalid-source.sqlite'));
      await source.writeAsBytes(List<int>.generate(64, (index) => index));
      final destination = File(p.join(root.path, 'existing-snapshot.sqlite'));
      await _createDatabase(destination, title: 'retained snapshot');
      final bytesBefore = await destination.readAsBytes();

      await expectLater(
        AppDatabase.createReadOnlyConsistentSnapshot(source, destination),
        throwsA(anything),
      );

      expect(await destination.readAsBytes(), bytesBefore);
      await AppDatabase.validateRestoreCandidate(destination);
    },
  );

  test(
    'plaintext snapshot preserves user data and routes the copy through the seam',
    () async {
      databaseWorkRunnerForTesting = _countingInlineDatabaseWorkRunner;
      final source = File(p.join(root.path, 'plaintext-source.sqlite'));
      final destination = File(
        p.join(root.path, 'plaintext-destination.sqlite'),
      );
      await _createDatabase(source, title: 'plaintext snapshot conversation');
      final invocationsBefore = _databaseWorkInvocations;

      await AppDatabase.createReadOnlyConsistentSnapshot(source, destination);

      expect(_databaseWorkInvocations, invocationsBefore + 2);
      const sqliteHeader = 'SQLite format 3\u0000';
      expect(
        (await destination.readAsBytes()).sublist(0, sqliteHeader.length),
        utf8.encode(sqliteHeader),
      );
      final snapshot = sqlite.sqlite3.open(
        destination.path,
        mode: sqlite.OpenMode.readOnly,
      );
      try {
        expect(snapshot.select('PRAGMA quick_check').single.columnAt(0), 'ok');
        final rows = snapshot.select(
          'SELECT title FROM conversations WHERE is_deleted = 0',
        );
        expect(rows, hasLength(1));
        expect(rows.single.columnAt(0), 'plaintext snapshot conversation');
      } finally {
        snapshot.close();
      }
    },
  );

  test('v45 Hermes data survives snapshot and restore', () async {
    final source = File(p.join(root.path, 'hermes-source.sqlite'));
    final candidate = File(p.join(root.path, 'hermes-backup.sqlite'));
    final liveFile = await AppDatabase.getDatabaseFile();
    final attemptAt = DateTime.utc(2026, 9, 6, 12);
    final retryAt = attemptAt.add(const Duration(minutes: 2));
    final sourceDb = AppDatabase.forTesting(NativeDatabase(source));
    final repository = DriftHermesMessengerRepository(
      sourceDb,
      now: () => attemptAt,
      clientMessageIdGenerator: () => 'backup-client-id',
    );
    final conversation = await repository.bindChannel(
      gatewayId: 'backup-gateway',
      localDeviceId: 'backup-device',
      channelId: 'backup-channel',
      displayName: 'Backup helper',
    );
    await repository.applyTopologySnapshot(
      const HermesTopologySnapshot(
        localDeviceId: 'backup-device',
        gateways: [
          HermesTopologyGateway(
            gatewayId: 'backup-gateway',
            channels: [
              HermesTopologyChannel(
                channelId: 'backup-channel',
                displayName: 'Backup helper',
                archived: false,
              ),
            ],
          ),
        ],
      ),
    );
    final queued = await repository.queueText(
      conversationId: conversation.conversationId,
      text: 'preserve exact Hermes retry state',
    );
    final fence = (await repository.claimEligibleOutboxAttempts(
      'backup-gateway',
    )).attempts.single;
    await repository.finishOutboxAttempt(
      fence,
      HermesOutboxOutcome.temporary(
        reasonCode: HermesOutboxReasonCode.networkUnavailable,
        retryAt: retryAt,
      ),
    );
    await sourceDb.close();
    await AppDatabase.createReadOnlyConsistentSnapshot(source, candidate);
    await _createDatabase(liveFile, title: 'replace me');

    final liveDb = AppDatabase.forTesting(NativeDatabase(liveFile));
    expect(await liveDb.closeAndReplace(candidate), isTrue);
    final restored = AppDatabase.forTesting(NativeDatabase(liveFile));
    addTearDown(restored.close);

    final gateway = await restored
        .select(restored.hermesGatewayAccounts)
        .getSingle();
    final channel = await restored
        .select(restored.hermesChannelBindings)
        .getSingle();
    final message = await (restored.select(
      restored.messages,
    )..where((table) => table.id.equals(queued.localMessageId))).getSingle();
    final messageBinding = await restored
        .select(restored.hermesMessageBindings)
        .getSingle();
    final outbox = await restored
        .select(restored.hermesOutboxItems)
        .getSingle();
    expect(
      (gateway.gatewayId, gateway.localDeviceId),
      ('backup-gateway', 'backup-device'),
    );
    expect(gateway.availability, HermesGatewayAvailability.available);
    expect(
      (channel.channelId, channel.conversationId),
      ('backup-channel', conversation.conversationId),
    );
    expect(channel.availability, HermesChannelAvailability.available);
    expect(
      (message.id, message.content, message.status),
      (
        queued.localMessageId,
        'preserve exact Hermes retry state',
        MessageStatus.sending,
      ),
    );
    expect(
      (messageBinding.localMessageId, messageBinding.clientMessageId),
      (queued.localMessageId, queued.clientMessageId),
    );
    expect(outbox.messageBindingId, messageBinding.id);
    expect(outbox.state, HermesOutboxState.backoff);
    expect(outbox.attemptFence, fence.attemptFence);
    expect(outbox.retryCount, 1);
    expect(outbox.firstAttemptAt?.toUtc(), attemptAt);
    expect(outbox.lastAttemptAt?.toUtc(), attemptAt);
    expect(outbox.nextAttemptAt?.toUtc(), retryAt);
    expect(outbox.reasonCode, HermesOutboxReasonCode.networkUnavailable);
    await AppDatabase.finalizeInProcessInstalledRestores();
  });

  // What SQLCipher answers to PRAGMA quick_check, word for word.
  for (final (cause, damaged, findings) in [
    (
      'a damaged page',
      true,
      '*** in database main ***\n'
          'Tree 3 page 61: btreeInitPage() returns error code 11\n'
          'Tree 3 page 221: unable to get the page. error code=1',
    ),
    (
      'a wrong index',
      true,
      'row 7 missing from index idx_messages_conversation',
    ),
    (
      'a page the disk failed to read',
      false,
      '*** in database main ***\n'
          'Tree 2 page 281: unable to get the page. error code=8458\n'
          'Tree 2 page 278: unable to get the page. error code=1',
    ),
    (
      'a read error among damaged pages',
      false,
      'Tree 2 page 60: btreeInitPage() returns error code 11\n'
          'Tree 2 page 59: unable to get the page. error code=266',
    ),
    (
      'a refusal of unknown cause',
      false,
      'Tree 2 page 59: unable to get the page. error code=1',
    ),
  ]) {
    test('a check that reports $cause '
        '${damaged ? 'proves' : 'does not prove'} the loss', () {
      expect(quickCheckProvesDamage(findings), damaged);
    });
  }

  test('failed plaintext snapshot copy removes its staging file', () async {
    databaseWorkRunnerForTesting = _countingInlineDatabaseWorkRunner;
    final source = File(p.join(root.path, 'invalid-plaintext-source.sqlite'));
    final destination = File(p.join(root.path, 'failed-snapshot.sqlite'));
    await source.writeAsBytes(List<int>.generate(64, (index) => index));
    final invocationsBefore = _databaseWorkInvocations;

    await expectLater(
      AppDatabase.createReadOnlyConsistentSnapshot(source, destination),
      throwsA(anything),
    );

    expect(_databaseWorkInvocations, invocationsBefore + 1);
    final stagingPrefix = '${p.basename(destination.path)}.snapshot-staging-';
    final stagingFiles = await destination.parent
        .list()
        .where((entity) => p.basename(entity.path).startsWith(stagingPrefix))
        .toList();
    expect(stagingFiles, isEmpty);
  });

  test('rejects a database created by a newer schema version', () async {
    final candidate = File(p.join(root.path, 'future.sqlite'));
    await _createDatabase(candidate, title: 'future conversation');
    final futureDatabase = AppDatabase.forTesting(
      NativeDatabase(candidate, enableMigrations: false),
    );
    await futureDatabase.customStatement(
      'PRAGMA user_version = ${AppDatabase.currentSchemaVersion + 1}',
    );
    await futureDatabase.close();

    await expectLater(
      AppDatabase.validateRestoreCandidate(candidate),
      throwsA(
        isA<DatabaseRestoreException>().having(
          (error) => error.message,
          'message',
          contains('schema is not supported'),
        ),
      ),
    );
  });

  test(
    'accepts a pre-v5 UnboundChat candidate without system prompts',
    () async {
      final candidate = File(p.join(root.path, 'v4-candidate.sqlite'));
      final legacyDatabase = AppDatabase.forTesting(
        NativeDatabase(candidate, enableMigrations: false),
      );
      await legacyDatabase.customStatement(
        'CREATE TABLE conversations (id INTEGER PRIMARY KEY)',
      );
      await legacyDatabase.customStatement(
        'CREATE TABLE messages ('
        'id INTEGER PRIMARY KEY, '
        'conversation_id INTEGER NOT NULL '
        'REFERENCES conversations(id))',
      );
      await legacyDatabase.customStatement('PRAGMA user_version = 4');
      await legacyDatabase.close();

      await AppDatabase.validateRestoreCandidate(candidate);
    },
  );

  test(
    'rejects a current-version file with an incomplete application schema',
    () async {
      final liveFile = await AppDatabase.getDatabaseFile();
      await _createDatabase(liveFile, title: 'live conversation');
      final liveDatabase = AppDatabase.forTesting(NativeDatabase(liveFile));
      addTearDown(liveDatabase.close);

      final candidate = File(p.join(root.path, 'incomplete.sqlite'));
      await _createDatabase(candidate, title: 'incomplete conversation');
      final incompleteDatabase = AppDatabase.forTesting(
        NativeDatabase(candidate, enableMigrations: false),
      );
      await incompleteDatabase.customStatement(
        'ALTER TABLE conversations DROP COLUMN emoji',
      );
      await incompleteDatabase.close();

      await expectLater(
        liveDatabase.closeAndReplace(candidate),
        throwsA(
          isA<DatabaseRestoreException>().having(
            (error) => error.message,
            'message',
            contains('could not be upgraded safely'),
          ),
        ),
      );

      final rows = await liveDatabase.select(liveDatabase.conversations).get();
      expect(rows.single.title, 'live conversation');
    },
  );

  test('rejects a current-version file with a missing foreign key', () async {
    final liveFile = await AppDatabase.getDatabaseFile();
    await _createDatabase(liveFile, title: 'live conversation');
    final liveDatabase = AppDatabase.forTesting(NativeDatabase(liveFile));
    addTearDown(liveDatabase.close);

    final candidate = File(p.join(root.path, 'missing-foreign-key.sqlite'));
    await _createDatabase(candidate, title: 'candidate conversation');
    final alteredDatabase = AppDatabase.forTesting(
      NativeDatabase(candidate, enableMigrations: false),
    );
    await alteredDatabase.customStatement('PRAGMA writable_schema = ON');
    await alteredDatabase.customStatement(
      "UPDATE sqlite_master "
      "SET sql = replace(sql, 'REFERENCES conversations (id)', '') "
      "WHERE type = 'table' AND name = 'messages'",
    );
    await alteredDatabase.customStatement('PRAGMA writable_schema = OFF');
    await alteredDatabase.close();

    await expectLater(
      liveDatabase.closeAndReplace(candidate),
      throwsA(
        isA<DatabaseRestoreException>().having(
          (error) => error.message,
          'message',
          contains('could not be upgraded safely'),
        ),
      ),
    );

    final rows = await liveDatabase.select(liveDatabase.conversations).get();
    expect(rows.single.title, 'live conversation');
  });

  test('heals a current-version file with a missing custom index', () async {
    // Contract change with the installer-side reconvergence: a missing
    // CUSTOM index is historical drift, not corruption evidence —
    // long-lived databases and old backups can lack them.
    // Structural damage is still rejected by the version, table, column
    // and foreign-key checks; custom indexes are rebuilt loss-free.
    final liveFile = await AppDatabase.getDatabaseFile();
    await _createDatabase(liveFile, title: 'live conversation');
    final liveDatabase = AppDatabase.forTesting(NativeDatabase(liveFile));

    final candidate = File(p.join(root.path, 'missing-index.sqlite'));
    await _createDatabase(candidate, title: 'candidate conversation');
    final alteredDatabase = AppDatabase.forTesting(
      NativeDatabase(candidate, enableMigrations: false),
    );
    await alteredDatabase.customStatement(
      'DROP INDEX conversations_sync_id_unique',
    );
    await alteredDatabase.close();

    expect(await liveDatabase.closeAndReplace(candidate), isTrue);
    expect(await AppDatabase.finalizeInProcessInstalledRestores(), isTrue);

    final restored = AppDatabase.forTesting(NativeDatabase(liveFile));
    addTearDown(restored.close);
    final indexRows = await restored
        .customSelect(
          "SELECT name FROM sqlite_schema WHERE type = 'index' "
          "AND name = 'conversations_sync_id_unique'",
        )
        .get();
    expect(indexRows, hasLength(1));
    final rows = await restored.select(restored.conversations).get();
    expect(rows.single.title, 'candidate conversation');
  });

  test('restores the live file when installation fails after close', () async {
    final liveFile = await AppDatabase.getDatabaseFile();
    final candidate = File(p.join(root.path, 'candidate.sqlite'));
    await _createDatabase(liveFile, title: 'live conversation');
    await _createDatabase(candidate, title: 'restored conversation');

    final liveDatabase = AppDatabase.forTesting(
      NativeDatabase(liveFile),
      beforeRestoreInstall: () =>
          throw const FileSystemException('simulated install failure'),
    );

    await expectLater(
      liveDatabase.closeAndReplace(candidate),
      throwsA(
        isA<DatabaseRestoreException>().having(
          (error) => error.message,
          'message',
          contains('could not be installed safely'),
        ),
      ),
    );

    expect(await candidate.exists(), isTrue);
    final restoredLive = AppDatabase.forTesting(NativeDatabase(liveFile));
    addTearDown(restoredLive.close);
    final rows = await restoredLive.select(restoredLive.conversations).get();
    expect(rows.single.title, 'live conversation');
  });

  test('marks rollback failure as unsafe for sync resumption', () async {
    final liveFile = await AppDatabase.getDatabaseFile();
    final candidate = File(p.join(root.path, 'candidate.sqlite'));
    await _createDatabase(liveFile, title: 'live conversation');
    await _createDatabase(candidate, title: 'restored conversation');

    final liveDatabase = AppDatabase.forTesting(
      NativeDatabase(liveFile),
      beforeRestoreInstall: () =>
          throw const FileSystemException('simulated install failure'),
      beforeRestoreRollback: () =>
          throw const FileSystemException('simulated rollback failure'),
    );

    await expectLater(
      liveDatabase.closeAndReplace(candidate),
      throwsA(
        isA<DatabaseRestoreException>()
            .having(
              (error) => error.recoveryState,
              'recoveryState',
              DatabaseRestoreRecoveryState.recoveryOutcomeUnknown,
            )
            .having(
              (error) => error.canResumePreviousDatabase,
              'canResumePreviousDatabase',
              isFalse,
            )
            .having(
              (error) => error.fields['rollbackFailureStage']?.encoded,
              'rollbackFailureStage',
              'before_restore_rollback',
            )
            .having(
              (error) => error.fields['rollbackFailureType']?.encoded,
              'rollbackFailureType',
              'FileSystemException',
            )
            .having(
              (error) => error.message,
              'message',
              contains('recovery copy was preserved'),
            ),
      ),
    );

    expect(await liveFile.exists(), isFalse);
    expect(await File('${liveFile.path}.restore-rollback').exists(), isTrue);
  });

  test(
    'background preparation migrates and installs an older plaintext candidate',
    () => fixtureOwner.run(() async {
      final liveFile = await AppDatabase.getDatabaseFile();
      final candidate = File(p.join(root.path, 'v37-candidate.sqlite'));
      final preparationProbe = File(
        p.join(root.path, 'v37-preparation-probe.sqlite'),
      );
      await _createDatabase(liveFile, title: 'live conversation');
      await _createDatabase(candidate, title: 'v37 conversation');

      final v37Database = fixtureOwner.own(
        AppDatabase.forTesting(
          NativeDatabase(candidate, enableMigrations: false),
        ),
      );
      await v37Database.customStatement(
        'ALTER TABLE system_prompts DROP COLUMN default_model_key',
      );
      await v37Database.customStatement('PRAGMA user_version = 37');
      await fixtureOwner.close(v37Database);
      await candidate.copy(preparationProbe.path);

      var rootIsolateRemainedResponsive = false;
      Timer.run(() => rootIsolateRemainedResponsive = true);
      await AppDatabase.prepareRestoreCandidateForTesting(preparationProbe);
      expect(rootIsolateRemainedResponsive, isTrue);
      await AppDatabase.validateRestoreCandidate(
        preparationProbe,
        requireCurrentSchema: true,
      );

      final liveDatabase = fixtureOwner.own(
        AppDatabase.forTesting(NativeDatabase(liveFile)),
      );
      await liveDatabase.closeAndReplace(candidate);
      // Successful replacement has already closed this exact instance.
      fixtureOwner._databases.remove(liveDatabase);

      final restored = fixtureOwner.own(
        AppDatabase.forTesting(NativeDatabase(liveFile)),
      );
      final rows = await restored.select(restored.conversations).get();
      expect(rows.single.title, 'v37 conversation');
      final columns = await restored
          .customSelect("SELECT name FROM pragma_table_info('system_prompts')")
          .get();
      expect(
        columns.map((row) => row.read<String>('name')),
        contains('default_model_key'),
      );
      await AppDatabase.finalizeInProcessInstalledRestores();
    }),
  );

  test(
    'background preparation unlocks an encrypted candidate with its key',
    () async {
      const encryptionKey =
          '0123456789abcdef0123456789abcdef'
          '0123456789abcdef0123456789abcdef';
      const cipherDriver = SqlCipherDatabaseDriver();
      final plaintext = File(p.join(root.path, 'plaintext-candidate.sqlite'));
      final encrypted = File(p.join(root.path, 'encrypted-candidate.sqlite'));
      await _createDatabase(plaintext, title: 'encrypted conversation');
      await cipherDriver.exportEncryptedCopy(
        plaintext,
        encrypted,
        encryptionKey,
      );

      var rootIsolateRemainedResponsive = false;
      Timer.run(() => rootIsolateRemainedResponsive = true);
      await AppDatabase.prepareRestoreCandidateForTesting(
        encrypted,
        encryptionKeyHex: encryptionKey,
        editPreparedCandidate: (database) async {
          await insertTestConversation(
            database,
            title: 'edited while encrypted',
          );
        },
      );

      expect(rootIsolateRemainedResponsive, isTrue);
      expect(
        await cipherDriver.canReadEncrypted(encrypted, encryptionKey),
        isTrue,
      );
      final encryptedDatabase = sqlite.sqlite3.open(encrypted.path);
      try {
        unlockSqlCipherDatabase(encryptedDatabase, encryptionKey);
        expect(
          encryptedDatabase
              .select(
                "SELECT title FROM conversations "
                "WHERE title = 'edited while encrypted'",
              )
              .single
              .columnAt(0),
          'edited while encrypted',
        );
        expect(
          encryptedDatabase.select('PRAGMA quick_check').single.columnAt(0),
          'ok',
        );
      } finally {
        encryptedDatabase.close();
      }
    },
  );

  test('candidate edit failure leaves the live database untouched', () async {
    final liveFile = await AppDatabase.getDatabaseFile();
    final candidate = File(p.join(root.path, 'candidate.sqlite'));
    await _createDatabase(liveFile, title: 'live conversation');
    await _createDatabase(candidate, title: 'candidate conversation');
    final candidateBytes = await candidate.readAsBytes();
    final liveDatabase = AppDatabase.forTesting(NativeDatabase(liveFile));
    addTearDown(liveDatabase.close);

    await expectLater(
      liveDatabase.closeAndReplace(
        candidate,
        editPreparedCandidate: (prepared) async {
          await insertTestConversation(prepared, title: 'partial edit');
          throw StateError('simulated candidate edit failure');
        },
      ),
      throwsA(isA<StateError>()),
    );

    expect(
      (await liveDatabase.select(liveDatabase.conversations).get()).map(
        (row) => row.title,
      ),
      ['live conversation'],
    );
    expect(await candidate.readAsBytes(), candidateBytes);
    expect(await File('${liveFile.path}.restore-rollback').exists(), isFalse);
    expect(await File('${liveFile.path}.restore-journal.0').exists(), isFalse);
    expect(await File('${liveFile.path}.restore-journal.1').exists(), isFalse);
  });

  test(
    'failed background preparation preserves its error and releases the file',
    () async {
      final candidate = File(
        p.join(root.path, 'invalid-preparation-candidate.sqlite'),
      );
      await _createDatabase(candidate, title: 'invalid conversation');
      final alteredDatabase = AppDatabase.forTesting(
        NativeDatabase(candidate, enableMigrations: false),
      );
      await insertTestSyncQueueItem(alteredDatabase);
      await alteredDatabase.customStatement(
        'ALTER TABLE sync_queue DROP COLUMN base_revision',
      );
      await alteredDatabase.customStatement(
        'ALTER TABLE sync_queue DROP COLUMN has_attempted_write',
      );
      await alteredDatabase.customStatement('''
        CREATE TRIGGER fail_restore_migration
        BEFORE UPDATE ON sync_queue
        BEGIN
          SELECT RAISE(FAIL, 'simulated migration failure');
        END
      ''');
      await alteredDatabase.customStatement('PRAGMA user_version = 38');
      await alteredDatabase.close();

      var rootIsolateRemainedResponsive = false;
      Timer.run(() => rootIsolateRemainedResponsive = true);
      await expectLater(
        AppDatabase.prepareRestoreCandidateForTesting(candidate),
        throwsA(
          isA<DatabaseRestoreException>()
              .having(
                (error) => error.message,
                'message',
                'The backup database could not be upgraded safely',
              )
              .having(
                (error) => error.recoveryState,
                'recoveryState',
                DatabaseRestoreRecoveryState.previousDatabaseAvailable,
              ),
        ),
      );
      expect(rootIsolateRemainedResponsive, isTrue);

      if (Platform.isWindows) {
        await candidate.delete();
        expect(await candidate.exists(), isFalse);
      }
    },
  );

  test(
    'installs a validated replacement without deleting the candidate',
    () async {
      final liveFile = await AppDatabase.getDatabaseFile();
      final candidate = File(p.join(root.path, 'candidate.sqlite'));
      await _createDatabase(liveFile, title: 'old conversation');
      await _createDatabase(candidate, title: 'restored conversation');

      final liveDatabase = AppDatabase.forTesting(NativeDatabase(liveFile));
      await liveDatabase.select(liveDatabase.conversations).get();
      await liveDatabase.closeAndReplace(candidate);
      expect(await File('${liveFile.path}.restore-rollback').exists(), isTrue);

      expect(await candidate.exists(), isTrue);
      final restored = AppDatabase.forTesting(NativeDatabase(liveFile));
      addTearDown(restored.close);
      final rows = await restored.select(restored.conversations).get();
      expect(rows.single.title, 'restored conversation');
      expect(await AppDatabase.finalizeInProcessInstalledRestores(), isTrue);
      expect(await File('${liveFile.path}.restore-rollback').exists(), isFalse);
    },
  );
  for (final crashPoint in DatabaseRestoreCrashPoint.values) {
    test(
      'restart reconciles ${crashPoint.name} replacement crash before open',
      () async {
        final liveFile = await AppDatabase.getDatabaseFile();
        final candidate = File(p.join(root.path, 'candidate.sqlite'));
        await _createDatabase(liveFile, title: 'live conversation');
        await _createDatabase(candidate, title: 'replacement conversation');

        final liveDatabase = AppDatabase.forTesting(
          NativeDatabase(liveFile),
          afterRestoreCrashPoint: (point) {
            if (point == crashPoint) {
              throw StateError('simulated process termination');
            }
          },
        );
        await expectLater(
          liveDatabase.closeAndReplace(candidate),
          throwsA(isA<StateError>()),
        );
        await liveDatabase.close();

        final reopened = AppDatabase.unencryptedForTesting();
        addTearDown(reopened.close);
        final rows = await reopened.select(reopened.conversations).get();
        expect(rows, hasLength(1));
        expect(
          rows.single.title,
          crashPoint == DatabaseRestoreCrashPoint.installed
              ? 'replacement conversation'
              : 'live conversation',
        );
        expect(await liveFile.exists(), isTrue);
        expect(
          await File('${liveFile.path}.restore-rollback').exists(),
          isFalse,
        );
      },
    );
  }

  test(
    'invalid installed file restores durable rollback before Drift opens',
    () async {
      final liveFile = await AppDatabase.getDatabaseFile();
      final candidate = File(p.join(root.path, 'candidate.sqlite'));
      await _createDatabase(liveFile, title: 'live conversation');
      await _createDatabase(candidate, title: 'replacement conversation');
      final liveDatabase = AppDatabase.forTesting(
        NativeDatabase(liveFile),
        afterRestoreCrashPoint: (point) {
          if (point == DatabaseRestoreCrashPoint.installed) {
            throw StateError('simulated process termination');
          }
        },
      );
      await expectLater(
        liveDatabase.closeAndReplace(candidate),
        throwsA(isA<StateError>()),
      );
      await liveFile.writeAsBytes(const [], flush: true);

      final reopened = AppDatabase.unencryptedForTesting();
      addTearDown(reopened.close);
      final rows = await reopened.select(reopened.conversations).get();

      expect(rows.single.title, 'live conversation');
      expect(await File('${liveFile.path}.restore-rollback').exists(), isFalse);
    },
  );

  test(
    'published restore validation routes through the database seam',
    () async {
      databaseWorkRunnerForTesting = _countingInlineDatabaseWorkRunner;
      final liveFile = await AppDatabase.getDatabaseFile();
      final rollback = File('${liveFile.path}.restore-rollback');
      await _createDatabase(liveFile, title: 'replacement conversation');
      await _createDatabase(rollback, title: 'live conversation');
      final publishedBytes = await liveFile.readAsBytes();
      await _writeInstalledRestoreJournal(liveFile);
      final invocationsBefore = _databaseWorkInvocations;

      await AppDatabase.reconcilePendingRestore(liveFile);

      expect(_databaseWorkInvocations, invocationsBefore + 1);
      expect(await liveFile.readAsBytes(), publishedBytes);
      expect(await rollback.exists(), isFalse);
    },
  );

  test(
    'recovery accepts the oldest supported schema without migrating it',
    () async {
      final file = await AppDatabase.getDatabaseFile();
      final rollback = File('${file.path}.restore-rollback');
      await _createMinimalRestoreCandidate(file, schemaVersion: 1);
      await _createDatabase(rollback, title: 'previous');
      await _writeInstalledRestoreJournal(file);
      final before = file.readAsBytesSync();

      await AppDatabase.reconcilePendingRestore(file);

      expect(file.readAsBytesSync(), before);
      expect(rollback.existsSync(), isFalse);
    },
  );

  for (final fault in ['missing messages', 'broken relationships']) {
    test(
      'an older schema with $fault keeps both databases and the receipt',
      () async {
        final file = await AppDatabase.getDatabaseFile();
        final rollback = File('${file.path}.restore-rollback');
        await _createMinimalRestoreCandidate(
          file,
          missingMessagesTable: fault == 'missing messages',
          brokenRelationships: fault == 'broken relationships',
        );
        await _createDatabase(rollback, title: 'previous');
        await _writeInstalledRestoreJournal(file);
        final receipt = File('${file.path}.restore-journal.1');
        final before = {
          for (final f in [file, rollback, receipt]) f: f.readAsBytesSync(),
        };

        await expectLater(
          AppDatabase.reconcilePendingRestore(file),
          throwsA(isA<DatabaseRestoreException>()),
        );

        for (final entry in before.entries) {
          expect(entry.key.readAsBytesSync(), entry.value);
        }
      },
    );
  }

  test(
    'cross-version fallback never authorizes replacing a damaged main',
    () async {
      final file = await AppDatabase.getDatabaseFile();
      final rollback = File('${file.path}.restore-rollback');
      await _createMinimalRestoreCandidate(file, orphanIndexPage: true);
      await _createMinimalRestoreCandidate(rollback);
      await _writeInstalledRestoreJournal(file);
      final before = {
        for (final f in [
          file,
          rollback,
          File('${file.path}.restore-journal.1'),
        ])
          f: f.readAsBytesSync(),
      };
      await expectLater(
        AppDatabase.reconcilePendingRestore(file),
        throwsA(
          isA<DatabaseRestoreException>().having(
            (error) => error.recoveryState,
            'recovery state',
            DatabaseRestoreRecoveryState.recoveryBlocked,
          ),
        ),
      );
      for (final entry in before.entries) {
        expect(entry.key.readAsBytesSync(), entry.value);
      }
    },
  );

  test('published restore validation rejects quick-check corruption', () async {
    databaseWorkRunnerForTesting = _countingInlineDatabaseWorkRunner;
    final liveFile = await AppDatabase.getDatabaseFile();
    final rollback = File('${liveFile.path}.restore-rollback');
    await _createMinimalRestoreCandidate(
      liveFile,
      schemaVersion: AppDatabase.currentSchemaVersion,
      orphanIndexPage: true,
    );
    await _createDatabase(rollback, title: 'live conversation');
    final rollbackBytes = await rollback.readAsBytes();
    await _writeInstalledRestoreJournal(liveFile);
    final invocationsBefore = _databaseWorkInvocations;

    await AppDatabase.reconcilePendingRestore(liveFile);

    // One check for each side: the previous one has to be whole as well.
    expect(_databaseWorkInvocations, invocationsBefore + 2);
    expect(await liveFile.readAsBytes(), rollbackBytes);
    expect(await rollback.exists(), isFalse);
  });

  test(
    'encrypted published restore with a bad required key deletes nothing',
    () async {
      databaseWorkRunnerForTesting = _countingInlineDatabaseWorkRunner;
      const encryptionKey =
          '0123456789abcdef0123456789abcdef'
          '0123456789abcdef0123456789abcdef';
      const badEncryptionKey =
          'abcdef0123456789abcdef0123456789'
          'abcdef0123456789abcdef0123456789';
      const cipherDriver = SqlCipherDatabaseDriver();
      final plaintext = File(p.join(root.path, 'plaintext.sqlite'));
      final encrypted = File(p.join(root.path, 'encrypted.sqlite'));
      final encryptedRollback = File('${encrypted.path}.restore-rollback');
      await _createDatabase(plaintext, title: 'replacement conversation');
      await cipherDriver.exportEncryptedCopy(
        plaintext,
        encrypted,
        encryptionKey,
      );
      final previous = File(p.join(root.path, 'previous.sqlite'));
      await _createDatabase(previous, title: 'live conversation');
      await cipherDriver.exportEncryptedCopy(
        previous,
        encryptedRollback,
        encryptionKey,
      );
      await _writeInstalledRestoreJournal(encrypted);

      Future<void> expectRefused(File installed, File rollback) async {
        final before = (
          await installed.readAsBytes(),
          await rollback.readAsBytes(),
        );
        final invocationsBefore = _databaseWorkInvocations;

        await expectLater(
          AppDatabase.reconcilePendingRestore(
            installed,
            encryptionKeyHex: badEncryptionKey,
            requireEncryption: true,
          ),
          throwsA(isA<DatabaseRestoreException>()),
        );

        expect(_databaseWorkInvocations, invocationsBefore + 2);
        expect(await installed.readAsBytes(), before.$1);
        expect(await rollback.readAsBytes(), before.$2);
      }

      // The key opens neither side, so it says nothing about the installed one.
      await expectRefused(encrypted, encryptedRollback);

      await AppDatabase.reconcilePendingRestore(
        encrypted,
        encryptionKeyHex: encryptionKey,
        requireEncryption: true,
      );
      expect(await encryptedRollback.exists(), isFalse);

      // A valid plaintext file makes the fallback observable: the bad keyed
      // attempt must fail before an unkeyed retry can accept the file.
      final fallbackCanary = File(p.join(root.path, 'fallback-canary.sqlite'));
      final fallbackRollback = File('${fallbackCanary.path}.restore-rollback');
      await _createDatabase(
        fallbackCanary,
        title: 'plaintext replacement conversation',
      );
      await _createDatabase(fallbackRollback, title: 'live conversation');
      await _writeInstalledRestoreJournal(fallbackCanary);

      await expectRefused(fallbackCanary, fallbackRollback);
    },
  );

  test(
    'recovery restores moved sidecars before publishing the live file',
    () async {
      final liveFile = await AppDatabase.getDatabaseFile();
      final candidate = File(p.join(root.path, 'candidate.sqlite'));

      await _createDatabase(liveFile, title: 'live conversation');
      await _createDatabase(candidate, title: 'replacement conversation');
      final rollbackJournal = File('${liveFile.path}.restore-rollback-journal');
      final sentinel = List<int>.generate(32, (index) => index + 1);

      final liveDatabase = AppDatabase.forTesting(
        NativeDatabase(liveFile),
        afterRestoreCrashPoint: (point) {
          if (point != DatabaseRestoreCrashPoint.rollbackReady) return;
          rollbackJournal.writeAsBytesSync(sentinel, flush: true);
          throw StateError('simulated process termination');
        },
      );
      await expectLater(
        liveDatabase.closeAndReplace(candidate),
        throwsA(isA<StateError>()),
      );

      await AppDatabase.reconcilePendingRestore(liveFile);

      expect(await liveFile.exists(), isTrue);
      expect(await File('${liveFile.path}-journal').readAsBytes(), sentinel);
      expect(await rollbackJournal.exists(), isFalse);
    },
  );

  test('ambiguous live and rollback files stay blocked and retained', () async {
    final liveFile = await AppDatabase.getDatabaseFile();
    final rollback = File('${liveFile.path}.restore-rollback');
    await _createDatabase(liveFile, title: 'replacement conversation');
    await _createDatabase(rollback, title: 'live conversation');

    await expectLater(
      AppDatabase.reconcilePendingRestore(liveFile),
      throwsA(
        isA<DatabaseRestoreException>()
            .having(
              (error) => error.recoveryState,
              'recoveryState',
              DatabaseRestoreRecoveryState.recoveryBlocked,
            )
            .having(
              (error) => error.canResumePreviousDatabase,
              'canResumePreviousDatabase',
              isFalse,
            ),
      ),
    );

    expect(await liveFile.exists(), isTrue);
    expect(await rollback.exists(), isTrue);
  });

  test('prepared candidate fingerprint matches the published file', () async {
    final liveFile = await AppDatabase.getDatabaseFile();
    final candidate = File(p.join(root.path, 'candidate.sqlite'));
    await _createDatabase(liveFile, title: 'live conversation');
    await _createDatabase(candidate, title: 'replacement conversation');
    final liveDatabase = AppDatabase.forTesting(NativeDatabase(liveFile));
    String? preparedFingerprint;

    await liveDatabase.closeAndReplace(
      candidate,
      editPreparedCandidate: (prepared) => insertTestConversation(
        prepared,
        title: 'included before fingerprint',
      ),
      onPreparedCandidate: (fingerprint) async {
        preparedFingerprint = fingerprint;
      },
    );
    final publishedFingerprint = await sha256.bind(liveFile.openRead()).first;

    expect(preparedFingerprint, publishedFingerprint.toString());
    final restored = AppDatabase.forTesting(NativeDatabase(liveFile));
    expect(
      (await restored.select(restored.conversations).get()).map(
        (row) => row.title,
      ),
      contains('included before fingerprint'),
    );
    await restored.close();
    await AppDatabase.finalizeInProcessInstalledRestores();
  });

  test(
    'encrypted restore recovery fails closed when its key is missing',
    () async {
      final liveFile = await AppDatabase.getDatabaseFile();
      final rollback = File('${liveFile.path}.restore-rollback');
      await liveFile.writeAsBytes(List<int>.filled(64, 0xA5), flush: true);
      await rollback.writeAsBytes(List<int>.filled(64, 0x5A), flush: true);
      await _writeInstalledRestoreJournal(liveFile);

      await expectLater(
        AppDatabase.reconcilePendingRestore(liveFile, requireEncryption: true),
        throwsA(
          isA<DatabaseRestoreException>()
              .having(
                (error) => error.message,
                'message',
                contains('missing device encryption key'),
              )
              .having(
                (error) => error.recoveryState,
                'recoveryState',
                DatabaseRestoreRecoveryState.recoveryBlocked,
              )
              .having(
                (error) => error.canResumePreviousDatabase,
                'canResumePreviousDatabase',
                isFalse,
              ),
        ),
      );

      expect(await liveFile.readAsBytes(), List<int>.filled(64, 0xA5));
      expect(await rollback.readAsBytes(), List<int>.filled(64, 0x5A));
    },
  );
}
