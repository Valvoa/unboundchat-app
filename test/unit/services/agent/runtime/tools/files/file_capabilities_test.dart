// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'dart:convert';
import 'dart:async';
import 'dart:isolate';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/data/workspace_text_reader.dart';
import 'package:unboundchat/services/document/agent_document_service.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/file_capabilities.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/file_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/file_read_consumption.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';

import '../../../../../../helpers/test_database.dart';

class _Model extends Fake implements UnifiedModel {}

class _State implements ToolAdapterState {
  final values = <String, Object?>{};
  @override
  Object? read(String key) => values[key];
  @override
  Future<void> write(String key, Object? value) async => values[key] = value;
}

class _PersistedState implements ToolAdapterState {
  _PersistedState(this.sessions, this.id, this.values);
  final DriftSessionStore sessions;
  final int id;
  final Map<String, Object?> values;
  @override
  Object? read(String key) => values[key];
  @override
  Future<void> write(String key, Object? value) async {
    await sessions.patchSession(
      id,
      AgentSessionStatePatch(stateUpdates: {key: value}),
    );
    values[key] = value;
  }
}

class _Kernel implements KernelInvoker {
  _Kernel(this.invoke);
  final Future<AgentCapabilityResult> Function(String, Map<String, dynamic>)
  invoke;
  @override
  Future<KernelInvocationResult> call(
    String name,
    Map<String, Object?> args,
  ) async {
    final result = await invoke(name, Map<String, dynamic>.from(args));
    return KernelInvocationResult(
      kernelName: name,
      result: result,
      dispatched: true,
      purity: name.endsWith('read_file') || name.endsWith('search_files')
          ? AgentCapabilityPurity.pureRead
          : AgentCapabilityPurity.sideEffecting,
    );
  }

  @override
  AgentPermissionDecision preview(String name, Map<String, Object?> args) =>
      AgentPermissionDecision.allow;
}

// Exercises the pre-cache store path through the same tool formatting.
class _UncachedStore extends Fake implements WorkspaceFileStore {
  _UncachedStore(this.inner);
  final WorkspaceFileStore inner;

  @override
  Future<WorkspaceTextPage> readText(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int offset = 1,
    int limit = 500,
    Future<void>? cancellationSignal,
    void Function()? checkCurrent,
  }) => inner.readText(
    scope,
    path,
    offset: offset,
    limit: limit,
    cancellationSignal: cancellationSignal,
    checkCurrent: checkCurrent,
  );
}

// Moves a competing publication after the capability's stat and before its
// store publication, exercising the real SQL expectation rather than a fake CAS.
class _CompetingPublication extends Fake implements WorkspaceFileStore {
  _CompetingPublication(this.inner, this.compete);
  final WorkspaceFileStore inner;
  final Future<void> Function() compete;
  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) => inner.stat(scope, path);
  @override
  Future<WorkspaceEntry> writeText(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? expectedRevision,
    int? originRunId,
    String? mimeType,
  }) async {
    await compete();
    return inner.writeText(
      scope,
      path,
      content,
      actor: actor,
      expectation: expectation,
      expectedRevision: expectedRevision,
      originRunId: originRunId,
      mimeType: mimeType,
    );
  }
}

class _CountingTextReader extends WorkspaceTextReader {
  int loads = 0;
  Future<void> Function()? beforeDecode;

  @override
  Future<WorkspaceTextSnapshot> loadBytes(
    WorkspaceEntry entry,
    Uint8List bytes, {
    void Function()? checkCurrent,
    Future<void>? cancellationSignal,
  }) async {
    loads++;
    await beforeDecode?.call();
    return super.loadBytes(
      entry,
      bytes,
      checkCurrent: checkCurrent,
      cancellationSignal: cancellationSignal,
    );
  }
}

