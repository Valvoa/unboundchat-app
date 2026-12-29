// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pdf/pdf.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/webview_code_sandbox.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/pdf_read_executor.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/pdf_tool_family.dart';

import '../../../../../../helpers/test_database.dart';
import '../../../code/fixed_pdf_native_test.dart' show pdf;
import '../../../code/worker_browser_handle.dart';

// WebView 133 is the version recorded in E9's emulator log. Exercise the
// shipped Android Worker body, with the newer methods absent in both modules.
// Chromium hosts that body here; no pdftotext or native PDF parser is used.
class _WebView133Handle implements CodeStoppingWebViewHandle {
  final inner = WorkerBrowserHandle();
  static const missingApis = '''
delete Map.prototype.getOrInsertComputed;
delete WeakMap.prototype.getOrInsertComputed;
delete Uint8Array.prototype.toHex;
delete Uint8Array.prototype.toBase64;
delete Uint8Array.fromBase64;
delete globalThis.Float16Array;
delete Math.sumPrecise;
''';
  @override
  Future<Map<String, dynamic>> run(CodeRunRequest request) => inner.run(
    CodeRunRequest(
      code: request.code,
      inputs: request.inputs,
      pdfSource: '$missingApis\n${request.pdfSource}',
      pdfWorkerSource: '$missingApis\n${request.pdfWorkerSource}',
      timeoutMs: request.timeoutMs,
      cancellationSignal: request.cancellationSignal,
    ),
  );
  @override
  void stopExecution() => inner.stopExecution();
  @override
  Future<void> dispose() => inner.dispose();
}

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  _Turn(this.run);
  @override
  final AgentRun run;
  @override
  WorkspaceScopeBinding get workspace =>
      const WorkspaceScopeBinding(conversationId: 1);
  @override
  late final token = AgentRunCancellationToken(runId: run.id, syncId: 'pdf');
}

class _State extends Fake implements ToolAdapterState {}

class _Kernel implements KernelInvoker {
  _Kernel(this.executor, this.run);
  final RuntimePdfReadExecutor executor;
  final AgentRun run;
  @override
  AgentPermissionDecision preview(String name, Map<String, Object?> args) =>
      AgentPermissionDecision.allow;
  @override
  Future<KernelInvocationResult> call(
    String name,
    Map<String, Object?> arguments,
  ) async => KernelInvocationResult(
    kernelName: name,
    result: await executor.execute(
      AgentCapabilityCall(
        run: run,
        name: name,
        arguments: arguments,
        executionScope: null,
      ),
    ),
    purity: AgentCapabilityPurity.pureRead,
    dispatched: true,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late DriftWorkspaceFileStore store;
  late _Turn turn;
  late _Kernel kernel;
  final path = WorkspacePath.parse('/chat/attachments/proof.pdf');

  setUp(() async {
    db = createTestDatabase();
    addTearDown(db.close);
    await db.customStatement(
      "INSERT INTO conversations (title) VALUES ('chat')",
    );
    await db.customStatement(
      'INSERT INTO agent_runs (conversation_id,title,query,status) '
      "VALUES (1,'run','query','running')",
    );
    turn = _Turn(await db.select(db.agentRuns).getSingle());
    final parent = await Directory(
      'build/pdf-android-text',
    ).create(recursive: true);
    final root = await parent.createTemp('source-');
    addTearDown(() => root.delete(recursive: true));
    store = DriftWorkspaceFileStore(
      db,
      WorkspaceStoragePaths(root),
      legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
    );
    final contexts = InMemoryRuntimeRunContextRegistry()
      ..bind(turn.run.id, turn);
    kernel = _Kernel(
      RuntimePdfReadExecutor(
        name: 'v2_pdf_read',
        store: store,
        contexts: contexts,
        sandbox: WebViewCodeSandbox(factory: _WebView133Handle.new),
        loadPdf: () => File('assets/agent_code/pdf.mjs').readAsString(),
        loadPdfWorker: () =>
            File('assets/agent_code/pdf.worker.mjs').readAsString(),
      ),
      turn.run,
    );
  });

  Future<ToolExecutionOutcome> read() => const PdfReadAdapter().execute(
    ToolInvocationContext(
      toolCallId: 'read',
      toolName: 'pdf_read',
      arguments: {'path': path.display},
      rawArguments: '{}',
      turn: turn,
      kernel: kernel,
      state: _State(),
    ),
  );

  test(
    'Android 133 pdf_read reads a valid compressed text PDF locally',
    () async {
      await store.writeBytes(
        turn.workspace,
        path,
        pdf(text: 'Local attachment proof', compressed: true),
        mimeType: 'application/pdf',
        actor: WorkspaceActor.user,
      );
      final result = await read();
      expect(result.outcome, SessionToolOutcome.ok, reason: result.content);
      final data = jsonDecode(result.content) as Map;
      expect(data['page_count'], 1);
      final text = (data['pages'] as List).single['text'] as String;
      expect(text.trim(), 'Local attachment proof');
    },
    skip: !WorkerBrowserHandle.available,
  );

  test(
    'Android 133 pdf_read reads the exact E9 attachment locally',
    () async {
      await store.writeBytes(
        turn.workspace,
        path,
        await File('test/fixtures/agent_pdf/e9_searchable.pdf').readAsBytes(),
        mimeType: 'application/pdf',
        actor: WorkspaceActor.user,
      );
      final result = await read();
      expect(result.outcome, SessionToolOutcome.ok, reason: result.content);
      final data = jsonDecode(result.content) as Map;
      expect(data['page_count'], 1);
      final text = (data['pages'] as List).single['text'] as String;
      for (final phrase in [
        'UnboundChat PDF fixture',
        'Alpha',
        'Beta',
        'Gamma',
      ]) {
        expect(text, contains(phrase));
      }
    },
    skip: !WorkerBrowserHandle.available,
  );

  test(
    'Android 133 image-only PDF reports that OCR is needed',
    () async {
      final document = PdfDocument();
      final image = PdfImage(
        document,
        image: Uint8List.fromList([255, 0, 0, 255]),
        width: 1,
        height: 1,
      );
      PdfPage(document).getGraphics().drawImage(image, 10, 10, 100, 100);
      await store.writeBytes(
        turn.workspace,
        path,
        await document.save(),
        mimeType: 'application/pdf',
        actor: WorkspaceActor.user,
      );
      final result = await read();
      expect(result.outcome, SessionToolOutcome.ok, reason: result.content);
      final data = jsonDecode(result.content) as Map;
      final row = (data['pages'] as List).single as Map;
      expect(row['status'], 'no_extractable_text');
      expect((row['text'] as String).trim(), isEmpty);
      expect(data['limitations'], contains('OCR'));
      expect(data['text_status'], 'image_only_or_blank');
      expect(data['next_tool'], {
        'name': 'ocr_extract',
        'arguments': {'path': path.display},
      });
    },
    skip: !WorkerBrowserHandle.available,
  );

  test(
    'Android 133 broken PDF returns a typed parser error',
    () async {
      await store.writeBytes(
        turn.workspace,
        path,
        Uint8List.fromList(utf8.encode('%PDF-1.7\nnot a valid document')),
        mimeType: 'application/pdf',
        actor: WorkspaceActor.user,
      );
      final result = await read();
      expect(result.outcome, SessionToolOutcome.error);
      expect(
        (jsonDecode(result.content) as Map)['error_type'],
        'pdf_unreadable',
      );
    },
    skip: !WorkerBrowserHandle.available,
  );
}
