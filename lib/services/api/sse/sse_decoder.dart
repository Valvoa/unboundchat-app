// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import '../../../core/errors/exceptions.dart';

/// Thrown when an HTTP response cannot be safely treated as an SSE stream.
class SseProtocolException with LoggableError implements Exception {
  SseProtocolException({required this.maxLineLength});

  final int maxLineLength;

  @override
  String get errorCode => AppErrorCode.apiSseProtocolViolation;

  @override
  String toString() =>
      'SseProtocolException: line or event exceeded $maxLineLength characters';
}

/// Decodes SSE events, joining their data fields with newlines.
///
/// Malformed UTF-8 is replaced with U+FFFD, while incomplete multibyte
/// sequences are retained by the streaming decoder until the next byte chunk.
/// [maxLineLength] bounds both individual lines and assembled event payloads,
/// so provider-specific image limits apply to both buffers. A final event is
/// flushed at EOF for compatibility with endpoints omitting the last blank line.
Stream<String> decodeSseDataPayloads(
  Stream<List<int>> byteStream, {
  int maxLineLength = 1 << 20,
}) => Stream<String>.multi((output) {
  // Dio response bodies are single-subscription streams. Bind only after the
  // decoded output has its listener so one-shot stream implementations are not
  // consumed while the caller is still constructing its subscription chain.
  final decodedStream = const Utf8Decoder(
    allowMalformed: true,
  ).bind(byteStream);
  final payloadStream = Stream<String>.eventTransformed(
    decodedStream,
    (sink) => _SseDataPayloadSink(sink, maxLineLength),
  );
  final subscription = payloadStream.listen(
    output.addSync,
    // log-hygiene: ignore propagated to the stream consumer, which logs api.provider.failed once
    onError: (Object error, StackTrace stack) =>
        output.addErrorSync(error, stack),
    onDone: output.closeSync,
  );
  output
    ..onPause = subscription.pause
    ..onResume = subscription.resume
    ..onCancel = subscription.cancel;
});

/// Keeps SSE framing synchronous so cancelling a consumer cancels the byte
/// stream directly instead of waiting for a nested async generator to resume.
final class _SseDataPayloadSink implements EventSink<String> {
  _SseDataPayloadSink(this._output, this._maxLineLength);

  final EventSink<String> _output;
  final int _maxLineLength;
  final StringBuffer _pendingLine = StringBuffer();
  final StringBuffer _pendingEvent = StringBuffer();
  bool _hasData = false;
  bool _skipLf = false;

  @override
  void add(String chunk) {
    var lineStart = 0;
    for (var index = 0; index < chunk.length; index++) {
      final character = chunk.codeUnitAt(index);
      if (_skipLf) {
        _skipLf = false;
        if (character == 0x0A) {
          lineStart = index + 1;
          continue;
        }
      }
      if (character != 0x0A && character != 0x0D) {
        continue;
      }

      _pendingLine.write(chunk.substring(lineStart, index));
      _ensureAllowedLength(_pendingLine.length, _maxLineLength);
      _finishLine();
      _skipLf = character == 0x0D;
      lineStart = index + 1;
    }

    if (lineStart < chunk.length) {
      _pendingLine.write(chunk.substring(lineStart));
      _ensureAllowedLength(_pendingLine.length, _maxLineLength);
    }
  }

  void _finishLine() {
    final line = _pendingLine.toString();
    _pendingLine.clear();
    if (line.isEmpty) {
      _dispatchEvent();
      return;
    }
    final payload = _dataPayload(line);
    if (payload == null) return;
    _ensureAllowedLength(
      _pendingEvent.length + (_hasData ? 1 : 0) + payload.length,
      _maxLineLength,
    );
    if (_hasData) _pendingEvent.write('\n');
    _pendingEvent.write(payload);
    _hasData = true;
  }

  void _dispatchEvent() {
    if (!_hasData) return;
    final payload = _pendingEvent.toString();
    _pendingEvent.clear();
    _hasData = false;
    _output.add(payload);
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    _output.addError(error, stackTrace);
  }

  @override
  void close() {
    if (_pendingLine.isNotEmpty) {
      _finishLine();
    }
    _dispatchEvent();
    _output.close();
  }
}

void _ensureAllowedLength(int length, int maxLineLength) {
  if (length > maxLineLength) {
    throw SseProtocolException(maxLineLength: maxLineLength);
  }
}

String? _dataPayload(String line) {
  if (line == 'data') return '';
  if (!line.startsWith('data:')) {
    return null;
  }

  var payload = line.substring(5);
  if (payload.startsWith(' ')) {
    payload = payload.substring(1);
  }
  return payload;
}
