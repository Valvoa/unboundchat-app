// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart' show rootBundle;

import '../../code/agent_code_sandbox.dart';
import '../../code/owned_code_rpc_owner.dart';
import '../../code/code_rpc_deadline.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../contracts/turn_types.dart';
import '../loop/tool_dispatcher.dart';
import 'code_cell_scope.dart';
import '../session/model_tool_text.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';

/// The visible output and audit summary of one JavaScript cell.
class CodeRpcRunResult {
  const CodeRpcRunResult({
    required this.stdout,
    required this.stdoutTruncated,
    required this.toolCallsMade,
    required this.timedOut,
    required this.cancelled,
    this.error,
    this.rpcCalls = const [],
    this.outputFiles = const [],
    this.sourceReference = 'execute_code workspace inputs',
  });
  final String stdout;
  final bool stdoutTruncated;
  final Map<String, Object?>? error;
  final int toolCallsMade;
  final bool timedOut;
  final bool cancelled;
  final List<Map<String, Object?>> rpcCalls;
  final List<Map<String, Object?>> outputFiles;

  /// Original workspace input for omitted byte output.
  final String sourceReference;

  /// The only script data returned to the model is printed output.
  Map<String, Object?> toToolData() {
    Object? project(Object? value) {
      if (value is String) {
        return boundModelToolText(
          value,
          limit: 4096,
          reference: sourceReference,
        );
      }
      if (value is Map) {
        return {
          for (final entry in value.entries.take(32))
            boundModelToolText(
              entry.key.toString(),
              limit: 128,
              reference: sourceReference,
            ): project(
              entry.value,
            ),
        };
      }
      if (value is List) return value.take(50).map(project).toList();
      return value;
    }

    final safeStdout = boundModelToolText(
      stdout,
      limit: 50000,
      reference: sourceReference,
    );
    final data = <String, Object?>{
      'stdout': safeStdout,
      'tool_calls_made': toolCallsMade,
      if (stdoutTruncated || safeStdout != stdout) 'stdout_truncated': true,
      if (error != null) 'error': project(error),
      if (timedOut) 'error_type': 'timed_out',
      if (cancelled) 'cancelled': true,
      if (outputFiles.isNotEmpty) 'output_files': project(outputFiles),
    };
    if (jsonEncode(data).length <= modelToolResultChars) return data;
    // JSON escaping and metadata count too, not just stdout bytes.
    return {
      'stdout': boundModelToolText(
        safeStdout,
        limit: 1500,
        reference: sourceReference,
      ),
      'stdout_truncated': true,
      'tool_calls_made': toolCallsMade,
      if (error != null)
        'error': {
          'message':
              'Code error details omitted; output exceeded the model limit.',
        },
      if (timedOut) 'error_type': 'timed_out',
      if (cancelled) 'cancelled': true,
      'output_omitted': true,
      'source': boundModelToolText(
        sourceReference,
        limit: 1024,
        reference: 'workspace inputs',
      ),
    };
  }
}

/// Executes JavaScript with a narrow tool channel tied to one frozen surface.
abstract interface class CodeRpcBridge {
  Future<CodeRpcRunResult> run({
    required RuntimeTurnScope turn,
    required String executeCodeCallId,
    required String code,
    Duration wallClock = const Duration(seconds: 30),
    int maxToolCalls = 50,
    int maxStdoutBytes = 50000,
  });
}

/// Routes every sandbox request through the turn's normal tool dispatcher.
class CodeRpcBridgeImpl implements CodeRpcBridge {
  CodeRpcBridgeImpl(
    this.sandbox,
    this.dispatcher, {
    Future<String> Function()? loadStdlib,
    Future<String> Function()? loadPdf,
    Future<String> Function()? loadPdfWorker,
    Future<String> Function()? loadXlsx,
  }) : loadStdlib = loadStdlib ?? _loadBundledStdlib,
       loadPdf = loadPdf ?? _loadBundledPdf,
       loadPdfWorker = loadPdfWorker ?? _loadBundledPdfWorker,
       loadXlsx = loadXlsx ?? _loadBundledXlsx;
  final AgentCodeRpcSandbox sandbox;
  final RuntimeToolDispatcher dispatcher;
  final Future<String> Function() loadStdlib;
  final Future<String> Function() loadPdf;
  final Future<String> Function() loadPdfWorker;
  final Future<String> Function() loadXlsx;

