// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite3;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/migrations/migration_v23.dart';
import 'package:unboundchat/core/database/schema_migration_errors.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../helpers/production_v34_database_fixture.dart';

/// Regression tests for the interrupted-migration failure mode.
///
/// Older builds did not wrap `onUpgrade` in a transaction. Every `ALTER TABLE
/// ... ADD COLUMN` auto-committed while the file still reported the old
/// version, so a process death replayed the ladder over effects already
/// present. The guards still recover those historical files; the live fault
/// test below proves current upgrades roll back instead of creating new ones.
///
/// Before the idempotency guards, that replay raised
/// `SqliteException: duplicate column name`, drift cached the failure in
/// `_migrationError`, and the database could never be opened again. Total
/// local data loss with no in-app recovery.
///
/// These tests use a real file-backed database because the whole point is
/// closing and reopening the same file.
void main() {
  late Directory tempDir;
  late File dbFile;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('migration_crash_safety');
    dbFile = File('${tempDir.path}/app.sqlite');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<AppDatabase> openDatabase() async {
    return AppDatabase.forTesting(NativeDatabase(dbFile));
  }

  /// Opens, forces the ladder to run, then closes.
  Future<void> withDatabase(Future<void> Function(AppDatabase db) body) async {
    final db = await openDatabase();
    try {
      await body(db);
    } finally {
      await db.close();
    }
  }

  Future<void> setUserVersion(int version) async {
    final raw = sqlite3.sqlite3.open(dbFile.path);
    try {
      raw.execute('PRAGMA user_version = $version');
    } finally {
      raw.close();
    }
  }

  Future<int> readUserVersion() async {
    final raw = sqlite3.sqlite3.open(dbFile.path);
    try {
      return raw.select('PRAGMA user_version').first.values.first! as int;
    } finally {
      raw.close();
    }
  }

  Set<String> readColumns(sqlite3.Database database, String table) {
    return database
        .select('PRAGMA table_info($table)')
        .map((row) => row['name']! as String)
        .toSet();
  }

  group('interrupted migration replay', () {
    Future<void> seedPaidHistory({bool ledgerExists = false}) async {
      await withDatabase((db) async {
        final conversationId = await db
            .into(db.conversations)
            .insert(ConversationsCompanion.insert(title: 'Paid history'));
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: conversationId,
                role: MessageRole.assistant,
                status: MessageStatus.sent,
                content: 'Historical reply',
                cost: const Value(1.25),
                syncId: const Value(null),
              ),
            );
        if (!ledgerExists) await db.customStatement('DROP TABLE cost_events');
      });
      // Retain later DDL to exercise the real ladder's replay guards, while
      // v23 sees a clean boundary with paid messages and no cost ledger.
      await setUserVersion(22);
    }

    test('v23 replay keeps one historical charge at 1.25', () async {
      await seedPaidHistory();
      await withDatabase((db) async {
        final events = await db.select(db.costEvents).get();
        expect(events.single.cost, 1.25);
        expect(events.single.syncId, isNull);
        expect(events.single.messageSyncId, isNull);
      });

      // Old builds could commit the complete ladder but die before Drift
      // stamped user_version. Reopen that exact on-disk state twice.
      for (var attempt = 0; attempt < 2; attempt++) {
        await setUserVersion(22);
        await withDatabase((db) async {
          final events = await db.select(db.costEvents).get();
          expect(
            events.fold<double>(0, (total, event) => total + event.cost),
            1.25,
          );
          expect(events, hasLength(1));
          expect(events.single.cost, 1.25);
        });
      }
    });

    test(
      'v23 backfill preserves separate charges and deleted-key history',
      () async {
        await seedPaidHistory(ledgerExists: true);
        // Open without upgrade hooks so we can seed the pre-backfill ledger.
        final db = AppDatabase.forTesting(
          NativeDatabase(dbFile, enableMigrations: false),
        );
        try {
          final message = await db.select(db.messages).getSingle();
          // Equal costs and null sync/generation IDs are still separate charges.
          await db
              .into(db.messages)
              .insert(
                MessagesCompanion.insert(
                  conversationId: message.conversationId,
                  role: MessageRole.assistant,
                  status: MessageStatus.sent,
                  content: 'Soft-deleted paid reply',
                  cost: const Value(1.25),
                  isDeleted: const Value(true),
                ),
              );
          for (var charge = 0; charge < 2; charge++) {
            await db
                .into(db.costEvents)
                .insert(
                  CostEventsCompanion.insert(
                    apiKeyHash: 'deleted_key_hash',
                    modelId: 'unknown',
                    cost: 1.25,
                    pendingSync: const Value(false),
                  ),
                );
          }
          final original = await db.select(db.costEvents).get();
          await db.transaction(() => migrateToV23(db.createMigrator(), db));
          final backfilled = await db.select(db.costEvents).get();
          expect(backfilled, hasLength(4));
          expect(backfilled.take(2), orderedEquals(original));
          expect(
            backfilled.where((e) => e.apiKeyHash == 'migrated'),
            hasLength(2),
          );
          await db.transaction(() => migrateToV23(db.createMigrator(), db));
          expect(
            await db.select(db.costEvents).get(),
            orderedEquals(backfilled),
          );

          // A ledger outlives its source messages, conversations and API keys.
          await db.delete(db.messages).go();
          await db.delete(db.conversations).go();
          await db.transaction(() => migrateToV23(db.createMigrator(), db));
          expect(
            await db.select(db.costEvents).get(),
            orderedEquals(backfilled),
          );

          // The migration's existing progress event also diagnoses a no-op replay.
          final logLines = <String>[];
          AppLogger.instance.installSessionSink(logLines.add);
          try {
            await db.transaction(() => migrateToV23(db.createMigrator(), db));
          } finally {
            AppLogger.instance.clearSessionSink();
          }
          expect(
            logLines,
            contains(
              allOf(
                contains('event=storage.schema_migration.progress'),
                contains('step=cost_events_backfill'),
                contains('rowCount=0'),
              ),
            ),
          );
        } finally {
          await db.close();
        }
      },
    );

    test(
      'version commits before Drift can be interrupted after onUpgrade',
      () async {
        await seedPaidHistory();
        final interrupted = _InterruptAfterUpgradeDatabase(
          NativeDatabase(dbFile),
        );
        try {
          await expectLater(
            interrupted.customSelect('SELECT 1').get(),
            throwsA(isA<StateError>()),
          );
        } finally {
          await interrupted.close();
        }
        expect(
          await readUserVersion(),
          AppDatabase.currentSchemaVersion,
          reason: 'schema, ledger and version must share the same commit',
        );

        final logLines = <String>[];
        AppLogger.instance.installSessionSink(logLines.add);
        try {
          await withDatabase((db) async {
            final events = await db.select(db.costEvents).get();
            expect(events, hasLength(1));
            expect(events.single.cost, 1.25);
          });
        } finally {
          AppLogger.instance.clearSessionSink();
        }
        expect(
          logLines,
          isNot(contains(contains('event=storage.schema_migration.started'))),
        );
      },
    );

    test(
      'clean v22 cost upgrade backfills once and reopens without replay',
      () async {
        await seedPaidHistory();
        for (var open = 0; open < 2; open++) {
          await withDatabase((db) async {
            final events = await db.select(db.costEvents).get();
            expect(events, hasLength(1));
            expect(events.single.apiKeyHash, 'migrated');
            expect(events.single.cost, 1.25);
          });
          expect(await readUserVersion(), AppDatabase.currentSchemaVersion);
        }
      },
    );

    test('a live v34 ladder interruption rolls back the v35 rebuild', () async {
      final seed = await openDatabase();
      try {
        final promptId = await seed
            .into(seed.systemPrompts)
            .insert(
              SystemPromptsCompanion.insert(
                name: 'Crash fixture prompt',
                content: 'Preserve this prompt and its conversation',
                isDefault: const Value(true),
              ),
            );
        await seed
            .into(seed.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: 'Survives a live migration crash',
                systemPromptId: Value(promptId),
              ),
            );
        await seed
            .into(seed.agentMemories)
            .insert(
              AgentMemoriesCompanion.insert(
                memoryUuid: 'agent.profile.global',
                type: AgentMemoryType.profile,
                title: 'Crash fixture profile',
                summary: 'Migration v40 will try to quarantine this row',
                scope: AgentMemoryScope.global,
                sourceKind: const Value(AgentMemorySourceKind.agentRun),
                includeInHydration: const Value(true),
              ),
            );
        await rewindToProductionV34(
          seed,
          toolsEnabled: true,
          taskManagerEnabled: true,
        );
        // This test-only trigger interrupts the real ladder at v40, after
        // v35 has rebuilt system_prompts. It lives in the fixture, not in
        // production migration code.
        await seed.customStatement('''
            CREATE TRIGGER inject_migration_crash
            BEFORE UPDATE OF include_in_hydration ON agent_memories
            WHEN OLD.memory_uuid = 'agent.profile.global'
            BEGIN
              SELECT RAISE(ABORT, 'injected migration crash');
            END
          ''');
      } finally {
        await seed.close();
      }

      // Enable FKs before Drift opens the old file. This exercises the exact
      // alterTable hazard: its PRAGMA foreign_keys = OFF would silently do
      // nothing if the migration starts an outer transaction first.
      final crashing = AppDatabase.forTesting(
        NativeDatabase(
          dbFile,
          setup: (database) => database.execute('PRAGMA foreign_keys = ON'),
        ),
      );
      try {
        await expectLater(
          crashing.customSelect('SELECT 1').getSingle(),
          throwsA(isA<SqliteException>()),
        );
      } finally {
        await crashing.close();
      }

      // A process-equivalent close after the injected failure must leave the
      // complete v34 schema and its rows, not v35+ effects under a v34 stamp.
      final interrupted = sqlite3.sqlite3.open(dbFile.path);
      try {
        expect(interrupted.userVersion, 34);
        final columns = readColumns(interrupted, 'system_prompts');
        expect(columns, contains('tools_enabled'));
        expect(columns, contains('task_manager_enabled'));
        expect(columns, isNot(contains('default_model_key')));
        expect(
          interrupted.select('''
              SELECT include_in_hydration
              FROM agent_memories
              WHERE memory_uuid = 'agent.profile.global'
            ''').single['include_in_hydration'],
          1,
        );
        expect(
          interrupted.select('''
              SELECT c.title, p.name
              FROM conversations c
              JOIN system_prompts p ON p.id = c.system_prompt_id
              WHERE c.title = 'Survives a live migration crash'
            '''),
          hasLength(1),
        );
      } finally {
        interrupted.close();
      }

      // Reopening without the injected fault reruns the real ladder,
      // including v35's table rebuild, and preserves the fixture data.
      final repair = sqlite3.sqlite3.open(dbFile.path);
      try {
        repair.execute('DROP TRIGGER inject_migration_crash');
      } finally {
        repair.close();
      }
      await withDatabase((db) async {
        final conversation =
            await (db.select(db.conversations)..where(
                  (row) => row.title.equals('Survives a live migration crash'),
                ))
                .getSingle();
        final prompt =
            await (db.select(db.systemPrompts)
                  ..where((row) => row.id.equals(conversation.systemPromptId!)))
                .getSingle();
        expect(prompt.name, 'Crash fixture prompt');
        expect(prompt.content, 'Preserve this prompt and its conversation');
      });
      expect(await readUserVersion(), AppDatabase.currentSchemaVersion);
    });

    test(
      'replaying the whole ladder over an already-current schema succeeds',
      () async {
        // Build a complete, current database and put a row in it.
        await withDatabase((db) async {
          await db
              .into(db.conversations)
              .insert(
                ConversationsCompanion.insert(title: 'Survives the replay'),
              );
          expect(db.schemaVersion, AppDatabase.currentSchemaVersion);
        });

        // Rewind only the version marker. The schema itself keeps every table
        // and column, which is the hardest possible replay: every single step
        // in the ladder re-runs against effects that already exist. Any step
        // whose ALTER TABLE / CREATE TABLE is unguarded throws here.
        await setUserVersion(1);

        await withDatabase((db) async {
          final rows = await db.select(db.conversations).get();
          expect(
            rows.single.title,
            'Survives the replay',
            reason: 'the replayed ladder must not destroy existing data',
          );
        });

        expect(
          await readUserVersion(),
          AppDatabase.currentSchemaVersion,
          reason: 'the replay must complete and stamp the current version',
        );
      },
    );

    test('a replay that is missing a later table recreates it', () async {
      await withDatabase((db) async {
        // A real query is required: `schemaVersion` is a plain Dart getter and
        // never opens the connection, so without this the file would still be
        // empty and the ladder would never have run.
        await db.select(db.conversations).get();
        expect(db.schemaVersion, AppDatabase.currentSchemaVersion);
      });

      // Model a genuinely half-applied ladder: the table v35 creates is gone,
      // but everything after it is present. The guard must notice the absence
      // and create it rather than assume it is already there.
      final raw = sqlite3.sqlite3.open(dbFile.path);
      try {
        raw.execute('DROP TABLE legacy_migration_stash');
      } finally {
        raw.close();
      }
      await setUserVersion(34);

      await withDatabase((db) async {
        // Reading the table proves the replay recreated it.
        await db.select(db.legacyMigrationStash).get();
      });

      expect(await readUserVersion(), AppDatabase.currentSchemaVersion);
    });

    test('replaying twice in a row is still safe', () async {
      await withDatabase((db) async {
        await db
            .into(db.conversations)
            .insert(ConversationsCompanion.insert(title: 'Twice'));
      });

      for (var attempt = 0; attempt < 2; attempt++) {
        await setUserVersion(1);
        await withDatabase((db) async {
          final rows = await db.select(db.conversations).get();
          expect(rows.single.title, 'Twice');
        });
      }
    });
  });

  group('downgrade refusal', () {
    test(
      'a database written by a newer build is refused, not relabelled',
      () async {
        await withDatabase((db) async {
          // A real query is required: `schemaVersion` is a plain Dart getter and
          // never opens the connection, so without this the file would still be
          // empty and the ladder would never have run.
          await db.select(db.conversations).get();
          expect(db.schemaVersion, AppDatabase.currentSchemaVersion);
        });

        // Pretend a future build wrote this file.
        const newerVersion = 99;
        await setUserVersion(newerVersion);

        final db = await openDatabase();
        try {
          await expectLater(
            db.select(db.conversations).get(),
            throwsA(isA<SchemaDowngradeException>()),
            reason: 'opening a newer schema must fail closed',
          );
        } finally {
          await db.close();
        }

        expect(
          await readUserVersion(),
          newerVersion,
          reason:
              'the refusal must leave the version marker alone; silently writing '
              'the lower version is the data-corrupting behaviour being fixed',
        );
      },
    );

    test('SchemaDowngradeException carries a privacy-safe taxonomy code', () {
      const error = SchemaDowngradeException(
        fromVersion: 99,
        toVersion: AppDatabase.currentSchemaVersion,
      );
      expect(error.errorCode, 'schema_downgrade_blocked');
      expect(
        error.fields.keys,
        containsAll(<String>['fromVersion', 'toVersion']),
      );
    });
  });

  group('post-migration verification', () {
    test(
      'a table missing after the ladder is repaired, not left latent',
      () async {
        await withDatabase((db) async {
          // A real query is required: `schemaVersion` is a plain Dart getter and
          // never opens the connection, so without this the file would still be
          // empty and the ladder would never have run.
          await db.select(db.conversations).get();
          expect(db.schemaVersion, AppDatabase.currentSchemaVersion);
        });

        // Drop a table the ladder created BEFORE the version we rewind to, so
        // no step recreates it. This is the shape of a partial database: the
        // ladder "finishes" but the schema the app is about to use is not the
        // schema it thinks it has. Repairing beats refusing — bricking these is
        // the very failure this change exists to prevent.
        final raw = sqlite3.sqlite3.open(dbFile.path);
        try {
          raw.execute('DROP TABLE connector_items');
        } finally {
          raw.close();
        }
        await setUserVersion(40);

        await withDatabase((db) async {
          await db.select(db.connectorItems).get();
        });
      },
    );

    test('a missing column fails open without stamping current', () async {
      await withDatabase((db) async {
        await db.select(db.conversations).get();
      });

      // A table that exists but lacks a declared column is the signature of an
      // ALTER TABLE that half-applied. It must not be synthesised — inventing
      // the column would invent a value for every existing row — or silently
      // accepted under the current schema version.
      //
      // subscription_cache is used because nothing indexes it and nothing in
      // beforeOpen touches it, so the dropped column stays dropped and the
      // refusal comes from the post-ladder verification itself.
      final raw = sqlite3.sqlite3.open(dbFile.path);
      try {
        raw.execute('ALTER TABLE subscription_cache DROP COLUMN plan_id');
      } finally {
        raw.close();
      }
      await setUserVersion(40);

      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      final db = await openDatabase();
      try {
        await expectLater(
          db.select(db.conversations).get(),
          throwsA(
            isA<SchemaMigrationIncompleteException>()
                .having(
                  (error) => error.errorCode,
                  'errorCode',
                  'schema_migration_incomplete',
                )
                .having(
                  (error) => error.fields['tableName']?.encoded,
                  'tableName field',
                  'subscription_cache',
                )
                .having(
                  (error) => error.missingColumns,
                  'missingColumns',
                  contains('plan_id'),
                ),
          ),
        );
      } finally {
        await db.close();
      }

      expect(
        logLines,
        contains(
          allOf(
            contains('event=storage.schema_repair.degraded'),
            contains('tableName=subscription_cache'),
            contains('check=missing_column'),
            contains('repaired=false'),
          ),
        ),
        reason: 'schema drift must reach telemetry, not pass silently',
      );
      expect(
        logLines,
        isNot(contains(contains('event=storage.schema_migration.ok'))),
        reason: 'a rolled-back migration must not emit terminal success',
      );
      expect(
        await readUserVersion(),
        40,
        reason: 'a rejected partial schema must retain its old version stamp',
      );
    });
  });

  group('idempotency guards', () {
    test(
      'addColumnIfMissing and createTableIfMissing are no-ops when present',
      () async {
        await withDatabase((db) async {
          // columnExists/tableExists are the primitives both guards are built
          // on; if these ever stop reflecting reality the guards silently stop
          // guarding, so pin them directly.
          expect(await db.tableExists('conversations'), isTrue);
          expect(await db.tableExists('definitely_not_a_table'), isFalse);
          expect(await db.columnExists('conversations', 'emoji'), isTrue);
          expect(
            await db.columnExists('conversations', 'not_a_column'),
            isFalse,
          );
        });
      },
    );
  });
}

/// Injects process-equivalent failure between the production upgrade callback
/// returning and Drift's later user_version write, without production hooks.
class _InterruptAfterUpgradeDatabase extends AppDatabase {
  _InterruptAfterUpgradeDatabase(super.executor) : super.forTesting();

  @override
  MigrationStrategy get migration {
    final strategy = super.migration;
    return MigrationStrategy(
      onCreate: strategy.onCreate,
      onUpgrade: (migrator, from, to) async {
        await strategy.onUpgrade(migrator, from, to);
        throw StateError('Injected interruption after upgrade commit');
      },
      beforeOpen: strategy.beforeOpen,
    );
  }
}
