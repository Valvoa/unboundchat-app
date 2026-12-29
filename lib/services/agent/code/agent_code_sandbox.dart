// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'playwright_code_sandbox.dart';
import 'fixed_pdf_parser.dart';
import 'webview_code_sandbox.dart';

const codeMaxInputBytes = 20 * 1024 * 1024;
const codeMaxOutputBytes = 10 * 1024 * 1024;

final agentCodeSandboxProvider = Provider<AgentCodeSandbox>((ref) {
  final engine = createCodeSandbox();
  return LimitedCodeSandbox(engine);
});

AgentCodeSandbox createCodeSandbox({TargetPlatform? platform}) {
  if (kIsWeb) return const UnavailableCodeSandbox();
  final selected = platform ?? defaultTargetPlatform;
  return switch (selected) {
    TargetPlatform.linux => PlaywrightCodeSandbox(),
    TargetPlatform.android ||
    TargetPlatform.iOS ||
    TargetPlatform.macOS ||
    TargetPlatform.windows => WebViewCodeSandbox(platform: selected),
    _ => const UnavailableCodeSandbox(),
  };
}

abstract interface class AgentCodeSandbox {
  Future<CodeRunResult> run(CodeRunRequest request);
}

/// Handles one tool call made by JavaScript inside the isolated sandbox.
typedef CodeRpcHandler =
    Future<Map<String, Object?>> Function(
      String tool,
      Map<String, Object?> arguments,
    );

/// Adds the bounded tool RPC channel to an existing code sandbox.
abstract interface class AgentCodeRpcSandbox implements AgentCodeSandbox {
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  });
}

/// Actual native cleanup is unproved; the original owner and join stay alive.
/// Execution errors with a successfully retired graph must not use this type.
final class CodeNativeCleanupDebt implements Exception {
  const CodeNativeCleanupDebt({
    required this.owner,
    required this.actualRetirement,
  });
  final Object owner;
  final Future<void> actualRetirement;
  @override
  String toString() => 'Code native cleanup is unproved.';
}

/// Receipt-backed control of exactly one backend-owned execution graph.
/// Unsupported backends never supply this capability.
abstract interface class CodeExecutionControl {
  bool get supported;
  bool get isPaused;
  set onRevoked(void Function()? callback);
  Future<void> pause();
  Future<void> resume();
}

/// A workspace file handed to a sandbox run as bytes, never as a path.
class CodeInputFile {
  const CodeInputFile({
    required this.name,
    required this.mimeType,
    required this.data,
  });
  final String name;
  final String mimeType;
  final Uint8List data;

  Map<String, Object?> toPayload() => {
    'name': name,
    'mime_type': mimeType,
    'bytes': data.length,
    'base64': base64Encode(data),
  };
}

/// Bounded code, inputs and timeout for one sandbox execution.
class CodeRunRequest {
  CodeRunRequest({
    required this.code,
    this.inputs = const [],
    this.timeoutMs = 15000,
    this.cancellationSignal,
    this.onExecutionControl,
    this.onWorkTimeout,
    this.onAdmissionClosed,
    this.rpc = false,
    this.stdlibSource = '',
    this.pdfSource = '',
    this.pdfWorkerSource = '',
    this.xlsxSource = '',
  }) {
    if (code.isEmpty || code.length > 40000) {
      throw ArgumentError.value(code.length, 'code');
    }
    if (timeoutMs < 1000 || timeoutMs > (rpc ? 300000 : 60000)) {
      throw ArgumentError.value(timeoutMs, 'timeoutMs');
    }
    if (inputs.length > 10) throw ArgumentError.value(inputs.length, 'inputs');
    if (inputs.fold<int>(0, (sum, file) => sum + file.data.length) >
        codeMaxInputBytes) {
      throw ArgumentError('Inputs exceed 20 MB');
    }
    for (final file in inputs) {
      if (safeCodeFileName(file.name) != file.name) {
        throw ArgumentError('Invalid input name');
      }
    }
  }

  final String code;
  final List<CodeInputFile> inputs;
  final int timeoutMs;
  final Future<void>? cancellationSignal;

  /// Local backend capability, never serialized or supplied by JavaScript.
  final void Function(CodeExecutionControl control)? onExecutionControl;

  /// Revokes the existing owner before cleanup joins after internal expiry.
  final void Function()? onWorkTimeout;

  /// Closes RPC authority before joining admitted effects on every exit path.
  final void Function()? onAdmissionClosed;
  final bool rpc;
  final String stdlibSource;
  final String pdfSource;
  final String pdfWorkerSource;
  final String xlsxSource;
}

