// SPDX-License-Identifier: MIT
part of 'agent_document_service.dart';

/// The ordinary workspace source and stored text budgets, independently metered.
const agentOfficeTextInputBytes = 25 * 1024 * 1024;

/// Maximum stored-text UTF-16 units, including original line separators.
const agentOfficeTextUtf16Units = 25 * 1024 * 1024;

/// Independently metered UTF-8 bytes; no text is truncated to this bound.
const agentOfficeTextUtf8Bytes = 75 * 1024 * 1024;
const _officeTextWorkBudget = Duration(seconds: 60);

/// Content-free outcomes of extraction from the original selected bytes.
enum AgentOfficeTextCategory {
  complete,
  empty,
  unsupported,
  malformed,
  tooLarge,
  canceled,
  timeout,
  unavailable,
}

/// Text derived from bytes, independent of any stored legacy preview.
final class AgentOfficeTextResult {
  const AgentOfficeTextResult({required this.category, this.text = ''});

  /// A categorical outcome without raw parser messages, paths or content.
  final AgentOfficeTextCategory category;

  /// Full derived text on success; every failure carries an empty string.
  final String text;
}

/// Bounded full-text extraction, separate from editing and outline previews.
extension AgentDocumentOfficeText on AgentDocumentService {
  /// Reads copied original bytes and joins the actual Office worker exit.
  /// The optional guard may deny publication and cannot authorize any I/O.
  Future<AgentOfficeTextResult> readOfficeText({
    required Uint8List bytes,
    required AgentDocumentFormat format,
    Future<void>? cancellationSignal,
    void Function()? checkCurrent,
  }) async {
    final owner = _OfficeTextOwner(checkCurrent);
    if (!owner.check()) {
      return const AgentOfficeTextResult(
        category: AgentOfficeTextCategory.canceled,
      );
    }
    if (bytes.length > agentOfficeTextInputBytes) {
      return const AgentOfficeTextResult(
        category: AgentOfficeTextCategory.tooLarge,
      );
    }
    if (format != AgentDocumentFormat.pptx) {
      return const AgentOfficeTextResult(
        category: AgentOfficeTextCategory.unsupported,
      );
    }
    final original = Uint8List.fromList(bytes);
    final work = _officeTextCapture(
      original,
      format,
      _officeExpansionLimitBytes,
    );
    owner.observe(cancellationSignal);
    try {
      owner.start();
      if (!owner.check()) {
        return const AgentOfficeTextResult(
          category: AgentOfficeTextCategory.canceled,
        );
      }
      final result = await _runOfficeWork(
        work,
        cancellationSignal: owner.cancellation.future,
      );
      // _runOfficeWork has joined the original worker's actual onExit event.
      // A guard may deny this result, including during the exit join.
      if (!owner.check() || owner.outcome != null) {
        return AgentOfficeTextResult(
          category: owner.outcome ?? AgentOfficeTextCategory.canceled,
        );
      }
      return result;
      // log-hygiene: ignore readOfficeText returns cancellation only after the original worker exit joins.
    } on AgentRunCancelledException {
      return AgentOfficeTextResult(
        category: owner.outcome ?? AgentOfficeTextCategory.canceled,
      );
      // log-hygiene: ignore readOfficeText publishes categorical unavailable after the original worker exit joins.
    } catch (error) {
      // The remote failure is deliberately represented without content or paths.
      return AgentOfficeTextResult(
        category: owner.outcome ?? AgentOfficeTextCategory.unavailable,
      );
    } finally {
      owner.finish();
    }
  }
}

// This capture factory cannot retain the service, account guard, repository,
// database or storage owner in the worker closure. Its data is bytes and enums.
AgentOfficeTextResult Function() _officeTextCapture(
  Uint8List bytes,
  AgentDocumentFormat format,
  int expansionLimit,
) =>
    () => _extractOfficeText(bytes, format, expansionLimit);

