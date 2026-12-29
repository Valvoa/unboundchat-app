// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;

import '../../../../../features/agent/domain/agent_capability.dart';
import '../../../code/agent_code_sandbox.dart';

/// Uses only admitted bytes and bundled PDF.js in the existing offline sandbox.
class PdfTextLayerReader {
  PdfTextLayerReader({
    required this.sandbox,
    Future<String> Function()? loadPdf,
    Future<String> Function()? loadPdfWorker,
  }) : loadPdf =
           loadPdf ??
           (() => rootBundle.loadString('assets/agent_code/pdf.mjs')),
       loadPdfWorker =
           loadPdfWorker ??
           (() => rootBundle.loadString('assets/agent_code/pdf.worker.mjs'));
  final AgentCodeSandbox sandbox;
  final Future<String> Function() loadPdf;
  final Future<String> Function() loadPdfWorker;
  Future<Map<String, dynamic>> read(
    Uint8List bytes,
    PdfReadOperation operation, {
    int page = 1,
    int pages = 1,
    int startChar = 0,
    int maxChars = 12000,
    int maxTextBytes = 24 * 1024,
  }) async {
    operation.requireCurrent();
    if (maxTextBytes < 1 || maxTextBytes > 24 * 1024) {
      throw const PdfTextLayerFailure('pdf_invalid_request');
    }
    if (bytes.length > 8 * 1024 * 1024) {
      throw const PdfTextLayerFailure('pdf_too_large');
    }
    final modules = await operation.wait(
      Future.wait([loadPdf(), loadPdfWorker()]),
    );
    final result = await operation.wait(
      sandbox.run(
        CodeRunRequest(
          code: buildPdfReadProgram(
            page: page,
            pages: pages,
            startChar: startChar,
            maxChars: maxChars,
            maxTextBytes: maxTextBytes,
          ),
          inputs: [
            CodeInputFile(
              name: 'source.pdf',
              mimeType: 'application/pdf',
              data: bytes,
            ),
          ],
          pdfSource: '$_pdfTextRuntimeCompatibility\n${modules[0]}',
          pdfWorkerSource: '$_pdfTextRuntimeCompatibility\n${modules[1]}',
          timeoutMs: operation.remainingMs.clamp(1000, 30000),
          cancellationSignal: operation.cancellationSignal,
        ),
      ),
    );
    if (result.cancelled) throw const AgentCapabilityCancelledException();
    if (result.timedOut) throw const PdfTextLayerFailure('pdf_read_timed_out');
    if (!result.ok) throw const PdfTextLayerFailure('pdf_read_unavailable');
    final payload = result.result;
    if (payload is! Map || utf8.encode(jsonEncode(payload)).length > 30000) {
      throw const PdfTextLayerFailure('pdf_invalid_result');
    }
    if (payload['error_type'] case final String error) {
      throw PdfTextLayerFailure(
        const {
              'pdf_encrypted',
              'pdf_unreadable',
              'pdf_invalid_page',
              'pdf_invalid_offset',
              'pdf_output_limit',
            }.contains(error)
            ? error
            : 'pdf_invalid_result',
      );
    }
    final data = Map<String, dynamic>.from(payload);
    if (!validPdfTextResult(data, page, pages, startChar, maxChars)) {
      throw const PdfTextLayerFailure('pdf_invalid_result');
    }
    operation.requireCurrent();
    return data;
  }
}

// PDF.js 5.6 uses these methods even for plain text (including its document
// fingerprint). Android WebView 133 lacks them. Both modules need the helpers:
// the PDF worker can run in a different JavaScript realm from the reader.
// Keep the bundled library bytes intact and leave native methods untouched.
const _pdfTextRuntimeCompatibility = r'''
for (const prototype of [Map.prototype, WeakMap.prototype]) {
  if (typeof prototype.getOrInsertComputed === 'function') continue;
  Object.defineProperty(prototype, 'getOrInsertComputed', {
    configurable: true, writable: true,
    value: function(key, callback) {
      if (typeof callback !== 'function') throw new TypeError('Invalid callback');
      if (this.has(key)) return this.get(key);
      const value = callback(key);
      this.set(key, value);
      return value;
    }
  });
}
if (typeof Uint8Array.prototype.toHex !== 'function') {
  Object.defineProperty(Uint8Array.prototype, 'toHex', {
    configurable: true, writable: true,
    value: function() {
      let result = '';
      for (const byte of this) result += byte.toString(16).padStart(2, '0');
      return result;
    }
  });
}
''';