String safeCodeFileName(String name) {
  final normalized = name.replaceAll('\\', '/').split('/').last;
  final cleaned = normalized.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '').trim();
  if (cleaned.isEmpty ||
      cleaned == '.' ||
      cleaned == '..' ||
      cleaned.length > 120) {
    throw ArgumentError('Invalid file name');
  }
  return cleaned;
}

/// A file the sandboxed code wrote with `ub.writeFile`.
class CodeOutputFile {
  const CodeOutputFile({
    required this.name,
    required this.mimeType,
    required this.data,
    required this.isText,
  });
  final String name;
  final String mimeType;
  final Uint8List data;
  final bool isText;
}

/// Outcome of one sandbox run: result value, console, files, error or timeout.
class CodeRunResult {
  const CodeRunResult({
    required this.ok,
    required this.result,
    required this.console,
    required this.outputFiles,
    required this.elapsedMs,
    required this.timedOut,
    this.error,
    this.cancelled = false,
    this.stdout,
  });

  factory CodeRunResult.fromPayload(Map<String, dynamic> payload) {
    final files = <CodeOutputFile>[];
    var total = 0;
    for (final raw in (payload['output_files'] as List? ?? const [])) {
      if (raw is! Map) throw const FormatException('Invalid output');
      final name = safeCodeFileName(raw['name'] as String);
      final bytes = base64Decode(raw['base64'] as String);
      total += bytes.length;
      if (files.length >= 10 || total > codeMaxOutputBytes) {
        throw const FormatException('Output limit exceeded');
      }
      files.add(
        CodeOutputFile(
          name: name,
          mimeType: raw['mime_type'] as String? ?? 'application/octet-stream',
          data: bytes,
          isText: raw['is_text'] == true,
        ),
      );
    }
    final console = (payload['console'] as List? ?? const [])
        .whereType<Map>()
        .map(
          (entry) => {
            'level': entry['level']?.toString() ?? 'log',
            'text': entry['text']?.toString() ?? '',
          },
        )
        .toList();
    var consoleBytes = 0;
    final clippedConsole = <Map<String, String>>[];
    for (final entry in console) {
      final available = 32768 - consoleBytes;
      if (available <= 11) break;
      final text = entry['text']!;
      final bytes = utf8.encode(text);
      var clipped = bytes.length > available
          ? '${utf8.decode(bytes.take(available - 11).toList(), allowMalformed: true)}[truncated]'
          : text;
      while (utf8.encode(clipped).length > available) {
        clipped = '${clipped.substring(0, clipped.length - 12)}[truncated]';
      }
      clippedConsole.add({'level': entry['level']!, 'text': clipped});
      consoleBytes += utf8.encode(clipped).length;
    }
    Object? result = payload['result'];
    if (utf8.encode(jsonEncode(result)).length > 32768) {
      result = '[truncated: result exceeded 32 KB]';
    }
    final rawError = payload['error'];
    Map<String, Object?>? error;
    if (rawError is Map) {
      final message = rawError['message']?.toString() ?? '';
      error = {
        'name': rawError['name']?.toString() ?? 'Error',
        'message': message.length > 600 ? message.substring(0, 600) : message,
        if (rawError['line'] is int) 'line': rawError['line'],
        if (rawError['column'] is int) 'column': rawError['column'],
      };
    }
    return CodeRunResult(
      ok: payload['ok'] == true,
      result: result,
      console: clippedConsole,
      outputFiles: files,
      error: error,
      elapsedMs: payload['elapsed_ms'] is int
          ? payload['elapsed_ms'] as int
          : 0,
      timedOut: payload['timed_out'] == true,
      stdout: payload['stdout'] is String ? payload['stdout'] as String : null,
    );
  }

  factory CodeRunResult.timedOut(int elapsedMs) => CodeRunResult(
    ok: false,
    result: null,
    console: const [],
    outputFiles: const [],
    elapsedMs: elapsedMs,
    timedOut: true,
  );
  factory CodeRunResult.cancelled(int elapsedMs) => CodeRunResult(
    ok: false,
    result: null,
    console: const [],
    outputFiles: const [],
    elapsedMs: elapsedMs,
    timedOut: false,
    cancelled: true,
  );

  final bool ok;
  final Object? result;
  final List<Map<String, String>> console;
  final List<CodeOutputFile> outputFiles;
  final Map<String, Object?>? error;
  final int elapsedMs;
  final bool timedOut;
  final bool cancelled;
  final String? stdout;
}