void main() {
  late AppDatabase db;
  late AgentRun run;
  late AgentRunRepository runs;
  late DriftWorkspaceFileStore store;
  late InMemoryRuntimeRunContextRegistry contexts;
  late Directory root;

  Future<AgentCapabilityResult> invoke(
    String name,
    Map<String, dynamic> args, {
    bool uncached = false,
  }) {
    return WorkspaceFileCapability(
      name: name,
      store: uncached ? _UncachedStore(store) : store,
      contexts: contexts,
      runs: runs,
    ).execute(
      AgentCapabilityCall(
        run: run,
        name: name,
        arguments: args,
        executionScope: null,
      ),
    );
  }

  setUp(() async {
    db = createTestDatabase();
    addTearDown(db.close);
    await db.customStatement(
      "INSERT INTO conversations (title) VALUES ('chat')",
    );
    await db.customStatement(
      "INSERT INTO agent_runs (conversation_id,title,query,status) "
      "VALUES (1,'run','query','running')",
    );
    run = await (db.select(db.agentRuns)).getSingle();
    runs = AgentRunRepository(db);
    root = Directory('build/workspace-capability-test');
    if (await root.exists()) await root.delete(recursive: true);
    await root.create(recursive: true);
    addTearDown(() => root.delete(recursive: true));
    store = DriftWorkspaceFileStore(
      db,
      WorkspaceStoragePaths(root),
      legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
    );
    contexts = InMemoryRuntimeRunContextRegistry();
    final ledger = SkillReadLedger();
    final now = DateTime.now();
    contexts.bind(
      run.id,
      RuntimeTurnScope(
        run: run,
        session: AgentSessionRecord(
          id: 1,
          sessionUuid: 'session',
          kind: AgentSessionKind.chat,
          compressionCount: 0,
          counters: const SessionNudgeCounters(),
          todos: const [],
          state: const {},
          createdAt: now,
          updatedAt: now,
        ),
        kind: TurnKind.live,
        model: _Model(),
        workspace: const WorkspaceScopeBinding(conversationId: 1),
        token: AgentRunCancellationToken(runId: run.id, syncId: 'test'),
        surface: ToolSurface.empty,
        skillLedger: ledger,
        skillViews: SkillReadSession(ledger),
        memoryApplier: MemoryBatchApplier(),
        trustedUrlFetchHosts: const {},
        attended: true,
        skillActor: SkillActor.foregroundAgent,
        userRequestedSkillEdit: false,
        privateChat: false,
        projectId: null,
        settings: const AgentRuntimeSettings(),
      ),
    );
  });

  test('read_file reuses a large revision across distant slices', () async {
    final reader = _CountingTextReader();
    store = DriftWorkspaceFileStore(
      db,
      WorkspaceStoragePaths(root),
      legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
      reader: reader,
    );
    final scope = contexts.lookup(run.id)!.workspace;
    final path = WorkspacePath.parse('/chat/large.txt');
    // 5,000,000 UTF-8 bytes, 100,000 fixed-width lines, no stored text preview.
    final text = List.generate(
      100000,
      (i) => '${(i + 1).toString().padLeft(6, '0')} ${'x' * 42}',
    ).join('\n');
    await store.writeBytes(
      scope,
      path,
      Uint8List.fromList(utf8.encode('$text\n')),
      mimeType: 'text/plain',
      actor: WorkspaceActor.user,
    );
    final measurements = <int, List<int>>{};
    int? coldLoads;
    for (var round = 0; round < 6; round++) {
      for (final offset in [1, 50001, 99901]) {
        final clock = Stopwatch()..start();
        final result = await invoke('v2_read_file', {
          'path': path.display,
          'offset': offset,
          'limit': 100,
        });
        clock.stop();
        coldLoads ??= reader.loads;
        expect(result.hasError, isFalse);
        expect(result.data['total_lines'], 100001);
        expect(
          result.data['content'],
          startsWith('$offset|${offset.toString().padLeft(6, '0')} '),
        );
        if (round > 0) {
          measurements
              .putIfAbsent(offset, () => [])
              .add(clock.elapsedMicroseconds);
        } else if (offset == 1) {
          // Measurement only. The cost assertion below uses full-load counts.
          // ignore: avoid_print
          print('SLICE cold_us=${clock.elapsedMicroseconds}');
        }
      }
    }
    expect(coldLoads, 1, reason: 'The first slice must decode only once');
    for (final entry in measurements.entries) {
      final samples = entry.value..sort();
      // ignore: avoid_print
      print(
        'SLICE offset=${entry.key} median_us=${samples[2]} samples_us=$samples',
      );
    }
    expect(
      reader.loads,
      coldLoads,
      reason: 'Only the first slice may decode the revision',
    );
  });

  for (final lineCount in [400, 100000]) {
    test('slice benchmark $lineCount lines', () async {
      final scope = contexts.lookup(run.id)!.workspace;
      final path = WorkspacePath.parse('/chat/benchmark.txt');
      await store.writeBytes(
        scope,
        path,
        Uint8List.fromList(
          utf8.encode(
            List.generate(
              lineCount,
              (i) => '${(i + 1).toString().padLeft(6, '0')} ${'x' * 42}\n',
            ).join(),
          ),
        ),
        mimeType: 'text/plain',
        actor: WorkspaceActor.user,
      );
      final measurements = <String, List<int>>{};
      Future<void> measure(String label, bool uncached, int offset) async {
        final clock = Stopwatch()..start();
        final result = await invoke('v2_read_file', {
          'path': path.display,
          'offset': offset,
          'limit': 100,
        }, uncached: uncached);
        clock.stop();
        expect(result.hasError, isFalse);
        expect(result.data['content'], startsWith('$offset|'));
        measurements
            .putIfAbsent(label, () => [])
            .add(clock.elapsedMicroseconds);
      }

      // Discard the first pair to let the VM compile both paths. Interleave
      // paired runs so changing load on the shared machine affects both.
      for (var trial = 0; trial < 8; trial++) {
        store = DriftWorkspaceFileStore(
          db,
          WorkspaceStoragePaths(root),
          legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
        );
        await measure('old_first', true, 1);
        await measure('new_first', false, 1);
        for (final offset in [1, lineCount ~/ 2 + 1, lineCount - 99]) {
          await measure('old_warm_$offset', true, offset);
          await measure('new_warm_$offset', false, offset);
        }
        if (trial == 0) measurements.clear();
      }
      for (final entry in measurements.entries) {
        final values = entry.value..sort();
        // ignore: avoid_print
        print(
          'BENCH bytes=${lineCount * 50} ${entry.key} median_us=${values[values.length ~/ 2]}',
        );
      }
    });
  }

  test(
    'a revision changed during decode is refused before cache insertion',
    () async {
      final reader = _CountingTextReader();
      store = DriftWorkspaceFileStore(
        db,
        WorkspaceStoragePaths(root),
        legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
        reader: reader,
      );
      final scope = contexts.lookup(run.id)!.workspace;
      final path = WorkspacePath.parse('/chat/race.txt');
      await store.writeBytes(
        scope,
        path,
        Uint8List.fromList(utf8.encode('old')),
        mimeType: 'text/plain',
        actor: WorkspaceActor.user,
      );
      reader.beforeDecode = () async {
        reader.beforeDecode = null;
        await store.writeBytes(
          scope,
          path,
          Uint8List.fromList(utf8.encode('new')),
          mimeType: 'text/plain',
          actor: WorkspaceActor.user,
        );
      };
      final stale = await invoke('v2_read_file', {'path': path.display});
      expect(stale.data['error_type'], AppErrorCode.workspaceRevisionConflict);
      final fresh = await invoke('v2_read_file', {'path': path.display});
      expect(fresh.data['content'], '1|new');
      expect(reader.loads, 2);
    },
  );

  test('a write between slices returns the new revision and lines', () async {
    final path = WorkspacePath.parse('/chat/changing.txt');
    final scope = contexts.lookup(run.id)!.workspace;
    await store.writeText(
      scope,
      path,
      'first\nold',
      actor: WorkspaceActor.user,
    );
    final first = await invoke('v2_read_file', {
      'path': path.display,
      'offset': 2,
      'limit': 1,
    });
    expect(first.data['content'], '2|old');
    // Bypass the tool: changes from the user/sync must invalidate on revision too.
    await store.writeText(
      scope,
      path,
      'first\nnew',
      actor: WorkspaceActor.user,
    );
    final second = await invoke('v2_read_file', {
      'path': path.display,
      'offset': 2,
      'limit': 1,
    });
    expect(second.data['content'], '2|new');
    expect(second.data['revision'], 2);
    await invoke('v2_write_file', {
      'path': path.display,
      'content': 'first\nnewest',
      'expected_revision': 2,
      'expected_file_uuid': second.data['file_uuid'],
    });
    final third = await invoke('v2_read_file', {
      'path': path.display,
      'offset': 2,
      'limit': 1,
    });
    expect(third.data['content'], '2|newest');
    expect(third.data['revision'], 3);
  });

  test('changing the account store cannot reuse a turn cache', () async {
    final path = WorkspacePath.parse('/chat/same.txt');
    await store.writeBytes(
      contexts.lookup(run.id)!.workspace,
      path,
      Uint8List.fromList(utf8.encode('first\nsecond')),
      mimeType: 'text/plain',
      actor: WorkspaceActor.user,
    );
    await invoke('v2_read_file', {'path': path.display, 'limit': 1});
    final reader = _CountingTextReader();
    store = DriftWorkspaceFileStore(
      db,
      WorkspaceStoragePaths(root),
      legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
      reader: reader,
    );
    final result = await invoke('v2_read_file', {
      'path': path.display,
      'offset': 2,
      'limit': 1,
    });
    expect(result.data['content'], '2|second');
    expect(reader.loads, 1);
  });

  test('a new turn cannot reuse the previous turn text cache', () async {
    final reader = _CountingTextReader();
    store = DriftWorkspaceFileStore(
      db,
      WorkspaceStoragePaths(root),
      legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
      reader: reader,
    );
    final old = contexts.lookup(run.id)!;
    await store.writeBytes(
      old.workspace,
      WorkspacePath.parse('/chat/turn.txt'),
      Uint8List.fromList(utf8.encode('first\nsecond')),
      mimeType: 'text/plain',
      actor: WorkspaceActor.user,
    );
    await invoke('v2_read_file', {'path': '/chat/turn.txt', 'limit': 1});
    final firstLoads = reader.loads;
    contexts.bind(
      run.id,
      RuntimeTurnScope(
        run: old.run,
        session: old.session,
        kind: old.kind,
        model: old.model,
        workspace: old.workspace,
        token: old.token,
        surface: old.surface,
        skillLedger: old.skillLedger,
        skillViews: old.skillViews,
        memoryApplier: old.memoryApplier,
        trustedUrlFetchHosts: old.trustedUrlFetchHosts,
        attended: old.attended,
        skillActor: old.skillActor,
        userRequestedSkillEdit: old.userRequestedSkillEdit,
        privateChat: old.privateChat,
        projectId: old.projectId,
        settings: old.settings,
      ),
    );
    final result = await invoke('v2_read_file', {
      'path': '/chat/turn.txt',
      'offset': 2,
      'limit': 1,
    });
    expect(result.data['content'], '2|second');
    expect(reader.loads, 2 * firstLoads);
  });

  test(
    'read_file preserves the stored legacy preview and strict UTF-8',
    () async {
      final scope = contexts.lookup(run.id)!.workspace;
      final preview = WorkspacePath.parse('/chat/preview.txt');
      await store.writeText(
        scope,
        preview,
        'original',
        actor: WorkspaceActor.user,
      );
      await db.customStatement(
        "UPDATE workspace_files SET extracted_text='legacy preview' WHERE path='preview.txt'",
      );
      final result = await invoke('v2_read_file', {'path': preview.display});
      expect(result.data['content'], '1|legacy preview');
      await store.writeBytes(
        scope,
        WorkspacePath.parse('/chat/invalid.txt'),
        Uint8List.fromList([0xff, 0xfe]),
        mimeType: 'text/plain',
        actor: WorkspaceActor.user,
      );
      final invalid = await invoke('v2_read_file', {
        'path': '/chat/invalid.txt',
      });
      expect(invalid.data['error_type'], AppErrorCode.workspaceBinaryFile);
    },
  );

  test(
    'read_file preserves directory errors from the workspace reader',
    () async {
      await store.writeText(
        contexts.lookup(run.id)!.workspace,
        WorkspacePath.parse('/chat/folder/file.txt'),
        'text',
        actor: WorkspaceActor.user,
      );
      final nested = await invoke('v2_read_file', {'path': '/chat/folder'});
      final root = await invoke('v2_read_file', {'path': '/chat'});
      expect(nested.data['error_type'], AppErrorCode.workspaceNotFound);
      expect(root.data['error_type'], AppErrorCode.workspaceIsDirectory);
    },
  );

  test('read_file keeps previews for oversized legacy source rows', () async {
    final path = WorkspacePath.parse('/chat/legacy-preview.txt');
    await store.writeText(
      contexts.lookup(run.id)!.workspace,
      path,
      'legacy text preview',
      actor: WorkspaceActor.user,
    );
    // Legacy imported pointers may retain a small preview of a larger source.
    await db.customStatement(
      "UPDATE workspace_files SET size_bytes=30000000 WHERE path='legacy-preview.txt'",
    );
    final result = await invoke('v2_read_file', {'path': path.display});
    expect(result.hasError, isFalse);
    expect(result.data['content'], '1|legacy text preview');
  });

  test('text write ignores an unused empty base64 field', () async {
    final result = await invoke('v2_write_file', {
      'path': '/chat/brief.md',
      'content': 'Research brief',
      'content_base64': '',
    });
    expect(result.hasError, isFalse);
    final read = await invoke('v2_read_file', {'path': '/chat/brief.md'});
    expect(read.data['content'], '1|Research brief');
  });

  test('Stop retires the real PPTX worker through native read_file', () async {
    final generated = await const AgentDocumentService().buildPptx(
      fileName: 'stop.pptx',
      slides: const [AgentDocumentSlideSpec(title: 'Stop', body: '17')],
    );
    final messages = ReceivePort();
    final started = Completer<void>();
    final subscription = messages.listen((message) {
      if (message == 'started') started.complete();
    });
    var exits = 0;
    store = DriftWorkspaceFileStore(
      db,
      WorkspaceStoragePaths(root),
      legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
      reader: WorkspaceTextReader(
        documents: AgentDocumentService(
          officeWorkerProbePort: messages.sendPort,
          officeWorkerTestDelay: const Duration(seconds: 3),
          onOfficeWorkerExited: () => exits++,
        ),
      ),
    );
    final scope = contexts.lookup(run.id)!;
    await store.writeBytes(
      scope.workspace,
      WorkspacePath.parse('/chat/stop.pptx'),
      Uint8List.fromList(generated.bytes),
      mimeType: generated.mimeType,
      actor: WorkspaceActor.agent,
    );
    final reading = invoke('v2_read_file', {'path': '/chat/stop.pptx'});
    // Observe the error immediately so ownership never detaches on a timeout.
    final outcome = reading.then<Object>(
      (result) => result,
      onError: (Object error) => error,
    );
    try {
      await started.future.timeout(const Duration(seconds: 2));
      scope.token.cancel();
      final value = await outcome.timeout(const Duration(seconds: 1));
      expect(value, isA<AgentRunCancelledException>());
      expect(exits, 1);
    } finally {
      await outcome;
      await subscription.cancel();
      messages.close();
    }
  });

  test(
    'native PPTX inflation refusal distinguishes a limit from malformed bytes',
    () async {
      final generated = await const AgentDocumentService().buildPptx(
        fileName: 'large.pptx',
        slides: [AgentDocumentSlideSpec(title: 'Large', body: 'x' * 20000)],
      );
      store = DriftWorkspaceFileStore(
        db,
        WorkspaceStoragePaths(root),
        legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
        reader: const WorkspaceTextReader(
          documents: AgentDocumentService(officeExpansionLimitBytes: 10000),
        ),
      );
      await store.writeBytes(
        contexts.lookup(run.id)!.workspace,
        WorkspacePath.parse('/chat/large.pptx'),
        Uint8List.fromList(generated.bytes),
        mimeType: generated.mimeType,
        actor: WorkspaceActor.agent,
      );
      final result = await invoke('v2_read_file', {'path': '/chat/large.pptx'});
      expect(result.error, AppErrorCode.workspaceTooLarge);
      expect(result.data['error_type'], AppErrorCode.workspaceTooLarge);
    },
  );

  test('binary write ignores an unused empty text field', () async {
    final bytes = [1, 2, 3];
    final result = await invoke('v2_write_file', {
      'path': '/chat/report.xlsx',
      'content': '',
      'content_base64': base64Encode(bytes),
    });
    expect(result.hasError, isFalse);
    final read = await invoke('v2_read_file', {
      'path': '/chat/report.xlsx',
      'encoding': 'base64',
    });
    expect(read.data['content_base64'], base64Encode(bytes));
  });

  test('patch refuses to write extracted docx text back', () async {
    final generated = await const AgentDocumentService().buildDocx(
      fileName: 'a.docx',
      content: 'Hello world',
    );
    const scope = WorkspaceScopeBinding(conversationId: 1);
    final path = WorkspacePath.parse('/chat/a.docx');
    final stored = await store.writeBytes(
      scope,
      path,
      Uint8List.fromList(generated.bytes),
      mimeType: generated.mimeType,
      actor: WorkspaceActor.user,
    );
    final read = await invoke('v2_read_file', {'path': path.display});
    expect(read.data['content'], contains('Hello world'));
    final patch = await invoke('v2_patch', {
      'path': path.display,
      'old_string': 'Hello',
      'new_string': 'Bye',
    });
    expect(patch.hasError, isTrue);
    expect(patch.data['error'], contains('content_base64'));
    final bytes = await store.readBytes(scope, path);
    expect(bytes, generated.bytes);
    expect(utf8.decode(bytes.sublist(0, 2), allowMalformed: true), 'PK');
    expect((await store.stat(scope, path))!.revision, stored.revision);
  });

  test('text write_file refuses to replace an existing xlsx', () async {
    final generated = await const AgentDocumentService().buildXlsx(
      fileName: 'b.xlsx',
      rows: const [
        ['Q3', '42'],
      ],
    );
    const scope = WorkspaceScopeBinding(conversationId: 1);
    final path = WorkspacePath.parse('/chat/b.xlsx');
    final stored = await store.writeBytes(
      scope,
      path,
      Uint8List.fromList(generated.bytes),
      mimeType: generated.mimeType,
      actor: WorkspaceActor.user,
    );
    final read = await invoke('v2_read_file', {'path': path.display});
    expect(read.hasError, isFalse);
    final written = await invoke('v2_write_file', {
      'path': path.display,
      'content': 'x',
      'expected_revision': read.data['revision'],
      'expected_file_uuid': read.data['file_uuid'],
    });
    expect(written.hasError, isTrue);
    expect(written.data['error'], contains('content_base64'));
    expect(await store.readBytes(scope, path), generated.bytes);
    expect((await store.stat(scope, path))!.revision, stored.revision);
  });

  test(
    'conflicting payloads return actionable failure without writing',
    () async {
      final result = await invoke('v2_write_file', {
        'path': '/chat/conflict.txt',
        'content': 'text',
        'content_base64': base64Encode([1, 2, 3]),
      });
      expect(result.hasError, isTrue);
      expect(result.data['error'], contains('exactly one'));
      expect(
        await store.stat(
          const WorkspaceScopeBinding(conversationId: 1),
          WorkspacePath.parse('/chat/conflict.txt'),
        ),
        isNull,
      );
    },
  );

  test('read, patch and search keep one workspace file', () async {
    final written = await invoke('v2_write_file', {
      'path': '/chat/a.txt',
      'content': 'red\nblue',
    });
    expect(written.hasError, isFalse);
    final read = await invoke('v2_read_file', {'path': '/chat/a.txt'});
    expect(read.data['content'], '1|red\n2|blue');
    final patch = await invoke('v2_patch', {
      'path': '/chat/a.txt',
      'old_string': 'blue',
      'new_string': 'green',
    });
    expect(patch.hasError, isFalse);
    final search = await invoke('v2_search_files', {
      'path': '/chat',
      'pattern': 'green',
    });
    expect(search.data['count'], 1);
  });

  test('read_file caps formatted output and continues at next line', () async {
    final lines = List.generate(
      1000,
      (i) => '${i.toString().padLeft(4, '0')}${'x' * 110}',
    );
    await store.writeText(
      const WorkspaceScopeBinding(conversationId: 1),
      WorkspacePath.parse('/chat/long.txt'),
      lines.join('\n'),
      actor: WorkspaceActor.user,
    );
    final first = await invoke('v2_read_file', {'path': '/chat/long.txt'});
    expect((first.data['content'] as String).length, lessThanOrEqualTo(100000));
    expect(first.data['truncated_by'], 'bytes');
    final offset = first.data['next_offset'] as int;
    expect(offset, greaterThan(1));
    final second = await invoke('v2_read_file', {
      'path': '/chat/long.txt',
      'offset': offset,
    });
    expect(second.data['content'], startsWith('$offset|${lines[offset - 1]}'));
  });

  test('read_file points PDFs to the pdf skill', () async {
    await store.writeBytes(
      const WorkspaceScopeBinding(conversationId: 1),
      WorkspacePath.parse('/chat/report.pdf'),
      Uint8List.fromList('%PDF-1.7'.codeUnits),
      mimeType: 'application/pdf',
      actor: WorkspaceActor.user,
    );
    final result = await invoke('v2_read_file', {'path': '/chat/report.pdf'});
    expect(result.data['type'], 'binary_document');
    expect(result.data['skill'], 'pdf');
    expect(result.data['tool'], 'execute_code');
  });

  test('base64 file tools round-trip an XLSX and guard an overwrite', () async {
    final bytes = Uint8List.fromList([0, 1, 254, 255]);
    final path = WorkspacePath.parse('/chat/report.xlsx');
    final first = await invoke('v2_write_file', {
      'path': path.display,
      'content_base64': base64Encode(bytes),
    });
    expect(first.hasError, isFalse);
    final read = await invoke('v2_read_file', {
      'path': path.display,
      'encoding': 'base64',
    });
    expect(read.data['content_base64'], base64Encode(bytes));
    final blocked = await invoke('v2_write_file', {
      'path': path.display,
      'content_base64': base64Encode(bytes),
    });
    expect(blocked.data['stale_write_blocked'], true);
    final updated = await invoke('v2_write_file', {
      'path': path.display,
      'content_base64': base64Encode(Uint8List.fromList([3, 2, 1])),
      'expected_revision': read.data['revision'],
      'expected_file_uuid': read.data['file_uuid'],
    });
    expect(updated.hasError, isFalse);
    expect(
      await store.readBytes(
        const WorkspaceScopeBinding(conversationId: 1),
        path,
      ),
      [3, 2, 1],
    );
  });

  for (final existing in [false, true]) {
    test(
      'atomic write expectation preserves competing publication (existing=$existing)',
      () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final scope = contexts.lookup(run.id)!.workspace;
        final path = WorkspacePath.parse('/chat/race.txt');
        WorkspaceEntry? baseline;
        if (existing) {
          baseline = await store.writeText(
            scope,
            path,
            'original',
            actor: WorkspaceActor.user,
          );
        }
        final competing = _CompetingPublication(store, () async {
          if (existing) {
            await store.delete(scope, path, actor: WorkspaceActor.user);
          }
          await store.writeText(
            scope,
            path,
            'competing',
            actor: WorkspaceActor.user,
          );
        });
        final result =
            await WorkspaceFileCapability(
              name: 'v2_write_file',
              store: competing,
              contexts: contexts,
              runs: runs,
            ).execute(
              AgentCapabilityCall(
                run: run,
                name: 'v2_write_file',
                executionScope: null,
                arguments: {
                  'path': path.display,
                  'content': 'must not publish',
                  if (baseline != null) 'expected_revision': baseline.revision,
                  if (baseline != null) 'expected_file_uuid': baseline.fileUuid,
                },
              ),
            );
        expect(result.hasError, true);
        expect(result.error, AppErrorCode.workspaceRevisionConflict);
        expect((await store.readText(scope, path)).text, 'competing');
        expect(
          lines.join('\n'),
          contains('errorCode=workspace_revision_conflict'),
        );
      },
    );
  }

  for (final binary in [false, true]) {
    test(
      'consumed authority cannot overwrite a replacement at the same revision ($binary)',
      () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final state = _State();
        final family = FileToolFamily();
        Future<ToolExecutionOutcome> tool(
          String name,
          Map<String, Object?> args,
        ) async {
          final result = await family.adapters[name]!.execute(
            ToolInvocationContext(
              toolCallId: 'replacement',
              toolName: name,
              arguments: args,
              rawArguments: '{}',
              turn: contexts.lookup(run.id)!,
              kernel: _Kernel(invoke),
              state: state,
            ),
          );
          await result.onResultConsumed?.call(result.content);
          return result;
        }

        final scope = contexts.lookup(run.id)!.workspace;
        final path = WorkspacePath.parse('/chat/replaced.txt');
        final first = await store.writeText(
          scope,
          path,
          'read A',
          actor: WorkspaceActor.user,
        );
        await tool('read_file', {
          'path': path.display,
          if (binary) 'encoding': 'base64',
        });
        await store.delete(scope, path, actor: WorkspaceActor.user);
        final replacement = await store.writeText(
          scope,
          path,
          'unread B',
          actor: WorkspaceActor.user,
        );
        expect(replacement.revision, first.revision);
        expect(replacement.fileUuid, isNot(first.fileUuid));
        final blocked = await tool('write_file', {
          'path': path.display,
          'content': 'overwrite',
        });
        expect(blocked.content, contains('stale_write_blocked'));
        expect(
          lines.join('\n'),
          contains('errorCode=workspace_revision_conflict'),
        );
        expect((await store.readText(scope, path)).text, 'unread B');
        await tool('read_file', {
          'path': path.display,
          if (binary) 'encoding': 'base64',
        });
        await tool('write_file', {'path': path.display, 'content': 'allowed'});
        expect((await store.readText(scope, path)).text, 'allowed');
      },
    );
  }

  test('base64 read gives the adapter a revision for safe overwrite', () async {
    final state = _State();
    final kernel = _Kernel(invoke);
    Future<ToolExecutionOutcome> tool(
      String name,
      Map<String, Object?> arguments,
    ) async {
      final outcome =
          await FileToolAdapter(name, FileReadConsumptionCoordinator()).execute(
            ToolInvocationContext(
              toolCallId: 'call',
              toolName: name,
              arguments: arguments,
              rawArguments: '{}',
              turn: contexts.lookup(run.id)!,
              kernel: kernel,
              state: state,
            ),
          );
      await outcome.onResultConsumed?.call(outcome.content);
      return outcome;
    }

    final path = WorkspacePath.parse('/chat/data.xlsx');
    await store.writeBytes(
      const WorkspaceScopeBinding(conversationId: 1),
      path,
      Uint8List.fromList([1, 2]),
      mimeType:
          'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      actor: WorkspaceActor.user,
    );
    await tool('read_file', {'path': path.display, 'encoding': 'base64'});
    final written = await tool('write_file', {
      'path': path.display,
      'content_base64': base64Encode([3, 4]),
    });
    expect(written.content, contains('revision'));
    expect(
      await store.readBytes(
        const WorkspaceScopeBinding(conversationId: 1),
        path,
      ),
      [3, 4],
    );
  });

  test('search_files scans after line 2000 and reports another page', () async {
    final lines = List.generate(2005, (i) => i >= 2002 ? 'needle' : 'hay');
    await store.writeText(
      const WorkspaceScopeBinding(conversationId: 1),
      WorkspacePath.parse('/chat/deep.txt'),
      lines.join('\n'),
      actor: WorkspaceActor.user,
    );
    final first = await invoke('v2_search_files', {
      'path': '/chat',
      'pattern': 'needle',
      'limit': 1,
    });
    expect(first.data['count'], 1);
    expect((first.data['matches'] as List).single['line'], 2003);
    expect(first.data['truncated'], isTrue);
    final second = await invoke('v2_search_files', {
      'path': '/chat',
      'pattern': 'needle',
      'limit': 1,
      'offset': first.data['next_offset'],
    });
    expect((second.data['matches'] as List).single['line'], 2004);
  });

  test('search_files groups paths and counts by output mode', () async {
    const scope = WorkspaceScopeBinding(conversationId: 1);
    await store.writeText(
      scope,
      WorkspacePath.parse('/chat/a.txt'),
      'needle\nneedle',
      actor: WorkspaceActor.user,
    );
    await store.writeText(
      scope,
      WorkspacePath.parse('/chat/b.txt'),
      'needle',
      actor: WorkspaceActor.user,
    );
    final files = await invoke('v2_search_files', {
      'path': '/chat',
      'pattern': 'needle',
      'output_mode': 'files_only',
      'limit': 1,
    });
    expect(files.data['files'], ['/chat/a.txt']);
    expect(files.data['next_offset'], 1);
    final counts = await invoke('v2_search_files', {
      'path': '/chat',
      'pattern': 'needle',
      'output_mode': 'count',
    });
    expect(counts.data['counts'], {'/chat/a.txt': 2, '/chat/b.txt': 1});
  });

  test('search_files sorts file names by updated time when asked', () async {
    const scope = WorkspaceScopeBinding(conversationId: 1);
    await store.writeText(
      scope,
      WorkspacePath.parse('/chat/zeta.txt'),
      'old',
      actor: WorkspaceActor.user,
    );
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await store.writeText(
      scope,
      WorkspacePath.parse('/chat/alpha.txt'),
      'new',
      actor: WorkspaceActor.user,
    );
    final result = await invoke('v2_search_files', {
      'path': '/chat',
      'target': 'files',
      'pattern': '*.txt',
      'order': 'modified',
    });
    expect(result.data['files'], ['/chat/alpha.txt', '/chat/zeta.txt']);
  });

  test('multi-file V4A rejects without changing either file', () async {
    const scope = WorkspaceScopeBinding(conversationId: 1);
    for (final name in ['a.txt', 'b.txt']) {
      await store.writeText(
        scope,
        WorkspacePath.parse('/chat/$name'),
        'old',
        actor: WorkspaceActor.user,
      );
    }
    final result = await invoke('v2_patch', {
      'path': '/chat/a.txt',
      'mode': 'patch',
      'patch':
          '*** Begin Patch\n*** Update File: /chat/a.txt\n@@\n-old\n+new\n*** Update File: /chat/b.txt\n@@\n-old\n+new\n*** End Patch',
    });
    expect(result.hasError, isTrue);
    expect(result.error, contains('Multi-file'));
    expect(
      (await store.readText(scope, WorkspacePath.parse('/chat/a.txt'))).text,
      'old',
    );
    expect(
      (await store.readText(scope, WorkspacePath.parse('/chat/b.txt'))).text,
      'old',
    );
  });

  test('V4A applies separate hunks in order', () async {
    const scope = WorkspaceScopeBinding(conversationId: 1);
    final path = WorkspacePath.parse('/chat/hunks.txt');
    await store.writeText(
      scope,
      path,
      'red\nkeep one\nkeep two\nblue',
      actor: WorkspaceActor.user,
    );
    final result = await invoke('v2_patch', {
      'path': path.display,
      'mode': 'patch',
      'patch':
          '*** Begin Patch\n*** Update File: /chat/hunks.txt\n@@\n-red\n+green\n@@\n-blue\n+yellow\n*** End Patch',
    });
    expect(result.hasError, isFalse);
    expect(
      (await store.readText(scope, path)).text,
      'green\nkeep one\nkeep two\nyellow',
    );
  });

  test(
    'write_file refuses an overwrite without a full read revision',
    () async {
      await invoke('v2_write_file', {'path': '/chat/a.txt', 'content': 'old'});
      final blocked = await invoke('v2_write_file', {
        'path': '/chat/a.txt',
        'content': 'new',
      });
      expect(blocked.data['stale_write_blocked'], isTrue);
      expect(
        (await store.readText(
          const WorkspaceScopeBinding(conversationId: 1),
          WorkspacePath.parse('/chat/a.txt'),
        )).text,
        'old',
      );
    },
  );

  test('instruction files create a critical draft before any write', () async {
    final result = await invoke('v2_write_file', {
      'path': '/home/SOUL.md',
      'content': 'identity',
    });
    expect(result.data['status'], 'pending_confirmation');
    expect(result.data['risk_level'], 'critical');
    expect(
      await store.stat(
        const WorkspaceScopeBinding(),
        WorkspacePath.parse('/home/SOUL.md'),
      ),
      isNull,
    );
    final confirmation = await runs.confirmExternalActionDraft(
      runId: run.id,
      draftId: result.data['draft_id'] as String,
      confirmationToken: result.data['confirmation_token'] as String,
    );
    expect(confirmation.applied, isTrue);
    final completed = await invoke('v2_write_file', {
      'path': '/home/SOUL.md',
      'content': 'identity',
      'draft_id': result.data['draft_id'],
      'confirmation_token': result.data['confirmation_token'],
    });
    expect(completed.hasError, isFalse);
    expect(
      (await store.readText(
        const WorkspaceScopeBinding(),
        WorkspacePath.parse('/home/SOUL.md'),
      )).text,
      'identity',
    );
  });

  test('unattended writes to instruction files are refused', () async {
    final old = contexts.lookup(run.id)!;
    contexts.bind(
      run.id,
      RuntimeTurnScope(
        run: old.run,
        session: old.session,
        kind: old.kind,
        model: old.model,
        workspace: old.workspace,
        token: old.token,
        surface: old.surface,
        skillLedger: old.skillLedger,
        skillViews: old.skillViews,
        memoryApplier: old.memoryApplier,
        trustedUrlFetchHosts: old.trustedUrlFetchHosts,
        attended: false,
        skillActor: old.skillActor,
        userRequestedSkillEdit: old.userRequestedSkillEdit,
        privateChat: old.privateChat,
        projectId: old.projectId,
        settings: old.settings,
      ),
    );
    final result = await invoke('v2_write_file', {
      'path': '/home/AGENTS.md',
      'content': 'unsafe',
    });
    expect(result.hasError, isTrue);
    expect(
      await store.stat(
        const WorkspaceScopeBinding(),
        WorkspacePath.parse('/home/AGENTS.md'),
      ),
      isNull,
    );
  });

  test('project paths choose project kernel names', () {
    expect(
      fileKernelName('read_file', WorkspacePath.parse('/project/a')),
      'v2_project_read_file',
    );
    expect(fileKernelName('patch', WorkspacePath.parse('/chat/a')), 'v2_patch');
  });

  test('adapter dispatches a project read to the project kernel', () async {
    final calls = <String>[];
    final outcome =
        await FileToolAdapter(
          'read_file',
          FileReadConsumptionCoordinator(),
        ).execute(
          ToolInvocationContext(
            toolCallId: 'project-read',
            toolName: 'read_file',
            arguments: const {'path': '/project/plan.md'},
            rawArguments: '{}',
            turn: contexts.lookup(run.id)!,
            kernel: _Kernel((name, args) async {
              calls.add(name);
              return AgentCapabilityResult.ok({
                'path': args['path'],
                'content': '1|plan',
                'revision': 1,
                'total_lines': 1,
              });
            }),
            state: _State(),
          ),
        );
    expect(outcome.outcome, SessionToolOutcome.ok);
    expect(calls, ['v2_project_read_file']);
  });

  test('project routing refuses a cross-mount file move', () async {
    final calls = <String>[];
    final outcome =
        await FileToolAdapter(
          'file_manage',
          FileReadConsumptionCoordinator(),
        ).execute(
          ToolInvocationContext(
            toolCallId: 'move',
            toolName: 'file_manage',
            arguments: const {
              'action': 'move',
              'path': '/chat/a.txt',
              'destination': '/project/a.txt',
            },
            rawArguments: '{}',
            turn: contexts.lookup(run.id)!,
            kernel: _Kernel((name, args) async {
              calls.add(name);
              return AgentCapabilityResult.ok({'path': args['destination']});
            }),
            state: _State(),
          ),
        );
    expect(outcome.outcome, SessionToolOutcome.error);
    expect(calls, isEmpty);
  });

  test('instruction approval cannot be replayed for another path', () async {
    final draft = await invoke('v2_write_file', {
      'path': '/home/SOUL.md',
      'content': 'identity',
    });
    final confirmation = await runs.confirmExternalActionDraft(
      runId: run.id,
      draftId: draft.data['draft_id'] as String,
      confirmationToken: draft.data['confirmation_token'] as String,
    );
    expect(confirmation.applied, isTrue);
    final wrongTarget = await invoke('v2_write_file', {
      'path': '/home/ordinary.txt',
      'content': 'identity',
      'draft_id': draft.data['draft_id'],
      'confirmation_token': draft.data['confirmation_token'],
    });
    expect(wrongTarget.hasError, isTrue);
    expect(
      await store.stat(
        const WorkspaceScopeBinding(),
        WorkspacePath.parse('/home/ordinary.txt'),
      ),
      isNull,
    );
  });

  test(
    'adapter records full reads before replacing existing content',
    () async {
      final state = _State();
      final kernel = _Kernel(invoke);
      Future<ToolExecutionOutcome> tool(
        String name,
        Map<String, Object?> args,
      ) async {
        final outcome =
            await FileToolAdapter(
              name,
              FileReadConsumptionCoordinator(),
            ).execute(
              ToolInvocationContext(
                toolCallId: 'call',
                toolName: name,
                arguments: args,
                rawArguments: '{}',
                turn: contexts.lookup(run.id)!,
                kernel: kernel,
                state: state,
              ),
            );
        await outcome.onResultConsumed?.call(outcome.content);
        return outcome;
      }

      await store.writeText(
        const WorkspaceScopeBinding(conversationId: 1),
        WorkspacePath.parse('/chat/a.txt'),
        'first',
        actor: WorkspaceActor.user,
      );
      final blocked = await tool('write_file', {
        'path': '/chat/a.txt',
        'content': 'second',
      });
      expect(blocked.content, contains('stale_write_blocked'));
      await tool('read_file', {'path': '/chat/a.txt'});
      final replaced = await tool('write_file', {
        'path': '/chat/a.txt',
        'content': 'second',
      });
      expect(replaced.content, contains('revision'));
      expect(
        (await store.readText(
          const WorkspaceScopeBinding(conversationId: 1),
          WorkspacePath.parse('/chat/a.txt'),
        )).text,
        'second',
      );
    },
  );
  test(
    'actual state budget failure commits no consumed authority and queue recovers',
    () async {
      final sessions = DriftSessionStore(db);
      final session = await sessions.openChatSession(1);
      final padding = {'padding': 'x' * 65500};
      await sessions.patchSession(
        session.id,
        AgentSessionStatePatch(stateUpdates: padding),
      );
      final state = _PersistedState(
        sessions,
        session.id,
        Map<String, Object?>.from(padding),
      );
      final adapter = FileToolFamily().adapters['read_file']!;
      const path = '/chat/atomic.txt';
      await store.writeText(
        const WorkspaceScopeBinding(conversationId: 1),
        WorkspacePath.parse(path),
        'complete',
        actor: WorkspaceActor.user,
      );
      Future<ToolExecutionOutcome> read() => adapter.execute(
        ToolInvocationContext(
          toolCallId: 'atomic',
          toolName: 'read_file',
          arguments: {'path': path},
          rawArguments: '{}',
          turn: contexts.lookup(run.id)!,
          kernel: _Kernel(invoke),
          state: state,
        ),
      );
      final first = await read();
      expect(state.read('file_reads'), isNull);
      await expectLater(
        first.onResultConsumed!(first.content),
        throwsArgumentError,
      );
      expect(state.read('file_reads'), isNull);
      expect(
        (await sessions.getSession(
          session.id,
        ))!.state.containsKey('file_reads'),
        false,
      );
      await sessions.patchSession(
        session.id,
        const AgentSessionStatePatch(stateRemovals: {'padding'}),
      );
      state.values.remove('padding');
      final recovered = await read();
      await recovered.onResultConsumed!(recovered.content);
      final record =
          ((await sessions.getSession(session.id))!.state['file_reads']
                  as Map)[path]
              as Map;
      expect(record['baseline'], true);
      expect(record['revision'], 1);
    },
  );
  test(
    'concurrent consumed paths retain records and revision change resets coverage',
    () async {
      final family = FileToolFamily();
      final state = _State();
      Future<ToolExecutionOutcome> tool(
        String name,
        Map<String, Object?> args,
      ) async {
        final result = await family.adapters[name]!.execute(
          ToolInvocationContext(
            toolCallId: 'concurrent',
            toolName: name,
            arguments: args,
            rawArguments: '{}',
            turn: contexts.lookup(run.id)!,
            kernel: _Kernel(invoke),
            state: state,
          ),
        );
        await result.onResultConsumed?.call(result.content);
        return result;
      }

      for (final path in ['/chat/one.txt', '/chat/two.txt']) {
        await store.writeText(
          const WorkspaceScopeBinding(conversationId: 1),
          WorkspacePath.parse(path),
          'first\nsecond',
          actor: WorkspaceActor.user,
        );
      }
      await Future.wait([
        tool('read_file', {'path': '/chat/one.txt'}),
        tool('read_file', {'path': '/chat/two.txt'}),
      ]);
      final records = state.values['file_reads'] as Map;
      expect((records['/chat/one.txt'] as Map)['baseline'], true);
      expect((records['/chat/two.txt'] as Map)['baseline'], true);
      await store.writeText(
        const WorkspaceScopeBinding(conversationId: 1),
        WorkspacePath.parse('/chat/one.txt'),
        'changed\nrevision',
        actor: WorkspaceActor.user,
      );
      await Future.wait([
        tool('read_file', {'path': '/chat/one.txt', 'limit': 1}),
        tool('read_file', {'path': '/chat/one.txt', 'limit': 1}),
      ]);
      final partial =
          (state.values['file_reads'] as Map)['/chat/one.txt'] as Map;
      expect(partial['revision'], 2);
      expect(partial['end'], 1);
      expect(partial['baseline'], false);
      final denied = await tool('write_file', {
        'path': '/chat/one.txt',
        'content': 'must-not-write',
      });
      expect(denied.content, contains('stale_write_blocked'));
      expect(
        (state.values['file_reads'] as Map)['/chat/two.txt'],
        records['/chat/two.txt'],
      );
    },
  );
  test(
    'restored read credits consumed lines only and legacy markers require a new read',
    () async {
      const path = '/chat/restored.txt';
      await store.writeText(
        const WorkspaceScopeBinding(conversationId: 1),
        WorkspacePath.parse(path),
        'first\nsecond\nthird',
        actor: WorkspaceActor.user,
      );
      final family = FileToolFamily();
      final state = _State()..values['read_baselines'] = {path: 1};
      final kernel = _Kernel(invoke);
      ToolInvocationContext context(String name, Map<String, Object?> args) =>
          ToolInvocationContext(
            toolCallId: 'restored',
            toolName: name,
            arguments: args,
            rawArguments: '{}',
            turn: contexts.lookup(run.id)!,
            kernel: kernel,
            state: state,
          );
      final blocked = await family.adapters['write_file']!.execute(
        context('write_file', {'path': path, 'content': 'must-not-write'}),
      );
      expect(blocked.content, contains('stale_write_blocked'));
      final native = await kernel.call('v2_read_file', {'path': path});
      Future<ToolExecutionOutcome> restored() =>
          family.adapters['read_file']!.completeAfterRestart(
            context('read_file', {'path': path}),
            pausedInvocationIndex: 0,
            pausedResult: native,
            earlierInvocationResults: [],
          );
      final partial = await restored();
      expect(state.read('file_reads'), isNull);
      final data = jsonDecode(partial.content) as Map<String, dynamic>;
      await partial.onResultConsumed!(
        jsonEncode({
          ...data,
          'content': '1|first',
          'truncated': true,
          'next_offset': 2,
        }),
      );
      expect(
        ((state.values['file_reads'] as Map)[path] as Map)['baseline'],
        false,
      );
      await expectLater(
        partial.onResultConsumed!(partial.content),
        throwsStateError,
      );
      final complete = await restored();
      await complete.onResultConsumed!(complete.content);
      expect(
        ((state.values['file_reads'] as Map)[path] as Map)['baseline'],
        true,
      );
      final written = await family.adapters['write_file']!.execute(
        context('write_file', {'path': path, 'content': 'replacement'}),
      );
      expect((jsonDecode(written.content) as Map)['revision'], 2);
    },
  );
}
