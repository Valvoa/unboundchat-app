// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import '../../../helpers/service_failure_logs.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/export/agent_log_export.dart';
import 'package:unboundchat/services/export/agent_log_export_source.dart';

class _Reader implements AgentTraceReader {
  final rows = <AgentTraceRecord>[];
  @override
  Future<List<AgentTraceRecord>> forRun(String runId) async =>
      rows.where((r) => r.runId == runId).toList();
  @override
  Future<List<AgentTraceRecord>> forConversation(String conversationId) async =>
      rows.where((r) => r.conversationId == conversationId).toList();
}

class _Files implements WorkspaceFileStore {
  final reads = <String>[];
  WorkspaceEntry entry(WorkspacePath path, {bool directory = false}) =>
      WorkspaceEntry(
        fileUuid: path.display,
        path: path,
        kind: directory
            ? WorkspaceEntryKind.directory
            : WorkspaceEntryKind.file,
        sizeBytes: 100,
        revision: 1,
        updatedAt: DateTime.utc(2026, 10, 18),
      );
  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async => entry(path, directory: true);
  @override
  Future<List<WorkspaceEntry>> list(
    WorkspaceScopeBinding scope,
    WorkspacePath dir, {
    bool recursive = false,
    int limit = 500,
  }) async => [
    entry(WorkspacePath.parse('/chat/.tool_results/selected.txt')),
    entry(WorkspacePath.parse('/chat/.tool_results/other.txt')),
  ];
  @override
  Future<Uint8List> readBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = 26214400,
  }) async {
    reads.add(path.display);
    return Uint8List.fromList(utf8.encode('saved output'));
  }

  @override
  Future<WorkspaceTextPage> readText(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int offset = 1,
    int limit = 500,
    Future<void>? cancellationSignal,
    void Function()? checkCurrent,
  }) async =>
      throw StateError('Spill text decoding belongs on the export isolate');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _PagedFiles extends _Files {
  @override
  Future<Uint8List> readBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = 26214400,
  }) async {
    reads.add(path.display);
    return Uint8List.fromList(
      utf8.encode('${List.filled(2000, 'line').join('\n')}\nsecond page'),
    );
  }
}

class _BudgetFiles extends _Files {
  final requestedLimits = <int>[];
  @override
  Future<List<WorkspaceEntry>> list(
    WorkspaceScopeBinding scope,
    WorkspacePath dir, {
    bool recursive = false,
    int limit = 500,
  }) async => [
    for (var i = 0; i < 200; i++)
      WorkspaceEntry(
        fileUuid: '$i',
        path: WorkspacePath.parse('/chat/.tool_results/$i.txt'),
        kind: WorkspaceEntryKind.file,
        sizeBytes: i == 0 ? 5 * 1024 * 1024 : 65000,
        revision: 1,
        updatedAt: DateTime.utc(2026),
      ),
  ];
  @override
  Future<Uint8List> readBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = 26214400,
  }) async {
    requestedLimits.add(maxBytes);
    return Uint8List(65000);
  }
}

class _GrowingFiles extends _Files {
  @override
  Future<Uint8List> readBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = 26214400,
  }) async => throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
}