  static Future<String> _loadBundledStdlib() =>
      rootBundle.loadString('assets/agent_code/stdlib.js');
  static Future<String> _loadBundledPdf() =>
      rootBundle.loadString('assets/agent_code/pdf.mjs');
  static Future<String> _loadBundledPdfWorker() =>
      rootBundle.loadString('assets/agent_code/pdf.worker.mjs');
  static Future<String> _loadBundledXlsx() =>
      rootBundle.loadString('assets/agent_code/xlsx.full.min.js');

  static const allowedTools = {
    'web_extract',
    'web_search',
    'read_file',
    'write_file',
    'search_files',
    'patch',
    'skill_view',
    'terminal',
  };

  @override
  Future<CodeRpcRunResult> run({
    required RuntimeTurnScope turn,
    required String executeCodeCallId,
    required String code,
    Duration wallClock = const Duration(seconds: 30),
    int maxToolCalls = 50,
    int maxStdoutBytes = 50000,
  }) async {
    final cellToken = CodeCellCancellationToken(turn.token);
    final cell = CodeCellTurnScope(turn, cellToken);
    Timer? totalDeadline;
    try {
      var calls = 0;
      var approvalWaits = 0;
      var activeRpcCalls = 0;
      var closed = false;
      Map<String, Object?>? sandboxFault;
      void closeCell() {
        closed = true;
        cellToken.revokeCell();
      }

      void failCell() {
        sandboxFault = const {
          'name': 'SandboxError',
          'message': 'The code sandbox could not run.',
        };
        closeCell();
      }

      CodeExecutionControl? executionControl;
      var physicallySuspended = false;
      var parkingRevoked = false;
      Future<void> suspensionWork = Future<void>.value();
      bool mayPark() =>
          !closed &&
          !parkingRevoked &&
          !cellToken.isCancelled &&
          activeRpcCalls > 0 &&
          approvalWaits == activeRpcCalls;
      void reconcileSuspension() {
        if (!mayPark()) physicallySuspended = false;
        final control = executionControl;
        if (control == null || closed || !control.supported) return;
        suspensionWork = suspensionWork
            .then((_) async {
              if (closed || cellToken.isCancelled || !control.supported) return;
              if (mayPark() && control.supported) {
                await control.pause();
              } else if (control.isPaused) {
                await control.resume();
              }
              physicallySuspended =
                  mayPark() && control.supported && control.isPaused;
            })
            .catchError((Object error, StackTrace stackTrace) {
              physicallySuspended = false;
              parkingRevoked = true;
              AppLogger.instance.event(
                LogEvents.agentCodeSandboxRunFailed,
                fields: {
                  'phase': LogValue.token('execution_control'),
                  'failureType': LogValue.errorType(error),
                },
              );
              failCell();
            });
      }

      final pendingRpc = <Future<Map<String, Object?>>>{};
      final callRecords = <Map<String, Object?>>[];
      final sourcePaths = <String>{};
      final binaryPaths = <String>{};
      // Typed binary reads the cell received, to recognise printed copies.
      final binaryPayloads = <String>[];
      final wantsPdf = RegExp(r'\bPDFJS\b').hasMatch(code);
      final wantsXlsx = RegExp(r'\bXLSX\b').hasMatch(code);
      final pdfSources = wantsPdf
          ? await Future.wait([loadPdf(), loadPdfWorker()])
          : const <String>['', ''];
      final request = CodeRunRequest(
        code: code,
        timeoutMs: wallClock.inMilliseconds,
        cancellationSignal: cellToken.cancelled,
        onWorkTimeout: closeCell,
        // Finishing a script closes new admission but preserves admitted work.
        onAdmissionClosed: () => closed = true,
        onExecutionControl: (control) {
          if (closed) return;
          executionControl = control;
          control.onRevoked = () {
            // This runs before the backend is allowed to release a new target.
            physicallySuspended = false;
            parkingRevoked = true;
            // Ordinary physical close also revokes the control capability. Only
            // an actual admitted handler needs cancellation before cleanup joins.
            if (!closed && activeRpcCalls > 0) {
              failCell();
            }
            reconcileSuspension();
          };
          reconcileSuspension();
        },
        rpc: true,
        stdlibSource: await loadStdlib(),
        pdfSource: pdfSources[0],
        pdfWorkerSource: pdfSources[1],
        xlsxSource: wantsXlsx ? await loadXlsx() : '',
      );
      Future<Map<String, Object?>> invokeRpc(
        String tool,
        Map<String, Object?> args,
      ) async {
        if (closed || cellToken.isCancelled) {
          return {'error': 'Code execution cancelled.'};
        }
        if (++calls > maxToolCalls) {
          return {'error': 'Tool call limit reached.'};
        }
        if (!allowedTools.contains(tool) ||
            turn.surface.resolve(tool) == null ||
            (tool == 'web_search' &&
                (turn.surface.resolve(tool)!.familyId != 'web' ||
                    !turn.surface
                        .resolve(tool)!
                        .kernelNames
                        .contains('v2_web_search'))) ||
            !turn.surface.dispatchAllowed(tool)) {
          return {'error': 'Tool unavailable in execute_code: $tool'};
        }
        final started = Stopwatch()..start();
        activeRpcCalls++;
        reconcileSuspension();
        var waiting = false;
        final rpcWaitOwner = OwnedCodeRpcOwner.current;
        void permissionWait(bool value) {
          if (waiting == value) return;
          // Report only the real permission lifecycle to the exact admitted RPC.
          // Cleanup may still leave its human wait after turn admission closes.
          rpcWaitOwner?.permissionWait(value);
          if (closed) return;
          waiting = value;
          approvalWaits += value ? 1 : -1;
          reconcileSuspension();
        }

        try {
          // The normal dispatcher wraps external text for the model and may
          // spill large results. A script needs the original JSON to filter it.
          final outcome = dispatcher is RuntimeToolDispatcherImpl
              ? await (dispatcher as RuntimeToolDispatcherImpl).dispatchRaw(
                  cell,
                  toolCallId: '$executeCodeCallId:rpc:$calls',
                  toolName: tool,
                  arguments: args,
                  permissionWaitObserver: permissionWait,
                )
              : await dispatcher.dispatch(
                  cell,
                  toolCallId: '$executeCodeCallId:rpc:$calls',
                  toolName: tool,
                  arguments: args,
                );
          callRecords.add({
            'tool': tool,
            'outcome': outcome.outcome.name,
            'durationMs': started.elapsedMilliseconds,
          });
          if (tool == 'read_file' && args['path'] is String) {
            sourcePaths.add(args['path'] as String);
            if (outcome.outcome == SessionToolOutcome.ok &&
                args['encoding'] == 'base64') {
              binaryPaths.add(args['path'] as String);
            }
          }
          final content = outcome.content;
          if (tool == 'read_file' &&
              outcome.outcome == SessionToolOutcome.ok &&
              args['encoding'] == 'base64') {
            binaryPayloads.add(_base64Payload(content));
          }
          try {
            await outcome.onResultConsumed?.call(content);
          } catch (error) {
            AppLogger.instance.event(
              LogEvents.agentOrchestratorRunDegraded,
              fields: {'failureType': LogValue.errorType(error)},
            );
            throw StateError('file_read_coverage_failed');
          }
          final trimmed = content.trimLeft();
          if (!trimmed.startsWith('{') && !trimmed.startsWith('[')) {
            return {'text': content};
          }
          try {
            final decoded = jsonDecode(content);
            if (decoded is Map) return decoded.cast<String, Object?>();
          } on FormatException catch (error) {
            AppLogger.instance.event(
              LogEvents.agentRuntimeCodeRpcDecodeDegraded,
              fields: {'failureType': LogValue.errorType(error)},
            );
            // A text tool result is returned as text, as in Hermes' RPC client.
          }
          return {'text': content};
        } finally {
          if (waiting) approvalWaits--;
          activeRpcCalls--;
          reconcileSuspension();
        }
      }

      Future<Map<String, Object?>> rpc(String tool, Map<String, Object?> args) {
        late Future<Map<String, Object?>> owned;
        owned = invokeRpc(
          tool,
          args,
        ).whenComplete(() => pendingRpc.remove(owned));
        pendingRpc.add(owned);
        return owned;
      }

      late final CodeRunResult result;
      var wallExpired = false;
      // The same cap covers un-awaited RPC joins after a successful script.
      totalDeadline = Timer(codeCellMaximumLifetime, () {
        wallExpired = true;
        closeCell();
      });
      try {
        result = await sandbox.runWithRpc(
          request,
          rpc,
          // Ordinary native WebViews cannot park. Their real approval quorum
          // still refunds idle time, bounded by the separate total wall limit.
          clockPaused: () =>
              mayPark() &&
              (executionControl?.supported == true
                  ? physicallySuspended
                  : true),
        );
      } finally {
        closed = true;
        physicallySuspended = false;
        // The sandbox can finish while a script's fire-and-forget RPC is admitted.
        // Success keeps admitted effects alive; timeout/fault already revoked
        // cell authority before the backend began its cleanup joins.
        try {
          await Future.wait(pendingRpc.toList());
        } finally {
          await suspensionWork;
        }
      }
      var timedOut = result.timedOut || wallExpired;
      if (timedOut) cellToken.revokeCell();
      final output =
          result.stdout ??
          result.console.map((entry) => entry['text'] ?? '').join('\n');
      final clipped = truncateCodeStdout(output, maxStdoutBytes);
      final inputPaths = binaryPaths.isEmpty ? sourcePaths : binaryPaths;
      final sourceReference = inputPaths.isEmpty
          ? 'execute_code workspace inputs'
          : inputPaths.take(3).join(', ');
      // A typed binary read also protects short printed previews, but only
      // runs copied from the bytes the cell read: digests, ids and words the
      // code computed stay visible. Ordinary text-only cells retain the less
      // aggressive shared blob detection.
      final protectedOutput = binaryPayloads.isEmpty
          ? clipped.text
          : clipped.text.replaceAllMapped(
              RegExp(r'[A-Za-z0-9+/]{16,}={0,2}'),
              (match) =>
                  binaryPayloads.any(
                    (payload) => payload.contains(
                      match[0]!.replaceAll(RegExp(r'=+$'), ''),
                    ),
                  )
                  ? omitModelBinary(
                      match[0]!,
                      reference: sourceReference,
                      binary: true,
                    )
                  : match[0]!,
            );
      final visibleStdout = protectedOutput == clipped.text
          ? clipped
          : truncateCodeStdout(protectedOutput, maxStdoutBytes);
      final savedFiles = <Map<String, Object?>>[];
      Map<String, Object?>? outputError;
      for (final file in result.outputFiles) {
        if (cellToken.isCancelled ||
            timedOut ||
            result.cancelled ||
            calls >= maxToolCalls ||
            turn.surface.resolve('write_file') == null ||
            !turn.surface.dispatchAllowed('write_file')) {
          outputError = {
            'name': 'OutputWriteFailed',
            'message': 'Code output file could not be saved.',
          };
          break;
        }
        final path = turn.workspace.conversationId == null
            ? '/home/${file.name}'
            : '/chat/${file.name}';
        final mimeType =
            file.mimeType.length <= 128 &&
                RegExp(
                  r'^[a-zA-Z0-9.+-]+/[a-zA-Z0-9.+-]+$',
                ).hasMatch(file.mimeType)
            ? file.mimeType
            : 'application/octet-stream';
        calls++;
        final arguments = <String, Object?>{
          'path': path,
          if (file.isText)
            'content': utf8.decode(file.data, allowMalformed: true)
          else
            'content_base64': base64Encode(file.data),
          'mime_type': mimeType,
        };
        final outcome = dispatcher is RuntimeToolDispatcherImpl
            ? await (dispatcher as RuntimeToolDispatcherImpl).dispatchRaw(
                cell,
                toolCallId: '$executeCodeCallId:output:$calls',
                toolName: 'write_file',
                arguments: arguments,
              )
            : await dispatcher.dispatch(
                cell,
                toolCallId: '$executeCodeCallId:output:$calls',
                toolName: 'write_file',
                arguments: arguments,
              );
        Map<String, Object?>? data;
        try {
          final decoded = jsonDecode(outcome.content);
          if (decoded is Map) data = decoded.cast<String, Object?>();
          // log-hygiene: ignore the failed output write is returned to the model below
        } on FormatException {
          data = {'error': 'invalid_output_write_result'};
        }
        if (outcome.outcome != SessionToolOutcome.ok ||
            data == null ||
            data['error'] != null ||
            data['stale_write_blocked'] == true) {
          outputError = {
            'name': 'OutputWriteFailed',
            'message': 'Code output file could not be saved.',
            // Earlier RPC effects still belong to the cell after this denial.
            if (outcome.outcome == SessionToolOutcome.denied)
              'reason': 'permission_denied',
          };
          break;
        }
        savedFiles.add({
          'path': path,
          if (data['file_id'] is String) 'file_id': data['file_id'],
          'bytes': file.data.length,
          'mime_type': mimeType,
        });
      }
      timedOut = result.timedOut || wallExpired;
      return CodeRpcRunResult(
        stdout: visibleStdout.text,
        stdoutTruncated:
            clipped.truncated ||
            visibleStdout.truncated ||
            protectedOutput != clipped.text,
        error: timedOut
            ? {
                'name': 'TimeoutError',
                'message': wallExpired
                    ? 'Code stopped because it reached the 300-second total time limit, including approval waits.'
                    : 'Code stopped because it ran longer than ${wallClock.inSeconds} seconds.',
              }
            : sandboxFault ?? outputError ?? result.error,
        toolCallsMade: calls.clamp(0, maxToolCalls),
        timedOut: timedOut,
        cancelled:
            !timedOut &&
            result.cancelled &&
            (sandboxFault == null || turn.token.isCancelled),
        rpcCalls: callRecords,
        outputFiles: savedFiles,
        sourceReference: sourceReference,
      );
    } finally {
      totalDeadline?.cancel();
      try {
        await cellToken.restoreParentBackgroundLease();
      } finally {
        await cellToken.dispose();
      }
    }
  }
}

/// Holds Hermes' 40% head, 60% tail stdout split.
class ClippedCodeStdout {
  const ClippedCodeStdout(this.text, this.truncated);
  final String text;
  final bool truncated;
}

/// Clips by UTF-8 bytes and reports when the middle was omitted.
ClippedCodeStdout truncateCodeStdout(String output, int maxBytes) {
  final bytes = utf8.encode(output);
  if (bytes.length <= maxBytes) return ClippedCodeStdout(output, false);
  final head = (maxBytes * 0.4).floor();
  final tail = maxBytes - head;
  final omitted = bytes.length - maxBytes;
  return ClippedCodeStdout(
    '${utf8.decode(bytes.sublist(0, head), allowMalformed: true)}'
    '\n[... $omitted bytes omitted from stdout ...]\n'
    '${utf8.decode(bytes.sublist(bytes.length - tail), allowMalformed: true)}',
    true,
  );
}

/// The encoded bytes of a typed binary read, without its JSON envelope, so
/// paths and other metadata printed by the cell are never mistaken for data.
String _base64Payload(String content) =>
    _contentBase64.firstMatch(content)?.group(1) ?? content;

final _contentBase64 = RegExp(r'"content_base64"\s*:\s*"([A-Za-z0-9+/=]*)"');
