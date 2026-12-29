// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../../../../features/agent/domain/agent_capability.dart';
import '../../../../../features/agent/domain/agent_permission.dart';
import '../../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../../features/workspace/domain/workspace_path.dart';
import '../../../code/agent_code_sandbox.dart';
import '../../../trace/agent_fault_classifier.dart';
import '../../../trace/agent_tool_fault.dart';
import '../../contracts/run_context_registry.dart';
import 'pdf_text_layer_reader.dart';
export 'pdf_text_layer_reader.dart'
    show buildPdfReadProgram, pdfReadProgramBody;

/// Trusted, offline PDF text-layer reading through the existing code sandbox.
/// No workspace writes, arbitrary JavaScript, OCR, or document-layout claims.
class RuntimePdfReadExecutor implements AgentCapabilityExecutor {
  RuntimePdfReadExecutor({
    required this.name,
    required this.store,
    required this.contexts,
    required this.sandbox,
    Future<String> Function()? loadPdf,
    Future<String> Function()? loadPdfWorker,
    this.timeout = const Duration(seconds: 30),
  }) : loadPdf = loadPdf ?? PdfTextLayerReader(sandbox: sandbox).loadPdf,
       loadPdfWorker =
           loadPdfWorker ?? PdfTextLayerReader(sandbox: sandbox).loadPdfWorker;

  final String name;
  final WorkspaceFileStore store;
  final RuntimeRunContextRegistry contexts;
  final AgentCodeSandbox sandbox;
  final Future<String> Function() loadPdf;
  final Future<String> Function() loadPdfWorker;
  final Duration timeout;
  static AgentCapabilityDefinition definitionFor(String name) =>
      AgentCapabilityDefinition(
        name: name,
        description:
            'Read numbered text-layer PDF pages in the local workspace.',
        parameters: pdfReadParameters,
        requiredPermissionCategory: name.startsWith('v2_project_')
            ? AgentPermissionCategory.projectVaultRead
            : AgentPermissionCategory.workspaceContentRead,
        purity: AgentCapabilityPurity.pureRead,
        costClass: AgentCapabilityCostClass.expensive,
      );

  @override
  AgentCapabilityDefinition get definition => definitionFor(name);

  static AgentCapabilityResult _failure(String code) => AgentCapabilityResult(
    data: {
      'error_type': code,
      if (code == 'pdf_read_timed_out') 'outcome_unknown': true,
    },
    error: code,
  );

  static int? _bounded(
    Object? raw,
    int fallback,
    int maximum, {
    int minimum = 1,
  }) {
    if (raw == null) return fallback;
    return raw is int && raw >= minimum && raw <= maximum ? raw : null;
  }