AgentOfficeTextResult _extractOfficeText(
  Uint8List bytes,
  AgentDocumentFormat format,
  int expansionLimit,
) {
  if (format != AgentDocumentFormat.pptx) {
    return const AgentOfficeTextResult(
      category: AgentOfficeTextCategory.unsupported,
    );
  }
  try {
    final archive = _decodeArchive(
      bytes,
      _newOfficeBudget(expansionLimit, null, null),
    );
    final output = _OfficeTextAccumulator();
    _pptxText(archive, appendLine: output.appendLine);
    final text = output.toString();
    return AgentOfficeTextResult(
      category: text.isEmpty
          ? AgentOfficeTextCategory.empty
          : AgentOfficeTextCategory.complete,
      text: text,
    );
    // log-hygiene: ignore readOfficeText returns typed tooLarge after native worker exit; no partial text is returned.
  } on _OfficeTextLimitException {
    return const AgentOfficeTextResult(
      category: AgentOfficeTextCategory.tooLarge,
    );
    // log-hygiene: ignore readOfficeText returns typed tooLarge after native worker exit; original archive bound remains.
  } on _OfficePackageLimitException {
    return const AgentOfficeTextResult(
      category: AgentOfficeTextCategory.tooLarge,
    );
    // log-hygiene: ignore readOfficeText returns typed malformed after native worker exit; parser text is never exposed.
  } on FormatException {
    return const AgentOfficeTextResult(
      category: AgentOfficeTextCategory.malformed,
    );
    // log-hygiene: ignore readOfficeText returns typed malformed after native worker exit; XML text is never exposed.
  } on XmlException {
    return const AgentOfficeTextResult(
      category: AgentOfficeTextCategory.malformed,
    );
  }
}

final class _OfficeTextLimitException implements Exception {}

final class _OfficeTextAccumulator {
  final _buffer = StringBuffer();
  var _utf16 = 0;
  var _utf8 = 0;

  void appendLine(String text) {
    final units = text.length + 1;
    if (units > agentOfficeTextUtf16Units - _utf16) {
      throw _OfficeTextLimitException();
    }
    var bytes = 1; // Original writeln separator.
    for (final scalar in text.runes) {
      bytes += scalar <= 0x7f
          ? 1
          : scalar <= 0x7ff
          ? 2
          : scalar <= 0xffff
          ? 3
          : 4;
      if (bytes > agentOfficeTextUtf8Bytes - _utf8) {
        throw _OfficeTextLimitException();
      }
    }
    _utf16 += units;
    _utf8 += bytes;
    _buffer.writeln(text);
  }

  @override
  String toString() => _buffer.toString();
}

final class _OfficeTextOwner {
  _OfficeTextOwner(this.guard);
  final void Function()? guard;
  final cancellation = Completer<void>();
  AgentOfficeTextCategory? outcome;
  Timer? _deadline;
  Timer? _guardCheck;
  var _finished = false;

  bool check() {
    if (_finished || outcome != null) {
      return false;
    }
    try {
      guard?.call();
      return true;
      // log-hygiene: ignore readOfficeText returns canceled for this denied owner after its admitted native work joins.
    } catch (error) {
      // The original authority denies; its content-free category reaches caller.
      cancel(AgentOfficeTextCategory.canceled);
      return false;
    }
  }

  void observe(Future<void>? signal) {
    if (signal == null) {
      return;
    }
    final reference = WeakReference(this);
    unawaited(
      signal.then<void>(
        (_) => reference.target?.cancel(AgentOfficeTextCategory.canceled),
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentDocumentWorkerTimedOut
                : LogEvents.agentDocumentWorkerDegraded,
            fields: asyncFailureFields(
              error,
              source: 'agent_document_text',
              operation: 'observe',
              category: 'agent',
            ),
          );

          reference.target?.cancel(AgentOfficeTextCategory.canceled);
        },
      ),
    );
  }

  void start() {
    _deadline = Timer(
      _officeTextWorkBudget,
      () => cancel(AgentOfficeTextCategory.timeout),
    );
    if (guard != null) {
      _guardCheck = Timer.periodic(
        const Duration(milliseconds: 100),
        (_) => check(),
      );
    }
  }

  void cancel(AgentOfficeTextCategory reason) {
    if (_finished || outcome != null) {
      return;
    }
    outcome = reason;
    if (!cancellation.isCompleted) {
      cancellation.complete();
    }
  }

  void finish() {
    _finished = true;
    _deadline?.cancel();
    _guardCheck?.cancel();
    // Release the original worker signal's listener after its actual join.
    if (!cancellation.isCompleted) {
      cancellation.complete();
    }
  }
}