/// A bounded, model-visible failure from the offline PDF text-layer reader.
class PdfTextLayerFailure implements Exception {
  const PdfTextLayerFailure(this.code);
  final String code;
}

const pdfTextLimitations =
    'Text layer only. Blank or image-only pages may need OCR. Superscripts/subscripts can flatten; inspect source layout for mathematical quantities.';

bool validPdfTextResult(
  Map<String, dynamic> data,
  int first,
  int count,
  int start,
  int maxChars,
) {
  final total = data['page_count'];
  final rows = data['pages'];
  if (total is! int ||
      total < first ||
      rows is! List ||
      rows.isEmpty ||
      rows.length > count ||
      data['truncated'] is! bool) {
    return false;
  }
  var accepted = 0;
  for (var index = 0; index < rows.length; index++) {
    final row = rows[index];
    if (row is! Map ||
        row['page'] != first + index ||
        row['text'] is! String ||
        row['start_char'] != (index == 0 ? start : 0) ||
        row['end_char'] is! int ||
        row['page_chars'] is! int ||
        !const {
          'complete',
          'partial',
          'no_extractable_text',
        }.contains(row['status'])) {
      return false;
    }
    final text = row['text'] as String;
    final length = text.runes.length;
    if (row['end_char'] != (row['start_char'] as int) + length ||
        (row['end_char'] as int) > (row['page_chars'] as int)) {
      return false;
    }
    accepted += length;
  }
  final next = data['next_page'];
  final nextChar = data['next_char'];
  if (accepted > maxChars || nextChar is! int || nextChar < 0) return false;
  final last = rows.last as Map;
  final complete = last['end_char'] == last['page_chars'];
  if (next == null) return complete && last['page'] == total && nextChar == 0;
  return next is int &&
      next <= total &&
      next == (complete ? (last['page'] as int) + 1 : last['page']) &&
      nextChar == (complete ? 0 : last['end_char']);
}

/// Signals that the owning PDF operation no longer admits work or success.
class PdfReadDeadline implements Exception {
  const PdfReadDeadline();
}

/// Owns only the deadline and wait listeners, never the underlying I/O futures.
class PdfReadOperation {
  PdfReadOperation({
    required this.timeout,
    required this.check,
    required List<Future<void>> cancellationSignals,
    this.elapsedTime,
  }) {
    _clock.start();
    _timer = elapsedTime == null
        ? Timer(timeout, () => _stop(timedOut: true))
        : Timer.periodic(const Duration(milliseconds: 10), (_) {
            if (_elapsed >= timeout) _stop(timedOut: true);
          });
    for (final signal in cancellationSignals) {
      signal.then<void>(
        (_) => _stop(),
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentRuntimeObservationTimedOut
                : LogEvents.agentRuntimeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'pdf_text_layer_reader',
              operation: 'initialize',
              category: 'agent',
            ),
          );
          return _stop();
        },
      );
    }
  }
  final Duration timeout;
  final void Function() check;

  /// Fixtures advance time after actual parser/SQL admission. Normal callers
  /// retain the monotonic stopwatch and the original one-shot deadline timer.
  final Duration Function()? elapsedTime;
  Duration get _elapsed => elapsedTime?.call() ?? _clock.elapsed;
  final _clock = Stopwatch();
  late final Timer _timer;
  final _signal = Completer<void>();
  final _waiters = <void Function()>[];
  bool _timedOut = false;
  bool _stopped = false;
  bool _disposed = false;
  Future<void> get cancellationSignal => _signal.future;
  int get remainingMs => timeout.inMilliseconds - _elapsed.inMilliseconds;
  Object _error() => _timedOut
      ? const PdfReadDeadline()
      : const AgentCapabilityCancelledException();
  void _stop({bool timedOut = false}) {
    if (_disposed || _stopped) return;
    _timedOut = timedOut || _elapsed >= timeout;
    _stopped = true;
    _signal.complete();
    for (final waiter in List<void Function()>.of(_waiters)) {
      waiter();
    }
  }

  void requireCurrent() {
    if (_elapsed >= timeout) _stop(timedOut: true);
    if (_stopped) throw _error();
    check();
  }

  Future<T> wait<T>(Future<T> work) async {
    // A read-only foreign future may already have started before this check.
    // Observe late errors even if the deadline/current-request check throws;
    // active errors still propagate through the same future awaited below.
    work.ignore();
    requireCurrent();
    final stopped = Completer<T>();
    void onStop() {
      if (!stopped.isCompleted) stopped.completeError(_error());
    }

    _waiters.add(onStop);
    try {
      // Future.any observes a late success/error on the losing foreign future.
      final value = await Future.any<T>([work, stopped.future]);
      requireCurrent();
      return value;
    } finally {
      _waiters.remove(onStop);
    }
  }

  void dispose() {
    _disposed = true;
    _timer.cancel();
    _waiters.clear();
  }
}