  void _check(AgentCapabilityCall call) {
    call.throwIfCancelled();
    call.requireRequestCurrent?.call();
  }

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    _check(call);
    final turn = contexts.lookup(call.run.id);
    if (turn == null) return _failure('runtime_context_missing');
    final args = call.arguments;
    final path = args['path'] is String
        ? WorkspacePath.tryParse(args['path'] as String)
        : null;
    if (path == null ||
        (path.mount == WorkspaceMount.project) !=
            name.startsWith('v2_project_')) {
      return _failure('workspace_path_invalid');
    }
    final page = _bounded(args['page'], 1, 1000000);
    final pages = _bounded(args['pages'], 1, 20);
    final start = _bounded(args['start_char'], 0, 100000000, minimum: 0);
    final chars = _bounded(args['max_chars'], 12000, 24000);
    final expectedRevision = args['expected_revision'];
    final expectedUuid = args['expected_file_uuid'];
    final expectedHash = args['expected_sha256'];
    if (page == null ||
        pages == null ||
        start == null ||
        chars == null ||
        (expectedRevision != null && expectedRevision is! int) ||
        (expectedUuid != null &&
            (expectedUuid is! String || expectedUuid.length > 128)) ||
        (expectedHash != null &&
            (expectedHash is! String ||
                !RegExp(r'^[a-f0-9]{64}$').hasMatch(expectedHash))) ||
        (expectedRevision == null) != (expectedUuid == null) ||
        (start > 0 && expectedRevision == null)) {
      return _failure('pdf_invalid_request');
    }
    final operation = PdfReadOperation(
      timeout: timeout,
      check: () => _check(call),
      cancellationSignals: [turn.token.cancelled, ?call.cancellationSignal],
    );
    try {
      final before = await operation.wait(store.stat(turn.workspace, path));
      _check(call);
      if (before == null) return _failure('workspace_not_found');
      if (expectedRevision != null &&
          (before.revision != expectedRevision ||
              before.fileUuid != expectedUuid)) {
        return _failure('pdf_source_changed');
      }
      if (before.contentHash == null &&
          expectedRevision != null &&
          expectedHash == null) {
        return _failure('pdf_invalid_request');
      }
      final bytes = await operation.wait(
        store.readBytes(turn.workspace, path, maxBytes: 8 * 1024 * 1024),
      );
      final sourceHash = sha256.convert(bytes).toString();
      operation.requireCurrent();
      if ((before.contentHash != null && before.contentHash != sourceHash) ||
          (expectedHash != null && expectedHash != sourceHash)) {
        return _failure('pdf_source_changed');
      }
      _check(call);
      final afterBytes = await operation.wait(store.stat(turn.workspace, path));
      _check(call);
      if (!_same(before, afterBytes)) return _failure('pdf_source_changed');
      final data =
          await PdfTextLayerReader(
            sandbox: sandbox,
            loadPdf: loadPdf,
            loadPdfWorker: loadPdfWorker,
          ).read(
            bytes,
            operation,
            page: page,
            pages: pages,
            startChar: start,
            maxChars: chars,
          );
      final verifiedBytes = await operation.wait(
        store.readBytes(turn.workspace, path, maxBytes: 8 * 1024 * 1024),
      );
      if (sha256.convert(verifiedBytes).toString() != sourceHash) {
        return _failure('pdf_source_changed');
      }
      operation.requireCurrent();
      final after = await operation.wait(store.stat(turn.workspace, path));
      _check(call);
      if (!_same(before, after)) return _failure('pdf_source_changed');
      final emptyPages = (data['pages'] as List).every(
        (row) => row['status'] == 'no_extractable_text',
      );
      final ocrArguments = {'path': path.display};
      final output = <String, dynamic>{
        ...data,
        'path': path.display,
        'source': {
          'file_uuid': before.fileUuid,
          'revision': before.revision,
          'sha256': sourceHash,
        },
        'limitations': pdfTextLimitations,
        if (emptyPages) ...{
          'text_status': 'image_only_or_blank',
          'next_tool': {'name': 'ocr_extract', 'arguments': ocrArguments},
          'guidance':
              'The returned pages are image-only or blank: no text can be '
              'extracted locally. Call ocr_extract(${jsonEncode(ocrArguments)}) '
              'next. It checks local text before using guarded model OCR. '
              'Do not retry pdf_read, raw binary reads, code or image tools '
              'to recover text from these pages.',
        },
      };
      if (utf8.encode(jsonEncode(output)).length > 30000) {
        return _failure('pdf_output_limit');
      }
      operation.requireCurrent();
      return AgentCapabilityResult.ok(output);
      // log-hygiene: ignore The capability returns its whole-executor deadline failure to the model.
    } on PdfReadDeadline {
      return _failure('pdf_read_timed_out');
      // log-hygiene: ignore The capability exposes the shared reader's typed failure to the model.
    } on PdfTextLayerFailure catch (error) {
      return _failure(error.code);
    } on AgentCapabilityCancelledException {
      rethrow;
      // log-hygiene: ignore The capability returns the workspace error code to the model.
    } on WorkspaceException catch (error) {
      return _failure(error.errorCode);
      // The kernel logs propagated storage causes; other failures return
      // pdf_read_failed.
    } on Object catch (error) {
      if (AgentFaultClassifier.exception(error).code ==
          AgentFaultCode.storageFailed) {
        rethrow;
      }
      return _failure('pdf_read_failed');
    } finally {
      operation.dispose();
    }
  }

  static bool _same(WorkspaceEntry before, WorkspaceEntry? after) =>
      after != null &&
      before.fileUuid == after.fileUuid &&
      before.revision == after.revision &&
      before.contentHash == after.contentHash;
}

/// Parameters shared by the model schema and the mount-scoped capability.
const pdfReadParameters = <String, Object?>{
  'type': 'object',
  'properties': {
    'path': {'type': 'string'},
    'page': {'type': 'integer', 'minimum': 1, 'default': 1},
    'pages': {'type': 'integer', 'minimum': 1, 'maximum': 20, 'default': 1},
    'start_char': {
      'type': 'integer',
      'minimum': 0,
      'default': 0,
      'description':
          'Unicode-codepoint offset within the first page. Reuse source fencing for continuation.',
    },
    'max_chars': {
      'type': 'integer',
      'minimum': 1,
      'maximum': 24000,
      'default': 12000,
    },
    'expected_file_uuid': {'type': 'string'},
    'expected_revision': {'type': 'integer'},
    'expected_sha256': {
      'type': 'string',
      'pattern': r'^[a-f0-9]{64}$',
      'description':
          'Reuse source.sha256 for continuation. Required with source fencing for legacy files lacking a stored content hash.',
    },
  },
  'required': ['path'],
};
