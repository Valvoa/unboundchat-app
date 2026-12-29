// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import 'agent_code_sandbox.dart' show CodeNativeCleanupDebt;

/// Fixed document limits; these do not change the public code sandbox limits.
const fixedPdfInputBytes = 25 * 1024 * 1024;
const fixedPdfTextUnits = 25 * 1024 * 1024;
const fixedPdfTextBytes = 3 * fixedPdfTextUnits;
const fixedPdfChunkBytes = 64 * 1024;
const fixedPdfFrameBytes = 512 * 1024;
const fixedPdfWorkBudget = Duration(seconds: 60);

/// Content-free outcome of extracting an original PDF's text layer.
enum FixedPdfCategory {
  complete,
  empty,
  encrypted,
  malformed,
  unsupportedResource,
  tooLarge,
  timeout,
  canceled,
  unavailable,
}

/// Original immutable bytes and an optional denial-only owner guard.
final class FixedPdfRequest {
  factory FixedPdfRequest({
    required Uint8List bytes,
    Future<void>? cancellationSignal,
    void Function()? checkCurrent,
  }) {
    if (bytes.length > fixedPdfInputBytes) {
      throw ArgumentError('PDF exceeds the fixed source bound.');
    }
    return FixedPdfRequest._(
      Uint8List.fromList(bytes).asUnmodifiableView(),
      cancellationSignal,
      checkCurrent,
    );
  }
  FixedPdfRequest._(this.bytes, this.cancellationSignal, this.checkCurrent);
  final Uint8List bytes;
  final Future<void>? cancellationSignal;
  final void Function()? checkCurrent;
}

/// Text is published only after the exact parser and native owner have joined.
final class FixedPdfResult {
  const FixedPdfResult(this.category, {this.text = '', this.pages = 0});
  final FixedPdfCategory category;
  final String text;
  final int pages;
}

/// Optional bytes-only capability; it exposes no user code, RPC, path or URL.
abstract interface class AgentPdfTextBackend {
  Future<FixedPdfResult> readPdfText(FixedPdfRequest request);
}

/// Public bundled programs are cached independently of all document bytes.
final class FixedPdfPrograms {
  FixedPdfPrograms._(this.parser, this.pdf, this.worker);
  final String parser;
  final String pdf;
  final String worker;
  static Future<FixedPdfPrograms>? _loaded;
  static Future<FixedPdfPrograms> load() => _loaded ??= _load();
  static Future<FixedPdfPrograms> _load() async {
    final programs = await Future.wait([
      rootBundle.loadString('assets/agent_code/fixed_pdf_text.mjs'),
      rootBundle.loadString('assets/agent_code/pdf.mjs'),
      rootBundle.loadString('assets/agent_code/pdf.worker.mjs'),
    ]);
    return FixedPdfPrograms._(programs[0], programs[1], programs[2]);
  }

  Map<String, Object?> payload(FixedPdfRequest request) => {
    'id': 1,
    'type': 'fixed_pdf',
    'bytes': request.bytes.length,
    'base64': base64Encode(request.bytes),
    'parser': parser,
    'pdf': pdf,
    'pdfWorker': worker,
  };
}

/// The handle owns opening, parsing, and all native destruction futures.
/// close must join those actual futures, including a never-completed start.
abstract interface class FixedPdfNativeHandle {
  Future<Map<String, dynamic>> run(
    FixedPdfRequest request,
    FixedPdfPrograms programs,
    void Function(Map<String, dynamic>) acceptChunk,
  );
  Future<void> close();
  Future<void> get actualRetirement;
}

/// Validates acknowledged frames before retaining text or publishing a result.
final class FixedPdfTextCollector {
  final _text = StringBuffer();
  var _frames = 0;
  var _units = 0;
  var _bytes = 0;
  var _terminal = false;

  void add(Map<String, dynamic> frame) {
    if (_terminal ||
        frame.length != 5 ||
        frame['type'] != 'pdf_chunk' ||
        frame['index'] != _frames ||
        frame['text'] is! String) {
      throw const FormatException('Invalid PDF frame.');
    }
    final text = frame['text'] as String;
    // A strict scalar roundtrip also rejects isolated UTF16 surrogates.
    final encoded = utf8.encode(text);
    if (text.isEmpty ||
        text.length > fixedPdfChunkBytes ||
        utf8.decode(encoded) != text ||
        encoded.length > fixedPdfChunkBytes ||
        utf8.encode(jsonEncode(frame)).length > fixedPdfFrameBytes ||
        frame['utf16'] != text.length ||
        frame['utf8'] != encoded.length ||
        _units + text.length > fixedPdfTextUnits ||
        _bytes + encoded.length > fixedPdfTextBytes) {
      throw const FormatException('PDF text bound or counters invalid.');
    }
    _frames++;
    _units += text.length;
    _bytes += encoded.length;
    _text.write(text);
  }

