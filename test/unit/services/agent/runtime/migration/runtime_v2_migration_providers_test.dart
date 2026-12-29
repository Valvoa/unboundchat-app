// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/workspace/data/workspace_providers.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/identity/persona_migration.dart';
import 'package:unboundchat/services/agent/runtime/migration/runtime_v2_data_migrator.dart';
import 'package:unboundchat/services/agent/runtime/migration/runtime_v2_migration_providers.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';

import '../../../../../helpers/test_data_builders.dart';
import '../../../../../helpers/test_database.dart';

class _Files implements WorkspaceFileStore {
  final text = <String, String>{};
  bool failWrites = false;

  String _key(WorkspaceScopeBinding scope, WorkspacePath path) =>
      '${scope.projectId ?? 0}:${path.display}';

  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async {
    final key = _key(scope, path);
    if (!text.containsKey(key)) return null;
    return WorkspaceEntry(
      fileUuid: key,
      path: path,
      kind: WorkspaceEntryKind.file,
      sizeBytes: text[key]!.length,
      revision: 1,
      updatedAt: DateTime.utc(2026),
    );
  }

  @override
  Future<Uint8List> readBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = 26214400,
  }) async => Uint8List.fromList(utf8.encode(text[_key(scope, path)]!));

  @override
  Future<WorkspaceEntry> writeText(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? expectedRevision,
    bool createOnly = false,
    void Function()? beforePublication,
    int? originRunId,
    String? mimeType,
  }) async {
    if (failWrites) throw StateError('synthetic_workspace_write_failure');
    text[_key(scope, path)] = content;
    return (await stat(scope, path))!;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late _Files files;
  late List<String> logs;

  setUp(() {
    db = createTestDatabase();
    files = _Files();
    logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    await db.close();
  });

  Iterable<String> failures() => logs.where(
    (line) => line.contains(LogEvents.agentRuntimeLegacyMigrationFailed.id),
  );

  test(
    'malformed memory terminates beside a migrated-source Hermes binding',
    () async {
      const identity = LocalDataIdentity.guest();
      const source = 'gw-legacy-111111111';
      const encrypted = 'gw-encrypted-222222222';
      const key = 'unboundchat.guest.e2e_gateways_v1';
      final registry = jsonEncode({
        encrypted: {
          'mode': 'e2e_v1',
          'url': 'wss://mailbox.example/e2e/v1',
          'routing': 'hosted',
          'legacySource': source,
        },
      });
      SecureStorageReadCache.clearAll();
      FlutterSecureStorage.setMockInitialValues({key: registry});
      addTearDown(() {
        SecureStorageReadCache.clearAll();
        FlutterSecureStorage.setMockInitialValues({});
      });
      SharedPreferences.setMockInitialValues({});
      final store = HermesE2eGatewayStore(
        identity: identity,
        requireCurrent: () {},
      );
      expect((await store.gateways())[encrypted]?['legacySource'], source);
      await expectLater(
        store.requireLegacy(source),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'code',
            'downgrade_refused',
          ),
        ),
      );
      await db.customStatement(
        'INSERT INTO agent_memories (memory_uuid,type,title,summary,'
        'details_json,scope) VALUES (?,?,?,?,?,?)',
        [
          'old-record',
          'record',
          'private-canary',
          'Keep me',
          'old text',
          'global',
        ],
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          workspaceFileStoreProvider.overrideWith((ref) async => files),
        ],
      );
      addTearDown(container.dispose);

      await container.read(runtimeV2DataMigrationProvider.future);
      expect(failures(), isEmpty);
      expect(
        (await db.select(db.agentMemories).getSingle()).updatedBy,
        'migration_quarantine',
      );
      expect(
        logs.where(
          (line) =>
              line.contains(LogEvents.agentRuntimeLegacyMigrationDegraded.id),
        ),
        hasLength(1),
      );
      logs.clear();
      final migration = await container.read(
        runtimeV2DataMigratorProvider.future,
      );
      expect(await migration.runPending(), isEmpty);
      expect(
        logs.where(
          (line) =>
              line.contains(LogEvents.agentRuntimeLegacyMigrationDegraded.id),
        ),
        isEmpty,
      );
      expect(await const FlutterSecureStorage().read(key: key), registry);
      await expectLater(
        store.requireLegacy(source),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'code',
            'downgrade_refused',
          ),
        ),
      );
      expect(logs.join(), isNot(contains('private-canary')));
    },
  );

  test(
    'the real migrator reads the old voice from the identity preference',
    () async {
      const identity = LocalDataIdentity.guest();
      SharedPreferences.setMockInitialValues({
        localDataPreferenceKey(identity, 'agent_chat_settings_v1'): jsonEncode({
          'version': 1,
          'persona': 'Warm and brief.',
        }),
      });
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          workspaceFileStoreProvider.overrideWith((ref) async => files),
        ],
      );
      addTearDown(container.dispose);

      await container.read(runtimeV2DataMigrationProvider.future);

      expect(files.text['0:/home/SOUL.md'], 'Warm and brief.');
      final ledger =
          await (db.select(db.appDataMigrations)..where(
                (m) => m.migrationKey.equals(
                  PersonaToIdentityMigration.migrationKey,
                ),
              ))
              .getSingle();
      expect(ledger.status, 'completed');
    },
  );

  test('the runtime migration gate completes when a step fails', () async {
    SharedPreferences.setMockInitialValues({'agent_runtime_v2_override_v1': 1});
    // A storage failure makes the memory step fail.
    files.failWrites = true;
    await db.customStatement(
      'INSERT INTO agent_memories (memory_uuid,type,title,summary,'
      'details_json,scope,source_label) VALUES (?,?,?,?,?,?,?)',
      [
        'record-1',
        'record',
        'Lunch',
        'Soup',
        '{"category":"meals","data":{"food":"Soup"}}',
        'global',
        'meals',
      ],
    );
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        runtimeV2DataMigratorProvider.overrideWith(
          (ref) async =>
              RuntimeV2DataMigrator(db, files, DriftMemoryRepository(db)),
        ),
      ],
    );
    addTearDown(container.dispose);

    // Chat, sync and scheduled work all wait on this provider.
    await container.read(runtimeV2DataMigrationProvider.future);

    expect(failures(), hasLength(1));
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('agent_runtime_v2_override_v1'), isFalse);
  });

  test('the runtime graph builds after a legacy step fails', () async {
    SharedPreferences.setMockInitialValues({});
    final project = await insertTestProject(db);
    // A file the mapping rejects keeps the /project switch from completing.
    await db.customStatement(
      'INSERT INTO project_files (project_id,file_path,file_name,kind,'
      "file_size) VALUES (?,'vault/x','..','document',1)",
      [project.id],
    );
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        workspaceFileStoreProvider.overrideWith((ref) async => files),
        conversationRepositoryProvider.overrideWithValue(
          ConversationRepositoryImpl(db),
        ),
      ],
    );
    addTearDown(container.dispose);

    await container.read(runtimeDelegationRunnerProvider.future);

    expect(failures(), hasLength(1));
  });

  test('the post-sync reconcile groups a synced folder chat', () async {
    final folder = await insertTestFolder(db, name: 'Old folder');
    final chat = await insertTestConversation(db, folderId: folder.id);
    final container = ProviderContainer(
      overrides: [
        runtimeV2DataMigratorProvider.overrideWith(
          (ref) async =>
              RuntimeV2DataMigrator(db, files, DriftMemoryRepository(db)),
        ),
      ],
    );
    addTearDown(container.dispose);

    await container.read(runtimeV2PostSyncReconcileProvider)();

    final row = await (db.select(
      db.conversations,
    )..where((t) => t.id.equals(chat.id))).getSingle();
    expect(row.projectId, isNotNull);
  });

  test('the post-sync reconcile never throws into the sync hook', () async {
    final container = ProviderContainer(
      overrides: [
        runtimeV2DataMigratorProvider.overrideWith(
          (ref) async => throw StateError('workspace unavailable'),
        ),
      ],
    );
    addTearDown(container.dispose);

    await container.read(runtimeV2PostSyncReconcileProvider)();

    expect(failures(), hasLength(1));
  });
}
