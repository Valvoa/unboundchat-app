// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/media/document_tool_family.dart';

import '../../../../../helpers/test_database.dart';

AgentRun _run() {
  final now = DateTime.utc(2026, 9, 27);
  return AgentRun(
    id: 12,
    title: 'Test',
    query: 'Test',
    runType: 'agent_v2',
    status: AgentRunStatus.running,
    createdAt: now,
    updatedAt: now,
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  _Turn([AgentRun? run]) : _dbRun = run;
  final AgentRun? _dbRun;
  @override
  late final AgentRunCancellationToken token = AgentRunCancellationToken(
    runId: run.id,
    syncId: run.syncId ?? 'document-test',
  );
  @override
  AgentRun get run => _dbRun ?? _run();
  @override
  WorkspaceScopeBinding get workspace =>
      const WorkspaceScopeBinding(conversationId: 1, projectId: 2);
}

class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

class _State extends Fake implements ToolAdapterState {}

class _Request extends Fake implements ToolSurfaceRequest {}

class _Schemas extends Fake implements ToolSchemaCatalog {}

class _Store extends Fake implements WorkspaceFileStore {
  String? written;
  bool destinationExists = false;
  bool? absentExpectationObserved;
  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async => const {'input.png', 'input.pdf'}.contains(path.name)
      ? WorkspaceEntry(
          fileUuid: 'input',
          path: path,
          kind: WorkspaceEntryKind.file,
          mimeType: path.name.endsWith('.pdf')
              ? 'application/pdf'
              : 'image/png',
          sizeBytes: 3,
          revision: 1,
          updatedAt: DateTime.utc(2026),
        )
      : null;
  @override
  Future<String?> localPathFor(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async => '/inside/chat/input.png';
  @override
  Future<WorkspaceEntry> writeBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    Uint8List bytes, {
    required String mimeType,
    required WorkspaceActor actor,
    int? expectedRevision,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? originRunId,
    void Function()? beforePublication,
  }) async {
    absentExpectationObserved = expectation.requiresAbsent;
    if (expectation.requiresAbsent && destinationExists) {
      throw const WorkspaceException(
        AppErrorCode.workspaceRevisionConflict,
        currentRevision: 3,
      );
    }
    beforePublication?.call();
    written = path.display;
    return WorkspaceEntry(
      fileUuid: 'output',
      path: path,
      kind: WorkspaceEntryKind.file,
      sizeBytes: bytes.length,
      revision: 1,
      updatedAt: DateTime.utc(2026),
    );
  }
}

class _Files extends Fake implements AgentWorkspaceRepository {
  AgentWorkspaceFile _file(int runId) => AgentWorkspaceFile(
    id: 7,
    runId: runId,
    filePath: '/inside/run/file',
    fileName: 'report.pdf',
    kind: AgentWorkspaceFileKind.artifact,
    mimeType: 'application/pdf',
    fileSize: 3,
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    syncId: 'f1',
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );

  @override
  Future<AgentWorkspaceFile> addFileFromPath({
    required AgentRun run,
    required String sourcePath,
    required String fileName,
    required AgentWorkspaceFileKind kind,
    String? mimeType,
    bool extractText = true,
  }) async => _file(run.id);

  @override
  Future<List<AgentWorkspaceFile>> getFiles(int runId) async => [_file(runId)];
  @override
  Future<List<int>?> readStoredFileBytes({
    required int runId,
    required int fileId,
  }) async => [1, 2, 3];
}

class _Kernel implements KernelInvoker {
  final calls = <String>[];
  AgentCapabilityResult? pdfResult;
  AgentCapabilityResult Function(Map<String, Object?>)? pdfPage;
  AgentCapabilityResult? ocrResult;
  String? name;
  Map<String, Object?>? args;
  AgentPermissionDecision decision = AgentPermissionDecision.allow;
  final previewed = <String>[];
  Future<void> Function()? beforeResult;
  @override
  Future<KernelInvocationResult> call(
    String kernelName,
    Map<String, Object?> arguments,
  ) async {
    calls.add(kernelName);
    name = kernelName;
    args = arguments;
    await beforeResult?.call();
    return KernelInvocationResult(
      kernelName: kernelName,
      result: kernelName.endsWith('pdf_read') && pdfPage != null
          ? pdfPage!(arguments)
          : kernelName.endsWith('pdf_read') && pdfResult != null
          ? pdfResult!
          : kernelName.endsWith('extract_ocr') && ocrResult != null
          ? ocrResult!
          : decision == AgentPermissionDecision.deny
          ? AgentCapabilityResult.failure(
              'Permission denied for project files.',
            )
          : AgentCapabilityResult.ok({'file_id': 'f1'}),
      purity: AgentCapabilityPurity.sideEffecting,
      dispatched: true,
    );
  }

  @override
  AgentPermissionDecision preview(
    String kernelName,
    Map<String, Object?> arguments,
  ) {
    previewed.add(kernelName);
    return decision;
  }
}

ToolInvocationContext _ctx(
  String name,
  Map<String, Object?> args,
  _Kernel kernel, {
  AgentRun? run,
}) => ToolInvocationContext(
  toolCallId: 'call',
  toolName: name,
  arguments: args,
  rawArguments: '{}',
  turn: _Turn(run),
  kernel: kernel,
  state: _State(),
);

void main() {
  for (final (path, code) in [
    ('/bad/input.pdf', AppErrorCode.workspacePathInvalid),
    ('/project/missing.pdf', AppErrorCode.workspaceNotFound),
  ]) {
    test('PDF inspection path failure is typed ($path)', () async {
      final kernel = _Kernel();
      final result = await DocumentInspectToolAdapter(
        'ocr_extract',
        () => _Store(),
        _Files(),
      ).execute(_ctx('ocr_extract', {'path': path}, kernel));
      expect(result.outcome, SessionToolOutcome.error);
      expect((jsonDecode(result.content) as Map)['code'], code);
      expect(kernel.calls, isEmpty);
    });
  }

  test(
    'PDF text through OCR retains the untrusted file-output boundary',
    () async {
      final tools = await DocumentRuntimeToolFamily(
        () => _Store(),
        _Files(),
      ).tools(_Request(), _Schemas());
      final ocr = tools.singleWhere((tool) => tool.name == 'ocr_extract');
      expect(ocr.untrustedOutput, true);
      expect(
        ocr.kernelNames,
        containsAll(['v2_pdf_read', 'v2_project_pdf_read']),
      );
    },
  );

  test('PDF OCR reads the local text layer before asking a model', () async {
    final kernel = _Kernel()
      ..pdfResult = AgentCapabilityResult.ok({
        'pages': [
          {'text': 'Local PDF text', 'status': 'complete'},
        ],
        'next_page': null,
      });
    final result = await DocumentInspectToolAdapter(
      'ocr_extract',
      () => _Store(),
      _Files(),
    ).execute(_ctx('ocr_extract', {'path': '/project/input.pdf'}, kernel));
    expect(kernel.calls, ['v2_project_pdf_read']);
    expect(result.content, contains('Local PDF text'));
    expect(result.outcome, SessionToolOutcome.ok);
  });

  for (final resumed in [false, true]) {
    test(
      'empty PDF reaches OCR with its existing gate (resumed=$resumed)',
      () async {
        final kernel = _Kernel()
          ..pdfResult = AgentCapabilityResult.ok({
            'page_count': 1,
            'pages': [
              {'text': '', 'status': 'no_extractable_text'},
            ],
            'next_page': null,
            'source': {'file_uuid': 'input', 'revision': 1},
          });
        final adapter = DocumentInspectToolAdapter(
          'ocr_extract',
          () => _Store(),
          _Files(),
        );
        final ctx = _ctx('ocr_extract', {'path': '/project/input.pdf'}, kernel);
        final result = resumed
            ? await adapter.completeAfterRestart(
                ctx,
                pausedInvocationIndex: 0,
                pausedResult: await kernel.call('v2_project_pdf_read', {}),
                earlierInvocationResults: const [],
              )
            : await adapter.execute(ctx);
        expect(kernel.calls, [
          'v2_project_pdf_read',
          'agent_project_extract_ocr',
        ]);
        expect(kernel.args!['_workspace_file_uuid'], 'input');
        expect(kernel.args!['_workspace_revision'], 1);
        expect(result.outcome, SessionToolOutcome.ok);
      },
    );
  }

  for (final ending in ['empty', 'text', 'failure', 'changed']) {
    test('21-page PDF emptiness scan continues safely ($ending)', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final kernel = _Kernel();
      kernel.pdfPage = (args) {
        final page = args['page'] as int? ?? 1;
        if (page == 21) {
          expect(args['expected_file_uuid'], 'input');
          expect(args['expected_revision'], 1);
          expect(args['expected_sha256'], 'a' * 64);
          if (ending == 'failure') {
            return AgentCapabilityResult.failure('pdf_unreadable');
          }
        }
        return AgentCapabilityResult.ok({
          'page_count': 21,
          'pages': [
            for (var n = page; n <= (page == 1 ? 20 : 21); n++)
              {
                'page': n,
                'text': page == 21 && ending == 'text' ? 'actual text' : '',
                'status': page == 21 && ending == 'text'
                    ? 'complete'
                    : 'no_extractable_text',
              },
          ],
          'next_page': page == 1 ? 21 : null,
          'next_char': 0,
          'source': {
            'file_uuid': ending == 'changed' && page == 21
                ? 'replacement'
                : 'input',
            'revision': 1,
            'sha256': 'a' * 64,
          },
        });
      };
      final result = await DocumentInspectToolAdapter(
        'ocr_extract',
        () => _Store(),
        _Files(),
      ).execute(_ctx('ocr_extract', {'path': '/project/input.pdf'}, kernel));
      expect(
        kernel.calls.where((name) => name.endsWith('pdf_read')),
        hasLength(2),
      );
      expect(
        kernel.calls.contains('agent_project_extract_ocr'),
        ending == 'empty',
      );
      if (ending == 'text') expect(result.content, contains('actual text'));
      if (ending == 'changed') {
        expect(
          lines.join('\n'),
          contains('errorCode=workspace_revision_conflict'),
        );
      }
      if (ending == 'failure' || ending == 'changed') {
        expect(result.outcome, SessionToolOutcome.error);
      }
    });
  }

  test(
    'resumed PDF continuation rechecks the empty prefix before OCR',
    () async {
      final kernel = _Kernel();
      kernel.pdfPage = (args) {
        final page = args['page'] as int? ?? 1;
        return AgentCapabilityResult.ok({
          'page_count': 21,
          'pages': [
            for (var n = page; n <= (page == 1 ? 20 : 21); n++)
              {'page': n, 'text': '', 'status': 'no_extractable_text'},
          ],
          'next_page': page == 1 ? 21 : null,
          'next_char': 0,
          'source': {'file_uuid': 'input', 'revision': 1, 'sha256': 'a' * 64},
        });
      };
      final paused = await kernel.call('v2_project_pdf_read', {'page': 21});
      final result =
          await DocumentInspectToolAdapter(
            'ocr_extract',
            () => _Store(),
            _Files(),
          ).completeAfterRestart(
            _ctx('ocr_extract', {'path': '/project/input.pdf'}, kernel),
            pausedInvocationIndex: 1,
            pausedResult: paused,
            earlierInvocationResults: [],
          );
      expect(kernel.calls, [
        'v2_project_pdf_read',
        'v2_project_pdf_read',
        'v2_project_pdf_read',
        'agent_project_extract_ocr',
      ]);
      expect(result.outcome, SessionToolOutcome.ok);
    },
  );

  test('PDF parser failure remains typed and does not trigger OCR', () async {
    final kernel = _Kernel()
      ..pdfResult = const AgentCapabilityResult(
        data: {'error_type': 'pdf_unreadable'},
        error: 'pdf_unreadable',
      );
    final result = await DocumentInspectToolAdapter(
      'ocr_extract',
      () => _Store(),
      _Files(),
    ).execute(_ctx('ocr_extract', {'path': '/project/input.pdf'}, kernel));
    expect(kernel.calls, ['v2_project_pdf_read']);
    expect(result.outcome, SessionToolOutcome.error);
    expect((jsonDecode(result.content) as Map)['error_type'], 'pdf_unreadable');
  });

  test('an OCR model limitation keeps its message and a typed error', () async {
    final kernel = _Kernel()
      ..pdfResult = AgentCapabilityResult.ok({
        'page_count': 1,
        'pages': [
          {'text': '', 'status': 'no_extractable_text'},
        ],
        'next_page': null,
        'source': {'file_uuid': 'input', 'revision': 1},
      })
      ..ocrResult = AgentCapabilityResult.failure(
        'The selected agent model does not support PDF/file OCR.',
      );
    final result = await DocumentInspectToolAdapter(
      'ocr_extract',
      () => _Store(),
      _Files(),
    ).execute(_ctx('ocr_extract', {'path': '/project/input.pdf'}, kernel));
    final data = jsonDecode(result.content) as Map;
    expect(result.outcome, SessionToolOutcome.error);
    expect(data['error_type'], AppErrorCode.agentOcrFailureUnclassified);
    expect(data['error'], contains('does not support PDF/file OCR'));
  });

  for (final changed in [false, true]) {
    test('chat PDF OCR checks the exported bytes (changed=$changed)', () async {
      final kernel = _Kernel()
        ..pdfResult = AgentCapabilityResult.ok({
          'page_count': 1,
          'pages': [
            {'text': '', 'status': 'no_extractable_text'},
          ],
          'next_page': null,
          'source': {
            'file_uuid': 'input',
            'revision': 1,
            'sha256': sha256.convert(changed ? [9] : [1, 2, 3]).toString(),
          },
        });
      final result = await DocumentInspectToolAdapter(
        'ocr_extract',
        () => _Store(),
        _Files(),
      ).execute(_ctx('ocr_extract', {'path': '/chat/input.pdf'}, kernel));
      expect(kernel.calls, [
        'v2_pdf_read',
        if (!changed) 'agent_workspace_extract_ocr',
      ]);
      expect(
        result.outcome,
        changed ? SessionToolOutcome.error : SessionToolOutcome.ok,
      );
      if (changed) {
        expect(
          result.content,
          contains(AppErrorCode.workspaceRevisionConflict),
        );
      }
    });
  }

  test('document_write maps PDF spec and imports the output', () async {
    final store = _Store();
    final kernel = _Kernel();
    final adapter = DocumentWriteToolAdapter(() => store, _Files());
    final result = await adapter.execute(
      _ctx('document_write', {
        'format': 'pdf',
        'path': '/chat/report.pdf',
        'spec': {'content': 'Hello', 'file_name': 'different.pdf'},
      }, kernel),
    );
    expect(kernel.name, 'agent_workspace_write_pdf_artifact');
    expect(kernel.args!['file_name'], 'report.pdf');
    expect(store.written, '/chat/report.pdf');
    expect(store.absentExpectationObserved, true);
    expect(result.content, contains('/chat/report.pdf'));
  });

  test(
    'document completion after held generation and restart cannot replace destination',
    () async {
      for (final restart in [false, true]) {
        final store = _Store();
        final kernel = _Kernel()
          ..beforeResult = () async {
            store.destinationExists = true;
          };
        final adapter = DocumentWriteToolAdapter(() => store, _Files());
        final ctx = _ctx('document_write', {
          'format': 'pdf',
          'path': '/chat/report.pdf',
          'spec': {'content': 'Hello'},
        }, kernel);
        final result = restart
            ? await adapter.completeAfterRestart(
                ctx,
                pausedInvocationIndex: 0,
                pausedResult: await kernel.call(
                  'agent_workspace_write_pdf_artifact',
                  {},
                ),
                earlierInvocationResults: [],
              )
            : await adapter.execute(ctx);
        expect(store.absentExpectationObserved, true);
        expect(store.written, isNull);
        expect(result.outcome, SessionToolOutcome.error);
        expect(result.content, contains('workspace_revision_conflict'));
        expect(result.content, contains('revision 3'));
      }
    },
  );

  test('OCR exports a chat file; a project file keeps the project-vault '
      'gate', () async {
    final store = _Store();
    final kernel = _Kernel();
    await DocumentInspectToolAdapter(
      'ocr_extract',
      () => store,
      _Files(),
    ).execute(_ctx('ocr_extract', {'path': '/chat/input.png'}, kernel));
    expect(kernel.name, 'agent_workspace_extract_ocr');
    expect(kernel.args!['file_id'], '7');
    expect(kernel.previewed, isEmpty);

    await DocumentInspectToolAdapter(
      'ui_annotate',
      () => store,
      _Files(),
    ).execute(_ctx('ui_annotate', {'path': '/project/input.png'}, kernel));
    expect(kernel.previewed, isEmpty);
    expect(kernel.name, 'agent_project_annotate_ui_screenshot');
    expect(kernel.args!['_workspace_file_uuid'], 'input');
    expect(kernel.args!['_workspace_revision'], 1);

    final denied = _Kernel()..decision = AgentPermissionDecision.deny;
    final result = await DocumentInspectToolAdapter(
      'ocr_extract',
      () => store,
      _Files(),
    ).execute(_ctx('ocr_extract', {'path': '/project/input.png'}, denied));
    expect(result.outcome, SessionToolOutcome.denied);
    expect(denied.name, 'agent_project_extract_ocr');
  });

  for (final restart in [false, true]) {
    test(
      'actual SQL publication preserves new destination and history (restart=$restart)',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        final root = await Directory.systemTemp.createTemp('document-cas-');
        final db = createTestDatabase();
        addTearDown(() async {
          await db.close();
          await root.delete(recursive: true);
        });
        await db.customStatement(
          "INSERT INTO conversations (id,title) VALUES (1,'chat')",
        );
        await db.customStatement(
          "INSERT INTO agent_runs (id,conversation_id,title,query,status,sync_id) VALUES (12,1,'run','query','running','native-db-fixture')",
        );
        final paths = WorkspaceStoragePaths(root);
        final store = DriftWorkspaceFileStore(
          db,
          paths,
          legacyProjects: LegacyProjectMountBackend(
            ProjectRepository(db, workspaceStorage: () async => paths),
          ),
        );
        final entered = Completer<void>();
        final release = Completer<void>();
        final kernel = _Kernel()
          ..beforeResult = () async {
            entered.complete();
            await release.future;
          };
        final adapter = DocumentWriteToolAdapter(() => store, _Files());
        final ctx = _ctx('document_write', {
          'format': 'pdf',
          'path': '/chat/report.pdf',
          'spec': {'content': 'generated'},
        }, kernel);
        final completed = restart
            ? kernel.call('agent_workspace_write_pdf_artifact', {})
            : null;
        final executing = restart ? null : adapter.execute(ctx);
        await entered.future;
        final path = WorkspacePath.parse('/chat/report.pdf');
        final owned = await store.writeBytes(
          ctx.turn.workspace,
          path,
          Uint8List.fromList([9, 8, 7]),
          mimeType: 'application/pdf',
          actor: WorkspaceActor.user,
        );
        release.complete();
        final outcome = restart
            ? await adapter.completeAfterRestart(
                ctx,
                pausedInvocationIndex: 0,
                pausedResult: await completed!,
                earlierInvocationResults: const [],
              )
            : await executing!;
        expect(outcome.outcome, SessionToolOutcome.error);
        expect(
          outcome.content,
          contains(AppErrorCode.workspaceRevisionConflict),
        );
        final current = (await store.stat(ctx.turn.workspace, path))!;
        expect(current.fileUuid, owned.fileUuid);
        expect(current.revision, 1);
        expect(await store.readBytes(ctx.turn.workspace, path), [9, 8, 7]);
        expect(await db.select(db.workspaceFileRevisions).get(), hasLength(1));
        expect(await db.select(db.workspaceFiles).get(), hasLength(1));
        final fresh = _ctx('document_write', {
          'format': 'pdf',
          'path': '/chat/fresh.pdf',
          'spec': {'content': 'generated'},
        }, _Kernel());
        expect((await adapter.execute(fresh)).outcome, SessionToolOutcome.ok);
        expect(
          await store.readBytes(
            fresh.turn.workspace,
            WorkspacePath.parse('/chat/fresh.pdf'),
          ),
          [1, 2, 3],
        );
        expect(await db.select(db.workspaceFileRevisions).get(), hasLength(2));
      },
    );
  }

  test('after the /project switch OCR and annotate read the workspace '
      'copy the agent wrote, renamed and overwrote', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final root = Directory('build/document-tool-family-test');
    if (await root.exists()) await root.delete(recursive: true);
    await root.create(recursive: true);
    addTearDown(() => root.delete(recursive: true));
    final originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(
      p.join(root.absolute.path, 'support'),
    );
    AppDirectories.clearCache();
    addTearDown(() {
      PathProviderPlatform.instance = originalPaths;
      AppDirectories.clearCache();
    });
    final db = createTestDatabase();
    addTearDown(db.close);
    await db.customStatement(
      "INSERT INTO conversations (id, title) VALUES (1, 'chat')",
    );
    await db.customStatement(
      "INSERT INTO projects (id, name) VALUES (2, 'project')",
    );
    await db.customStatement(
      'INSERT INTO agent_runs (conversation_id,title,query,status,sync_id) '
      "VALUES (1,'run','query','running','run-1')",
    );
    await db.customStatement(
      'INSERT INTO app_data_migrations (migration_key,status) '
      "VALUES ('workspace_project_files_v1','completed')",
    );
    final paths = WorkspaceStoragePaths(Directory(p.join(root.path, 'store')));
    final store = DriftWorkspaceFileStore(
      db,
      paths,
      legacyProjects: LegacyProjectMountBackend(
        ProjectRepository(db, workspaceStorage: () async => paths),
      ),
    );
    final runFiles = AgentWorkspaceRepository(db);
    final run = await db.select(db.agentRuns).getSingle();
    const scope = WorkspaceScopeBinding(conversationId: 1, projectId: 2);
    final written = await store.writeBytes(
      scope,
      WorkspacePath.parse('/project/x.png'),
      Uint8List.fromList([1, 1, 1]),
      mimeType: 'image/png',
      actor: WorkspaceActor.agent,
    );
    await store.writeBytes(
      scope,
      WorkspacePath.parse('/project/x.png'),
      Uint8List.fromList([2, 2, 2, 2]),
      mimeType: 'image/png',
      actor: WorkspaceActor.agent,
      expectedRevision: written.revision,
    );

    final ocr = _Kernel();
    await DocumentInspectToolAdapter(
      'ocr_extract',
      () => store,
      runFiles,
    ).execute(_ctx('ocr_extract', {'path': '/project/x.png'}, ocr, run: run));
    expect(ocr.name, 'agent_project_extract_ocr');
    expect(ocr.args!['_workspace_file_uuid'], written.fileUuid);
    expect(ocr.args!['_workspace_revision'], 2);
    expect(await runFiles.getFiles(run.id), isEmpty);

    await store.move(
      scope,
      WorkspacePath.parse('/project/x.png'),
      WorkspacePath.parse('/project/shots/y.png'),
      actor: WorkspaceActor.agent,
    );
    final annotate = _Kernel();
    await DocumentInspectToolAdapter(
      'ui_annotate',
      () => store,
      runFiles,
    ).execute(
      _ctx('ui_annotate', {'path': '/project/shots/y.png'}, annotate, run: run),
    );
    expect(annotate.name, 'agent_project_annotate_ui_screenshot');
    expect(annotate.args!['_workspace_file_uuid'], written.fileUuid);
    expect(annotate.args!['_workspace_path'], '/project/shots/y.png');
    expect(await runFiles.getFiles(run.id), isEmpty);
  });
}