  FixedPdfResult finish(Map<String, dynamic> frame) {
    if (_terminal ||
        frame.length != 6 ||
        frame['type'] != 'pdf_done' ||
        frame['frames'] != _frames ||
        frame['utf16'] != _units ||
        frame['utf8'] != _bytes ||
        frame['pages'] is! int ||
        (frame['pages'] as int) < 0) {
      throw const FormatException('Invalid PDF terminal receipt.');
    }
    _terminal = true;
    final category = FixedPdfCategory.values
        .where((value) => value.name == frame['category'])
        .firstOrNull;
    if (category == null ||
        category == FixedPdfCategory.timeout ||
        category == FixedPdfCategory.canceled ||
        category == FixedPdfCategory.unavailable ||
        category == FixedPdfCategory.complete && _units == 0 ||
        category == FixedPdfCategory.complete && (frame['pages'] as int) == 0) {
      throw const FormatException('Invalid PDF category.');
    }
    return FixedPdfResult(
      category,
      text: category == FixedPdfCategory.complete ? _text.toString() : '',
      pages: frame['pages'] as int,
    );
  }
}

final class _PdfStop {
  final result = Completer<FixedPdfCategory>();
  bool closed = false;
  void stop(FixedPdfCategory reason) {
    if (!closed && !result.isCompleted) result.complete(reason);
  }
}

/// A deadline revokes admission; it never substitutes for actual native close.
/// [workBudget] is supplied by native fixtures that prove transport limits
/// independently of CPU speed; normal backends retain [fixedPdfWorkBudget].
Future<FixedPdfResult> runOwnedFixedPdf(
  FixedPdfRequest request,
  FixedPdfNativeHandle handle, {
  Duration workBudget = fixedPdfWorkBudget,
}) async {
  final stop = _PdfStop();
  final weakStop = WeakReference(stop);
  if (request.cancellationSignal case final signal?) {
    unawaited(
      signal.then<void>(
        (_) {
          weakStop.target?.stop(FixedPdfCategory.canceled);
        },
        onError: (Object error) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentCodeObservationTimedOut
                : LogEvents.agentCodeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'fixed_pdf_parser',
              operation: 'run_owned_fixed_pdf',
              category: 'agent',
            ),
          );

          weakStop.target?.stop(FixedPdfCategory.canceled);
        },
      ),
    );
  }
  void check() {
    request.checkCurrent?.call();
    if (stop.result.isCompleted) throw StateError('PDF admission revoked.');
  }

  final deadline = Timer(workBudget, () => stop.stop(FixedPdfCategory.timeout));
  final guard = Timer.periodic(const Duration(milliseconds: 100), (_) {
    try {
      request.checkCurrent?.call();
      // log-hygiene: ignore revoked owner is returned categorically only after its actual native close joins.
    } on Object {
      stop.stop(FixedPdfCategory.canceled);
    }
  });
  Future<FixedPdfResult>? work;
  var result = const FixedPdfResult(FixedPdfCategory.unavailable);
  try {
    check();
    final programs = await FixedPdfPrograms.load();
    check();
    final collector = FixedPdfTextCollector();
    work =
        Future<Map<String, dynamic>>.sync(
              () => handle.run(request, programs, (frame) {
                check();
                collector.add(frame);
              }),
            )
            .then((receipt) {
              check();
              return collector.finish(receipt);
            })
            .onError((Object error, StackTrace stack) {
              AppLogger.instance.event(
                error is TimeoutException
                    ? LogEvents.agentCodeObservationTimedOut
                    : LogEvents.agentCodeObservationDegraded,
                fields: asyncFailureFields(
                  error,
                  source: 'fixed_pdf_parser',
                  operation: 'run_owned_fixed_pdf',
                  category: 'agent',
                ),
              );
              // Only a validated parser receipt can diagnose a malformed PDF.
              // Startup, transport and frame-protocol failures describe the reader.
              return FixedPdfResult(
                error is TimeoutException
                    ? FixedPdfCategory.timeout
                    : FixedPdfCategory.unavailable,
              );
            });
    result = await Future.any([
      work,
      stop.result.future.then(FixedPdfResult.new),
    ]);
    // log-hygiene: ignore categorical refusal reaches the owning document caller after cleanup below.
  } on Object {
    result = FixedPdfResult(
      stop.result.isCompleted
          ? await stop.result.future
          : FixedPdfCategory.unavailable,
    );
  } finally {
    deadline.cancel();
    guard.cancel();
    try {
      await handle.close();
      await handle.actualRetirement;
    } on CodeNativeCleanupDebt {
      rethrow;
    } on Object {
      throw CodeNativeCleanupDebt(
        owner: handle,
        actualRetirement: handle.actualRetirement,
      );
    }
    // Observe the real method, not just the cancellation/deadline race.
    await work;
    stop.closed = true;
  }
  // Identity may change while destruction is held: it cannot publish old text.
  try {
    request.checkCurrent?.call();
    // log-hygiene: ignore the stale original owner produces a categorical canceled outcome.
  } on Object {
    return const FixedPdfResult(FixedPdfCategory.canceled);
  }
  return stop.result.isCompleted
      ? FixedPdfResult(await stop.result.future)
      : result;
}
