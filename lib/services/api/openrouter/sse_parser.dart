// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../sse/sse_decoder.dart';
import 'openrouter_errors.dart';

/// The longest SSE line a text or tool stream may send (1 MiB).
const openRouterSseMaxLineLength = 1 << 20;

/// The longest SSE line an image-output stream may send (24 MiB).
///
/// OpenRouter delivers each generated image whole, as a base64 data URL inside
/// one `delta.images` event, so a single 1024 px PNG already needs about
/// 2.7 million characters on one line. The bound stays finite so a broken
/// stream cannot grow the buffer without limit; it covers the 16 million
/// character image the agent image tool accepts plus the JSON around it.
const openRouterImageSseMaxLineLength = 24 << 20;

/// Parses a Server-Sent Events (SSE) byte stream into JSON event maps.
///
/// Reads from a `Stream<List<int>>` (Dio response body) and yields decoded
/// JSON maps from each well-formed `data: {...}\n` SSE event.
///
/// Delegates SSE framing and UTF-8 decoding to [decodeSseDataPayloads], then
/// handles:
///
/// - **`[DONE]` termination**: when `data: [DONE]` is seen, the stream
///   completes — any subsequent bytes are ignored.
/// - **Malformed JSON**: aborts with a sanitized provider error because the
///   lost event may contain answer text or tool arguments.
///
/// This parser is intentionally a pure transducer. It does not interpret
/// the JSON contents — that is [OpenRouterResponseDecoder]'s job. Errors
/// embedded in well-formed JSON (e.g. `data: {"error": {...}}`) flow
/// through here unchanged and are surfaced by the decoder.
///
/// See `docs/tool_execution.md` for the streaming flow this feeds into.
Stream<Map<String, dynamic>> parseSseEvents(
  Stream<List<int>> byteStream, {
  void Function()? onDone,
  int maxLineLength = openRouterSseMaxLineLength,
}) async* {
  await for (final payload in decodeSseDataPayloads(
    byteStream,
    maxLineLength: maxLineLength,
  )) {
    final data = payload;
    if (data == '[DONE]') {
      onDone?.call();
      return;
    }
    if (data.isEmpty || data == 'ping') continue;

    try {
      yield jsonDecode(data) as Map<String, dynamic>;
    } catch (error) {
      // Neither the undecodable payload nor its FormatException is safe to
      // expose: both can contain the user's answer or tool arguments.
      AppLogger.instance.event(
        LogEvents.apiSseParseTrace,
        fields: {
          'provider': LogValue.token('openrouter'),
          'phase': LogValue.token('malformed_event_refused'),
          'failureType': LogValue.errorType(error),
        },
      );
      throw OpenRouterException(
        'Malformed response event.',
        code: ApiErrorCode.apiError,
      );
    }
  }
}