/// Sandbox for platforms without a browser engine; every run fails clearly.
class UnavailableCodeSandbox implements AgentCodeRpcSandbox {
  const UnavailableCodeSandbox();
  @override
  Future<CodeRunResult> run(CodeRunRequest request) async =>
      const CodeRunResult(
        ok: false,
        result: null,
        console: [],
        outputFiles: [],
        elapsedMs: 0,
        timedOut: false,
        error: {
          'name': 'Unavailable',
          'message': 'Code execution is unavailable on this device.',
        },
      );

  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) => run(request);
}

/// One process-wide queue keeps expensive browser engines from piling up.
class LimitedCodeSandbox implements AgentCodeRpcSandbox, AgentPdfTextBackend {
  LimitedCodeSandbox(this.inner);
  final AgentCodeSandbox inner;
  static int _active = 0;
  static final _waiters = <Completer<bool>>[];
  // At most the two admitted permits can acquire native-cleanup debt.
  static final _nativeDebts = <CodeNativeCleanupDebt>{};

  @override
  Future<CodeRunResult> run(CodeRunRequest request) async {
    return _queued(
      request.cancellationSignal,
      () => CodeRunResult.cancelled(0),
      () => inner.run(request),
    );
  }

  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) => _queued(
    request.cancellationSignal,
    () => CodeRunResult.cancelled(0),
    () {
      if (inner case AgentCodeRpcSandbox rpcSandbox) {
        return rpcSandbox.runWithRpc(
          request,
          handler,
          clockPaused: clockPaused,
        );
      }
      return Future.value(
        const CodeRunResult(
          ok: false,
          result: null,
          console: [],
          outputFiles: [],
          elapsedMs: 0,
          timedOut: false,
          error: {'name': 'Unavailable', 'message': 'Tool RPC is unavailable.'},
        ),
      );
    },
  );

  @override
  Future<FixedPdfResult> readPdfText(FixedPdfRequest request) => _queued(
    request.cancellationSignal,
    () => const FixedPdfResult(FixedPdfCategory.canceled),
    () {
      request.checkCurrent?.call();
      final backend = inner;
      if (backend case AgentPdfTextBackend pdfBackend) {
        return pdfBackend.readPdfText(request);
      }
      return Future.value(const FixedPdfResult(FixedPdfCategory.unavailable));
    },
  );

  Future<T> _queued<T>(
    Future<void>? cancellationSignal,
    T Function() canceled,
    Future<T> Function() work,
  ) async {
    if (_active >= 2) {
      final waiter = Completer<bool>();
      _waiters.add(waiter);
      final entered = await (cancellationSignal == null
          ? waiter.future
          : Future.any([
              waiter.future,
              cancellationSignal.then(
                (_) => false,
                onError: (Object error) {
                  AppLogger.instance.event(
                    error is TimeoutException
                        ? LogEvents.agentCodeObservationTimedOut
                        : LogEvents.agentCodeObservationDegraded,
                    fields: asyncFailureFields(
                      error,
                      source: 'agent_code_sandbox',
                      operation: 'queued',
                      category: 'agent',
                    ),
                  );
                  return false;
                },
              ),
            ]));
      if (!entered) {
        if (waiter.isCompleted) {
          if (_waiters.isEmpty) {
            _active--;
          } else {
            _waiters.removeAt(0).complete(true);
          }
        } else {
          _waiters.remove(waiter);
        }
        return canceled();
      }
    } else {
      _active++;
    }
    var retained = false;
    try {
      return await work();
    } on CodeNativeCleanupDebt catch (debt) {
      retained = true;
      _nativeDebts.add(debt);
      unawaited(
        debt.actualRetirement.then<void>(
          (_) {
            if (_nativeDebts.remove(debt)) _releasePermit();
          },
          onError: (Object error) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.agentCodeObservationTimedOut
                  : LogEvents.agentCodeObservationDegraded,
              fields: asyncFailureFields(
                error,
                source: 'agent_code_sandbox',
                operation: 'queued',
                category: 'agent',
              ),
            );

            // The original owner remains retained; failure cannot prove retirement.
          },
        ),
      );
      rethrow;
    } finally {
      if (!retained) _releasePermit();
    }
  }

  static void _releasePermit() {
    if (_waiters.isEmpty) {
      _active--;
    } else {
      _waiters.removeAt(0).complete(true);
    }
  }
}
