// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/built_in_prompts.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/settings/data/repositories/system_prompt_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/facade/turn_bootstrap.dart'
    show ConversationPersonalityResolver, WorkspaceIdentityService;
import 'package:unboundchat/services/agent/runtime/identity/persona_migration.dart';

import '../../../../../helpers/test_data_builders.dart';
import '../../../../../helpers/test_database.dart';

class _Files extends Fake
    implements WorkspaceFileStore, WorkspaceSnapshotReader {
  String? soul;
  int writes = 0;

  @override
  Future<WorkspaceTextRevision> readTextSnapshot(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    String? expectedFileUuid,
    int? expectedRevision,
    int? historicalRevision,
    void Function()? checkCurrent,
  }) async {
    checkCurrent?.call();
    final value = soul;
    if (value == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    final entry = _entry(path);
    if ((expectedFileUuid != null && expectedFileUuid != entry.fileUuid) ||
        (expectedRevision != null && expectedRevision != entry.revision) ||
        historicalRevision != null) {
      throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
    }
    return WorkspaceTextRevision(
      entry: entry,
      headRevision: entry.revision,
      source: WorkspaceSnapshotSource.physicalVerified,
      text: value,
    );
  }

  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async => soul == null ? null : _entry(path);

  @override
  Future<WorkspaceTextPage> readText(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int offset = 1,
    int limit = 500,
    Future<void>? cancellationSignal,
    void Function()? checkCurrent,
  }) async => WorkspaceTextPage(
    entry: _entry(path),
    text: soul!,
    startLine: 1,
    endLine: 1,
    totalLines: 1,
    truncated: false,
  );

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
    soul = content;
    writes++;
    return _entry(path);
  }

  WorkspaceEntry _entry(WorkspacePath path) => WorkspaceEntry(
    fileUuid: 'soul',
    path: path,
    kind: WorkspaceEntryKind.file,
    sizeBytes: soul!.length,
    revision: 1,
    updatedAt: DateTime.utc(2026),
  );
}

ConversationPersonalityResolver _personalityResolver(AppDatabase db) =>
    ConversationPersonalityResolver(
      (id) => (db.select(
        db.conversations,
      )..where((c) => c.id.equals(id))).getSingleOrNull(),
      SystemPromptRepository(db).getPromptById,
    );

