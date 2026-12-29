// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';

import 'package:http/http.dart' as http;

import '../../../core/async/bounded.dart';
import '../../logging/log_event.dart';
import '../../logging/log_events.dart';
import '../backup_models.dart';

/// Maximum idle time for a remote backup transport.
const backupTransportStallTimeout = Duration(seconds: 45);

/// Conservative floor used when a transport hides progress within a block.
const backupMinimumBytesPerSecond = 16 * 1024;

/// Allows a buffered block to drain at 16 KiB/s before declaring it stalled.
Duration backupBlockStallTimeout(int bytes, Duration minimum) {
  final transfer = Duration(
    microseconds:
        (bytes * Duration.microsecondsPerSecond / backupMinimumBytesPerSecond)
            .ceil(),
  );
  return transfer > minimum ? transfer : minimum;
}

/// Limits source batches so Drive cannot pause them across many chunk requests.
Stream<List<int>> backupUploadChunks(
  Stream<List<int>> source,
  int chunkBytes,
) async* {
  await for (final bytes in source) {
    for (var offset = 0; offset < bytes.length; offset += chunkBytes) {
      final end = offset + chunkBytes;
      yield bytes.sublist(offset, end < bytes.length ? end : bytes.length);
    }
  }
}

/// Local writes have no progress callback to reset a 45 s idle timer.
/// A multi-hundred-megabyte backup to a slow USB disk legitimately takes minutes.
/// Ten minutes never trips on a working disk and turns a dead network mount
/// from "forever" into a reported outcome.
const localFileStallTimeout = Duration(minutes: 10);

/// The transport stopped making progress; its outcome is not known.
final class BackupTransportStall extends TimeoutException {
  /// Creates a content-free timeout suitable for transport diagnostics.
  BackupTransportStall() : super('Backup transport stalled');
}

/// An idle deadline that extends while a transfer makes progress.
final class BackupStallGuard {
  /// Creates a single-use guard with a positive idle window.
  BackupStallGuard(this.within) {
    if (within <= Duration.zero) {
      throw ArgumentError.value(within, 'within', 'must be positive');
    }
  }

  /// The idle window, rather than a limit on total transfer time.
  final Duration within;
  final _stalled = Completer<Never>();
  Timer? _timer;
  bool _running = false;
  bool _used = false;

  /// Restarts the window, allowing [bytes] to drain when progress is hidden.
  void touch({int bytes = 0}) {
    if (!_running || _stalled.isCompleted) return;
    _timer?.cancel();
    _timer = Timer(backupBlockStallTimeout(bytes, within), () {
      _stalled.completeError(BackupTransportStall());
    });
  }

  /// Waits for completion or inactivity and always releases its timer.
  ///
  /// A late transport completion stays observed but cannot turn UNKNOWN into
  /// success. The provider's reconciliation path must resolve that outcome.
  Future<T> run<T>(Future<T> operation) async {
    if (_used) throw StateError('BackupStallGuard is single-use');
    _used = true;
    _running = true;
    touch();
    try {
      return await Future.any<T>([operation, _stalled.future]);
    } finally {
      _running = false;
      _timer?.cancel();
    }
  }
}

/// Bounds a step without a progress signal, retaining a typed timeout outcome.
Future<T> boundedTransportStep<T>(
  Future<T> operation, {
  required Duration within,
  LogEvent onTimeout = LogEvents.backupProviderListOutcomeUnknownDegraded,
}) async {
  try {
    // bounded logs every error. Carry ordinary errors as values through it so
    // only a real timeout emits the unknown-outcome event.
    final result = await bounded(
      operation.then<({T? value, Object? error, StackTrace? stack})>(
        (value) => (value: value, error: null, stack: null),
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.backupAsyncOperationTimedOut
                : LogEvents.backupAsyncOperationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'transport_stall',
              operation: 'bounded_transport_step',
              category: 'backup',
            ),
          );

          if (error is TimeoutException) {
            Error.throwWithStackTrace(error, stack);
          }
          return (value: null, error: error, stack: stack);
        },
      ),
      within: within,
      onTimeout: onTimeout,
    );
    if (result.error != null) {
      Error.throwWithStackTrace(result.error!, result.stack!);
    }
    return result.value as T;
  } on TimeoutException {
    throw BackupTransportStall();
  }
}

/// Bounds a step and classifies only timeouts, preserving other error paths.
Future<T> classifiedTransportStep<T>(
  Future<T> operation, {
  required Duration within,
  required BackupErrorType outcome,
}) async {
  try {
    return await boundedTransportStep(
      operation,
      within: within,
      onTimeout: switch (outcome) {
        BackupErrorType.cloudAuthOutcomeUnknown =>
          LogEvents.backupProviderTokenRefreshDegraded,
        BackupErrorType.storageQuotaOutcomeUnknown =>
          LogEvents.backupProviderQuotaOutcomeUnknownDegraded,
        BackupErrorType.cloudUploadOutcomeUnknown =>
          LogEvents.backupProviderUploadOutcomeUnknownDegraded,
        BackupErrorType.cloudDownloadOutcomeUnknown =>
          LogEvents.backupProviderDownloadOutcomeUnknownDegraded,
        BackupErrorType.remoteDeleteOutcomeUnknown =>
          LogEvents.backupProviderDeleteOutcomeUnknownDegraded,
        _ => LogEvents.backupProviderListOutcomeUnknownDegraded,
      },
    );
  } on TimeoutException catch (error) {
    throw BackupException(
      'Backup transport outcome is unknown',
      outcome,
      error,
    );
  }
}

/// Reports a stall when no bytes arrive within the idle window.
Stream<List<int>> stallBoundedBytes(
  Stream<List<int>> source,
  Duration within,
) => source.timeout(
  within,
  onTimeout: (sink) {
    sink
      ..addError(BackupTransportStall())
      ..close();
  },
);

/// A request wrapper that reports chunks consumed by an HTTP transport.
///
/// This also lets the existing Drive replay capture be bounded without changing
/// its request replay or buffering semantics.
final class BackupProgressRequest extends http.BaseRequest {
  /// Preserves the original request and observes only its byte stream.
  BackupProgressRequest(this._source, this._touch)
    : super(_source.method, _source.url) {
    headers.addAll(_source.headers);
    contentLength = _source.contentLength;
    followRedirects = _source.followRedirects;
    maxRedirects = _source.maxRedirects;
    persistentConnection = _source.persistentConnection;
  }

  final http.BaseRequest _source;
  final void Function() _touch;

  /// Finalizes the original request and reports each nonempty chunk.
  @override
  http.ByteStream finalize() {
    super.finalize();
    final bytes = _source.finalize();
    // Multipart requests choose their boundary during finalization.
    headers
      ..clear()
      ..addAll(_source.headers);
    return http.ByteStream(
      bytes.map((chunk) {
        if (chunk.isNotEmpty) _touch();
        return chunk;
      }),
    );
  }
}

/// Bounds request progress and response bytes without a total-transfer deadline.
Future<http.StreamedResponse> sendBackupRequest(
  http.Client client,
  http.BaseRequest request,
  Duration within,
) async {
  final guard = BackupStallGuard(
    backupBlockStallTimeout(request.contentLength ?? 0, within),
  );
  final response = await guard.run(
    client.send(BackupProgressRequest(request, guard.touch)),
  );
  return http.StreamedResponse(
    stallBoundedBytes(response.stream, within),
    response.statusCode,
    contentLength: response.contentLength,
    request: response.request,
    headers: response.headers,
    isRedirect: response.isRedirect,
    persistentConnection: response.persistentConnection,
    reasonPhrase: response.reasonPhrase,
  );
}