void main() {
  late AppDatabase db;
  late _Reader reader;
  late AgentLogExportSource source;
  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    reader = _Reader();
    source = AgentLogExportSource(
      db,
      reader,
      () => throw StateError('unused file store'),
    );
  });
  tearDown(() => db.close());

  test(
    'spill admission bounds each read and aggregate snapshot with omissions',
    () async {
      final logs = captureServiceFailureLogs();
      final files = _BudgetFiles();
      final snapshot = <String, Object?>{
        '_conversationId': 1,
        '_wholeChat': true,
        'runs': <Object>[],
        'gaps': <String>[],
      };
      final spills = await AgentLogExportSource(
        db,
        reader,
        () async => files,
      ).spills(snapshot);
      expect(
        files.requestedLimits,
        everyElement(lessThanOrEqualTo(64 * 1024 + 512)),
      );
      expect(
        spills.fold<int>(0, (n, s) => n + (s['content'] as Uint8List).length),
        lessThanOrEqualTo(8 * 1024 * 1024),
      );
      expect(spills.length, lessThan(199));
      expect(snapshot['gaps'].toString(), contains('omitted'));
      expect(logs.join(), contains('agent.log_export.degraded'));
    },
  );

  test(
    'a spill growing after listing is explicitly omitted and logged',
    () async {
      final logs = captureServiceFailureLogs();
      final snapshot = <String, Object?>{
        '_conversationId': 1,
        '_wholeChat': true,
        'runs': <Object>[],
        'gaps': <String>[],
      };
      final spills = await AgentLogExportSource(
        db,
        reader,
        () async => _GrowingFiles(),
      ).spills(snapshot);
      expect(spills, isEmpty);
      expect(snapshot['gaps'].toString(), contains('2 saved results omitted'));
      expect(logs.join(), contains('phase=spill_admission'));
      expect(logs.join(), contains('errorCode=workspace_too_large'));
    },
  );

  test('full spills continue past the first workspace text page', () async {
    final files = _PagedFiles();
    final snapshot = <String, Object?>{
      '_conversationId': 1,
      '_wholeChat': false,
      'gaps': <String>[],
      'runs': [
        {
          'records': [
            {'callId': 'selected'},
          ],
        },
      ],
    };
    final results = await AgentLogExportSource(
      db,
      reader,
      () async => files,
    ).spills(snapshot);
    expect(results.single['content'], isA<Uint8List>());
    final zip = ZipDecoder().decodeBytes(
      buildAgentLogZip({
        'runs': [],
        'spills': results,
        'includeFullContent': true,
      }),
    );
    expect(
      utf8.decode(zip.findFile('tool_results/1.txt')!.content as List<int>),
      contains('second page'),
    );
  });

  test(
    'single run reads only its spills; whole chat reads all saved results',
    () async {
      final files = _Files();
      final fileSource = AgentLogExportSource(db, reader, () async => files);
      final snapshot = <String, Object?>{
        '_conversationId': 1,
        '_wholeChat': false,
        'runs': [
          {
            'records': [
              {'callId': 'selected'},
            ],
          },
        ],
      };
      final selectedSpills = await fileSource.spills(snapshot);
      expect(selectedSpills.length, 1);
      expect(selectedSpills.single['callId'], 'selected');
      expect(files.reads, ['/chat/.tool_results/selected.txt']);
      files.reads.clear();
      snapshot['_wholeChat'] = true;
      expect((await fileSource.spills(snapshot)).length, 2);
      expect(files.reads, [
        '/chat/.tool_results/selected.txt',
        '/chat/.tool_results/other.txt',
      ]);
    },
  );

  test(
    'chat includes scheduled and child runs, excludes other chats',
    () async {
      final chat = await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Chat'));
      Future<int> run(String name, {int? parent, int? conversation}) => db
          .into(db.agentRuns)
          .insert(
            AgentRunsCompanion.insert(
              title: name,
              query: 'query',
              status: AgentRunStatus.completed,
              syncId: Value(name),
              parentRunId: Value(parent),
              conversationId: Value(conversation),
            ),
          );
      final parent = await run('root', conversation: chat);
      final child = await run('child', parent: parent);
      await run('other');
      final scheduled = await run('scheduled');
      final job = await db
          .into(db.agentScheduleJobs)
          .insert(
            AgentScheduleJobsCompanion.insert(
              jobUuid: '00000000-0000-4000-8000-000000000001',
              prompt: 'task',
              scheduleExpr: '1h',
              scheduleKind: 'interval',
              timeZone: 'UTC',
              conversationId: Value(chat),
            ),
          );
      await db
          .into(db.agentScheduleOccurrences)
          .insert(
            AgentScheduleOccurrencesCompanion.insert(
              jobId: job,
              dueAt: DateTime.utc(2026, 10, 18),
              status: 'completed',
              runId: Value(scheduled),
            ),
          );
      final snapshot = await source.load(conversationId: chat);
      expect((snapshot['runs'] as List).map((r) => r['id']).toSet(), {
        'root',
        'child',
        'scheduled',
      });
      final one = await source.load(runId: parent);
      expect((one['runs'] as List).map((r) => r['id']).toSet(), {
        'root',
        'child',
      });
      final childOnly = await source.load(runId: child);
      expect(childOnly['_conversationId'], chat);
      expect((childOnly['runs'] as List).map((r) => r['id']), ['child']);
      final scheduledOnly = await source.load(runId: scheduled);
      expect(scheduledOnly['_conversationId'], chat);
    },
  );

  test('reader traces and saved transcript complement each other', () async {
    final chat = await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: 'Chat',
            syncId: const Value('chat-sync'),
          ),
        );
    final run = await db
        .into(db.agentRuns)
        .insert(
          AgentRunsCompanion.insert(
            title: 'Turn',
            query: 'question',
            status: AgentRunStatus.completed,
            conversationId: Value(chat),
            syncId: const Value('run-sync'),
          ),
        );
    final session = await db
        .into(db.agentSessions)
        .insert(
          AgentSessionsCompanion.insert(
            sessionUuid: '00000000-0000-4000-8000-000000000002',
            kind: 'chat',
            conversationId: Value(chat),
          ),
        );
    await db
        .into(db.agentSessionMessages)
        .insert(
          AgentSessionMessagesCompanion.insert(
            sessionId: session,
            seq: 1,
            role: 'assistant',
            kind: 'normal',
            contentJson: '[{"type":"text","text":"Saved final answer"}]',
            turnRunId: Value(run),
          ),
        );
    reader.rows.add(
      AgentTraceRecord(
        runId: 'run-sync',
        conversationId: 'chat-sync',
        seq: 1,
        at: DateTime.utc(2026, 10, 18),
        elapsedMs: 0,
        kind: AgentTraceKind.runStarted,
        data: const {'model': 'trace-model'},
      ),
    );
    final snapshot = await source.load(conversationId: chat);
    final zip = ZipDecoder().decodeBytes(buildAgentLogZip(snapshot));
    String member(String name) =>
        utf8.decode(zip.findFile(name)!.content as List<int>);
    expect(member('report.md'), contains('Saved final answer'));
    expect(member('manifest.json'), contains('trace-model'));
    expect(
      member(
        'trace.jsonl',
      ).split('\n').where((l) => l.contains('runStarted')).length,
      1,
    );
  });

  test(
    'single run follows child trace links when old run rows are gone',
    () async {
      final run = await db
          .into(db.agentRuns)
          .insert(
            AgentRunsCompanion.insert(
              title: 'Parent',
              query: 'question',
              status: AgentRunStatus.completed,
              syncId: const Value('root'),
            ),
          );
      reader.rows.addAll([
        AgentTraceRecord(
          runId: 'root',
          seq: 1,
          at: DateTime.utc(2026, 10, 18),
          elapsedMs: 0,
          kind: AgentTraceKind.childRun,
          data: const {'childRunId': 'trace-child'},
        ),
        AgentTraceRecord(
          runId: 'trace-child',
          parentRunId: '$run',
          seq: 1,
          at: DateTime.utc(2026, 10, 18),
          elapsedMs: 0,
          kind: AgentTraceKind.runStarted,
        ),
      ]);
      final snapshot = await source.load(runId: run);
      expect((snapshot['runs'] as List).map((r) => r['id']).toSet(), {
        'root',
        'trace-child',
      });
      expect((snapshot['runs'] as List).last['parentRunId'], 'root');
    },
  );
}