void main() {
  late AppDatabase db;
  late _Files files;
  setUp(() {
    db = createTestDatabase();
    files = _Files();
  });
  tearDown(() => db.close());

  test('SOUL read returns null when absent and text when present', () async {
    final identity = WorkspaceIdentityService(files);
    expect(await identity.soulDocument(), isNull);
    files.soul = '  Be kind.  ';
    expect(await identity.soulDocument(), '  Be kind.  ');
  });

  test('personality resolves the selected visible row only', () async {
    final prompt = await (db.select(
      db.systemPrompts,
    )..where((p) => p.builtInKey.equals('concise'))).getSingle();
    final chat = await insertTestConversation(db);
    await (db.update(db.conversations)..where((c) => c.id.equals(chat.id)))
        .write(ConversationsCompanion(systemPromptId: Value(prompt.id)));
    final resolver = _personalityResolver(db);
    expect((await resolver.forConversation(chat.id))?.name, 'Concise');
    await (db.update(db.systemPrompts)..where((p) => p.id.equals(prompt.id)))
        .write(SystemPromptsCompanion(hiddenAt: Value(DateTime.now())));
    expect(await resolver.forConversation(chat.id), isNull);
  });

  test('production resolver drops hidden and deleted prompts', () async {
    final repository = SystemPromptRepository(db);
    final conversations = <int, Conversation>{};
    final resolver = ConversationPersonalityResolver(
      (id) async =>
          conversations[id] ??
          await (db.select(
            db.conversations,
          )..where((c) => c.id.equals(id))).getSingleOrNull(),
      repository.getPromptById,
    );
    final prompt = await (db.select(
      db.systemPrompts,
    )..where((p) => p.builtInKey.equals('concise'))).getSingle();
    final chat = await insertTestConversation(db);
    await (db.update(db.conversations)..where((c) => c.id.equals(chat.id)))
        .write(ConversationsCompanion(systemPromptId: Value(prompt.id)));
    expect((await resolver.forConversation(chat.id))?.name, 'Concise');

    // A chat pinned to a prompt the persona migration later retired falls
    // back to SOUL alone.
    await (db.update(db.systemPrompts)..where((p) => p.id.equals(prompt.id)))
        .write(SystemPromptsCompanion(hiddenAt: Value(DateTime.now())));
    expect(await resolver.forConversation(chat.id), isNull);
    expect(await _personalityResolver(db).forConversation(chat.id), isNull);

    await (db.update(db.systemPrompts)..where((p) => p.id.equals(prompt.id)))
        .write(const SystemPromptsCompanion(hiddenAt: Value(null)));
    await (db.update(db.conversations)..where((c) => c.id.equals(chat.id)))
        .write(const ConversationsCompanion(isDeleted: Value(true)));
    expect(await resolver.forConversation(chat.id), isNull);
  });

  test('malformed legacy settings mark the migration failed', () async {
    final migration = PersonaToIdentityMigration(db, files);
    await expectLater(
      migration.run(legacySettingsJson: '{"persona": "Old'),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          'persona_legacy_settings_malformed',
        ),
      ),
    );
    final ledger =
        await (db.select(db.appDataMigrations)..where(
              (m) => m.migrationKey.equals(
                PersonaToIdentityMigration.migrationKey,
              ),
            ))
            .getSingle();
    expect(ledger.status, 'failed');
    expect(files.writes, 0);
    // The next attempt with readable settings completes.
    expect(
      await migration.run(legacySettingsJson: jsonEncode({'persona': 'Old'})),
      isTrue,
    );
    expect(files.soul, 'Old');
  });

  test(
    'migration seeds custom voice, hides workflows, keeps rows and reruns safely',
    () async {
      final before = await db.select(db.systemPrompts).get();
      final migration = PersonaToIdentityMigration(db, files);
      expect(
        await migration.run(
          legacySettingsJson: jsonEncode({'persona': 'My voice'}),
        ),
        isTrue,
      );
      expect(files.soul, 'My voice');
      expect(files.writes, 1);
      final after = await db.select(db.systemPrompts).get();
      expect(after.length, before.length);
      for (final row in after) {
        expect(row.syncId, before.singleWhere((p) => p.id == row.id).syncId);
        expect(
          row.hiddenAt != null,
          retiredAgentPersonaKeys.contains(row.builtInKey),
        );
      }
      expect(
        (await SystemPromptRepository(db).getBuiltInPrompts()).any(
          (p) => retiredAgentPersonaKeys.contains(p.builtInKey),
        ),
        isFalse,
      );
      expect(
        await migration.run(
          legacySettingsJson: jsonEncode({'persona': 'Other'}),
        ),
        isFalse,
      );
      expect(files.writes, 1);
    },
  );

  test('a retired default is cleared, leaving the fresh-install None '
      'default, and the change is queued for settings sync', () async {
    final coder = await (db.select(
      db.systemPrompts,
    )..where((p) => p.builtInKey.equals('coder'))).getSingle();
    await (db.update(db.systemPrompts)..where((p) => p.id.equals(coder.id)))
        .write(const SystemPromptsCompanion(isDefault: Value(true)));

    await PersonaToIdentityMigration(db, files).run();

    final hidden = await (db.select(
      db.systemPrompts,
    )..where((p) => p.id.equals(coder.id))).getSingle();
    expect(hidden.hiddenAt, isNotNull);
    expect(hidden.isDefault, isFalse);
    expect(hidden.pendingSync, isTrue);
    expect(hidden.localRevision, coder.localRevision + 1);
    expect(
      await (db.select(
        db.systemPrompts,
      )..where((p) => p.isDefault.equals(true))).get(),
      isEmpty,
    );
    final repository = SystemPromptRepository(db);
    expect(await repository.getDefaultPrompt(), isNull);
    final document = await repository.exportPromptsDocument();
    final state = (document['builtInStates'] as List)
        .cast<Map<String, dynamic>>()
        .singleWhere((entry) => entry['builtInKey'] == 'coder');
    expect(state['isDefault'], isFalse);
  });

  test('a visible default survives the migration', () async {
    final concise = await (db.select(
      db.systemPrompts,
    )..where((p) => p.builtInKey.equals('concise'))).getSingle();
    await (db.update(db.systemPrompts)..where((p) => p.id.equals(concise.id)))
        .write(const SystemPromptsCompanion(isDefault: Value(true)));

    await PersonaToIdentityMigration(db, files).run();

    expect(
      (await SystemPromptRepository(db).getDefaultPrompt())?.id,
      concise.id,
    );
  });

  test('edited Assistant seeds SOUL unless SOUL already exists', () async {
    final assistant = await (db.select(
      db.systemPrompts,
    )..where((p) => p.builtInKey.equals('assistant'))).getSingle();
    await (db.update(db.systemPrompts)..where((p) => p.id.equals(assistant.id)))
        .write(const SystemPromptsCompanion(content: Value('Edited identity')));
    final migration = PersonaToIdentityMigration(db, files);
    await migration.run(legacySettingsJson: null);
    expect(files.soul, 'Edited identity');
  });

  test('migration preserves a user-authored SOUL document', () async {
    files.soul = 'Keep this identity';
    final migration = PersonaToIdentityMigration(db, files);
    await migration.run(
      legacySettingsJson: jsonEncode({'persona': 'Old voice'}),
    );
    expect(files.soul, 'Keep this identity');
    expect(files.writes, 0);
  });

  test('private and SSH target override keys round-trip', () {
    final override = AgentChatSettingsOverride(
      privateChat: true,
      sshActiveTargetId: 'pc-1',
    );
    final decoded = AgentChatSettingsOverride.fromJson(override.toJson());
    expect(decoded.privateChat, isTrue);
    expect(decoded.sshActiveTargetId, 'pc-1');
    expect(decoded.copyWith(clearPrivateChat: true).privateChat, isNull);
  });
}
