// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/migration/runtime_v2_data_migrator.dart';

import '../../../../../helpers/test_database.dart';

class _Files implements WorkspaceFileStore, WorkspaceMigrationPublisher {
  final text = <String, String>{};
  final revisionNumbers = <String, int>{};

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
      revision: revisionNumbers[key]!,
      updatedAt: DateTime.utc(2026),
    );
  }

  @override
  Future<WorkspaceTextPage> readText(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int offset = 1,
    int limit = 500,
    Future<void>? cancellationSignal,
    void Function()? checkCurrent,
  }) async {
    final entry = (await stat(scope, path))!;
    return WorkspaceTextPage(
      entry: entry,
      text: text[_key(scope, path)]!,
      startLine: 1,
      endLine: 1,
      totalLines: 1,
      truncated: false,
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
    expect(actor, WorkspaceActor.migration);
    final key = _key(scope, path);
    if (expectedRevision != null) {
      expect(revisionNumbers[key], expectedRevision);
    }
    text[key] = content;
    revisionNumbers[key] = (revisionNumbers[key] ?? 0) + 1;
    return (await stat(scope, path))!;
  }

  @override
  Future<WorkspaceEntry> writeMigrationText(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required Object database,
    required Future<void> Function() acknowledge,
    required WorkspaceFileExpectation expectation,
    String? mimeType,
  }) async {
    final entry = await writeText(
      scope,
      path,
      content,
      actor: WorkspaceActor.migration,
      expectation: expectation,
      expectedRevision: expectation.revision,
      mimeType: mimeType,
    );
    await acknowledge();
    return entry;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('task rows move to Tasks without losing their sync id', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final files = _Files();
    await db.customStatement(
      "INSERT INTO agent_memories (memory_uuid,type,title,summary,details_json,scope,sync_id) "
      "VALUES ('11111111-1111-4111-8111-111111111111','task','Pay bill','Tomorrow',"
      "'{\"due_at\":\"2026-10-01T09:00:00Z\"}','global','task-sync')",
    );
    final migrator = RuntimeV2DataMigrator(
      db,
      files,
      DriftMemoryRepository(db),
    );
    await migrator.runPending();
    await migrator.runPending();
    final tasks = await db.select(db.tasks).get();
    expect(tasks, hasLength(1));
    expect(tasks.single.title, 'Pay bill');
    expect(tasks.single.syncId, 'task-sync');
    expect(
      tasks.single.legacyMemoryUuid,
      '11111111-1111-4111-8111-111111111111',
    );
    expect(
      (await db.select(db.agentMemories).get()).single.status.name,
      'archived',
    );
  });

  test('records move to tracker CSV with source rows kept', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final files = _Files();
    await db.customStatement(
      "INSERT INTO agent_memories (memory_uuid,type,title,summary,details_json,scope,source_label,sync_id) "
      "VALUES ('record-1','record','Lunch','Soup',"
      "'{\"category\":\"meals\",\"data\":{\"food\":\"Soup\",\"cost\":5}}',"
      "'global','meals','record-sync')",
    );
    final migrator = RuntimeV2DataMigrator(
      db,
      files,
      DriftMemoryRepository(db),
    );
    await migrator.runPending();
    await migrator.runPending();
    expect(files.text['0:/home/trackers/meals.csv'], contains('Soup'));
    final source = (await db.select(db.agentMemories).get()).single;
    expect(source.syncId, 'record-sync');
    expect(source.status.name, 'archived');
  });

  test('existing tracker keeps one header and both data rows', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final files = _Files();
    files.text['0:/home/trackers/meals.csv'] =
        'date,food\r\n2026-09-01,Soup\r\n';
    files.revisionNumbers['0:/home/trackers/meals.csv'] = 1;
    await db.customStatement(
      "INSERT INTO agent_memories (memory_uuid,type,title,summary,details_json,scope,source_label) "
      "VALUES ('record-2','record','Dinner','Rice',"
      "'{\"category\":\"meals\",\"data\":{\"date\":\"2026-09-02\",\"food\":\"Rice\"}}',"
      "'global','meals')",
    );
    await RuntimeV2DataMigrator(
      db,
      files,
      DriftMemoryRepository(db),
    ).runPending();
    expect(
      files.text['0:/home/trackers/meals.csv'],
      'date,food\r\n2026-09-01,Soup\r\n2026-09-02,Rice\r\n',
    );
  });

  test('project notes and archive keep text; MEMORY gets one seed', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final files = _Files();
    await db.customStatement("INSERT INTO projects (name) VALUES ('p')");
    await db.customStatement(
      "INSERT INTO agent_memories (memory_uuid,type,title,summary,details_json,scope,project_id,sync_id) "
      "VALUES ('project-1','decision','Local','Use local','Keep exact note','project',1,'project-memory-sync')",
    );
    await db.customStatement(
      "INSERT INTO agent_memories (memory_uuid,type,title,summary,details_json,scope,sync_id) "
      "VALUES ('global-1','preference','Style','Short answers','Keep exact text','global','global-memory-sync')",
    );
    final memory = DriftMemoryRepository(db);
    final migrator = RuntimeV2DataMigrator(db, files, memory);
    await migrator.runPending();
    await migrator.runPending();
    expect(files.text['1:/project/AGENTS.md'], contains('## Notes'));
    expect(files.text['1:/project/AGENTS.md'], contains('Keep exact note'));
    expect(
      files.text['0:/home/memory-archive.md'],
      contains('Keep exact text'),
    );
    expect((await memory.loadState()).memoryEntries, hasLength(1));
    expect((await db.select(db.agentMemories).get()).length, 3);
    final old = (await db.select(db.agentMemories).get())
        .where((row) => row.syncId != null)
        .toList();
    expect(
      old.map((row) => row.syncId),
      containsAll(['project-memory-sync', 'global-memory-sync']),
    );
  });

  test('project note joins the existing Notes section once', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final files = _Files();
    files.text['1:/project/AGENTS.md'] = '# Project\n\n## Notes\n\nOld note\n';
    files.revisionNumbers['1:/project/AGENTS.md'] = 1;
    await db.customStatement("INSERT INTO projects (name) VALUES ('p')");
    await db.customStatement(
      "INSERT INTO agent_memories (memory_uuid,type,title,summary,scope,project_id) "
      "VALUES ('project-2','decision','Local','New note','project',1)",
    );
    final migrator = RuntimeV2DataMigrator(
      db,
      files,
      DriftMemoryRepository(db),
    );
    await migrator.runPending();
    await migrator.runPending();
    final note = files.text['1:/project/AGENTS.md']!;
    expect(
      RegExp(r'^## Notes$', multiLine: true).allMatches(note),
      hasLength(1),
    );
    expect(note, contains('Old note'));
    expect(note, contains('New note'));
  });
}