/// Only numeric options enter this trusted program; document bytes arrive as a
/// sandbox input, never as a physical file path or an executable program.
String buildPdfReadProgram({
  required int page,
  required int pages,
  required int startChar,
  required int maxChars,
  int maxTextBytes = 24 * 1024,
}) =>
    'const options=${jsonEncode({'page': page, 'pages': pages, 'start': startChar, 'chars': maxChars, 'textBytes': maxTextBytes})};\n$pdfReadProgramBody';

const pdfReadProgramBody = r'''
let doc;
try {
  doc = await PDFJS.getDocument({data:await ub.readBytes('source.pdf'),isEvalSupported:false}).promise;
  if (options.page > doc.numPages) return {error_type:'pdf_invalid_page'};
  const rows = [];
  const encoder = new TextEncoder();
  let charsLeft = options.chars, bytesLeft = options.textBytes;
  let nextPage = options.page, nextChar = options.start, truncated = false;
  const lastPage = Math.min(doc.numPages,options.page+options.pages-1);
  for (let n=options.page;n<=lastPage;n++) {
    if (charsLeft === 0) { truncated=true; break; }
    const page = await doc.getPage(n);
    const content = await page.getTextContent();
    const start = n === options.page ? options.start : 0;
    let position=0, end=start, hasText=false, cut=false;
    const chunks=[];
    for (const item of content.items) {
      if (typeof item.str !== 'string') continue;
      for (const cp of item.str+(item.hasEOL ? '\n' : '')) {
        if (/\S/u.test(cp)) hasText=true;
        if (position >= start && !cut) {
          // JSON escaping also costs bytes; control characters must not evade
          // the hard result admission budget. Iterate codepoints, not UTF-16.
          const cost=encoder.encode(JSON.stringify(cp)).length-2;
          if (charsLeft === 0 || cost > bytesLeft) cut=true;
          else { chunks.push(cp); charsLeft--; bytesLeft-=cost; end++; }
        }
        position++;
      }
    }
    if (start > position) return {error_type:'pdf_invalid_offset'};
    const partial=end < position;
    rows.push({page:n,text:chunks.join(''),start_char:start,end_char:end,page_chars:position,
      status:partial ? 'partial' : hasText ? 'complete' : 'no_extractable_text'});
    nextPage=partial ? n : n < doc.numPages ? n+1 : null;
    nextChar=partial ? end : 0;
    if (partial) { truncated=true; break; }
  }
  const result={page_count:doc.numPages,pages:rows,truncated,next_page:nextPage,next_char:nextChar};
  if (encoder.encode(JSON.stringify(result)).length > 30000) return {error_type:'pdf_output_limit'};
  return result;
} catch (error) {
  return {error_type:error?.name === 'PasswordException' ? 'pdf_encrypted' : 'pdf_unreadable'};
} finally {
  if (doc) await doc.destroy();
}
''';
