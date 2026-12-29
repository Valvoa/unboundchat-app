// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

class TransportReply {
  const TransportReply(this.status, this.body, {this.retryAfter});
  final int status;
  final String body;
  final String? retryAfter;
}

typedef SendRequest =
    Future<TransportReply> Function(Map<String, dynamic> body);
typedef Pause = Future<void> Function(Duration duration);

/// Injectable transport and clock-free backoff keep tests entirely offline.
class EvalClient {
  EvalClient({
    required String apiKey,
    SendRequest? send,
    Pause? pause,
    this.timeout = const Duration(seconds: 120),
  }) : _apiKey = apiKey,
       _send = send,
       _pause = pause ?? Future<void>.delayed;

  final String _apiKey;
  final SendRequest? _send;
  final Pause _pause;
  final Duration timeout;

  String redact(String value) =>
      _apiKey.isEmpty ? value : value.replaceAll(_apiKey, '[REDACTED]');

  Future<Map<String, dynamic>> complete(Map<String, dynamic> body) async {
    final elapsed = Stopwatch()..start();
    final attempts = <Map<String, dynamic>>[];
    Map<String, dynamic> result(
      String outcome, {
      Object? response,
      int? status,
      String? error,
    }) => {
      'outcome': outcome,
      'latencyMs': elapsed.elapsedMilliseconds,
      'attempts': attempts,
      'response': ?response,
      if (response is Map<String, dynamic>) ...finishReasons(response),
      'httpStatus': ?status,
      'error': ?error,
    };
    for (var attempt = 1; attempt <= 4; attempt++) {
      final watch = Stopwatch()..start();
      try {
        final reply = await (_send == null ? _post(body) : _send(body)).timeout(
          timeout,
        );
        attempts.add({
          'attempt': attempt,
          'status': reply.status,
          'latencyMs': watch.elapsedMilliseconds,
        });
        Object? decoded;
        try {
          decoded = jsonDecode(redact(reply.body));
        } on FormatException {
          decoded = {'rawBody': redact(reply.body)};
        }
        attempts.last['response'] = decoded;
        final retryable =
            reply.status == 429 || (reply.status >= 500 && reply.status <= 599);
        if (retryable && attempt < 4) {
          final seconds = retrySeconds(reply.retryAfter, attempt);
          attempts.last['backoffMs'] = seconds * 1000;
          await _pause(Duration(seconds: seconds));
          continue;
        }
        if (decoded is Map && decoded.containsKey('rawBody')) {
          return result(
            'failed',
            status: reply.status,
            response: decoded,
            error: 'non_json_response',
          );
        }
        if (reply.status < 200 || reply.status >= 300) {
          return result(
            'failed',
            status: reply.status,
            response: decoded,
            error: 'http_error',
          );
        }
        if (decoded is! Map<String, dynamic> ||
            decoded['error'] != null ||
            responseText(decoded) == null) {
          return result(
            'failed',
            status: reply.status,
            response: decoded,
            error: 'missing_assistant_content',
          );
        }
        return result('ok', status: reply.status, response: decoded);
      } on TimeoutException {
        attempts.add({
          'attempt': attempt,
          'outcome': 'timedOut',
          'latencyMs': watch.elapsedMilliseconds,
        });
        // A timed-out POST may have incurred cost. Do not submit it again.
        return result('timedOut', error: 'call_deadline_exceeded');
      } on IOException {
        attempts.add({
          'attempt': attempt,
          'outcome': 'failed',
          'latencyMs': watch.elapsedMilliseconds,
        });
        return result('failed', error: 'transport_error');
      }
    }
    throw StateError('Unreachable retry state');
  }

  Future<TransportReply> _post(Map<String, dynamic> body) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      // The whole exchange, including reading the body, has one deadline.
      return await (() async {
        final request = await client.postUrl(
          Uri.parse('https://openrouter.ai/api/v1/chat/completions'),
        );
        request.followRedirects = false;
        request.headers
          ..set(HttpHeaders.authorizationHeader, 'Bearer $_apiKey')
          ..set(
            HttpHeaders.contentTypeHeader,
            'application/json; charset=utf-8',
          )
          ..set('HTTP-Referer', 'https://github.com/user/chatapp')
          ..set('X-Title', 'ChatApp');
        // UTF-8 bytes: the default request encoding is Latin-1, which rejects
        // the Cyrillic prompts and the guidance's typographic characters.
        request.add(utf8.encode(jsonEncode(body)));
        final response = await request.close();
        return TransportReply(
          response.statusCode,
          await utf8.decoder.bind(response).join(),
          retryAfter: response.headers.value('retry-after'),
        );
      })().timeout(timeout);
    } finally {
      // Also abort any socket still alive when the deadline expires.
      client.close(force: true);
    }
  }
}

int retrySeconds(String? retryAfter, int attempt, {DateTime? now}) {
  var seconds = int.tryParse(retryAfter ?? '');
  if (seconds == null && retryAfter != null) {
    try {
      seconds = HttpDate.parse(
        retryAfter,
      ).difference(now ?? DateTime.now().toUtc()).inSeconds;
    } on HttpException {
      return 1 << (attempt - 1);
    }
  }
  return (seconds ?? (1 << (attempt - 1))).clamp(1, 30);
}

String? responseText(Map<String, dynamic> response) {
  final choices = response['choices'];
  if (choices is! List || choices.isEmpty || choices.first is! Map) return null;
  final message = (choices.first as Map)['message'];
  if (message is! Map) return null;
  final content = message['content'];
  if (content is String) return content;
  if (content is List) {
    final parts = content
        .whereType<Map>()
        .where((part) => part['type'] == 'text' && part['text'] is String)
        .toList();
    if (parts.isNotEmpty) return parts.map((part) => part['text']).join('\n');
  }
  return null;
}

/// The first choice is the reply scored by [responseText]. Raw keeps all choices.
Map<String, dynamic> finishReasons(Map<String, dynamic> response) {
  final choices = response['choices'];
  final choice = choices is List && choices.isNotEmpty && choices.first is Map
      ? choices.first as Map
      : null;
  return {
    'finishReason': choice?['finish_reason'],
    'nativeFinishReason': choice?['native_finish_reason'],
  };
}

bool isTruncated(Map<String, dynamic> reasons) =>
    [reasons['finishReason'], reasons['nativeFinishReason']].any(
      (reason) =>
          reason is String &&
          {
            'length',
            'max_tokens',
            'max_output_tokens',
          }.contains(reason.toLowerCase()),
    );
