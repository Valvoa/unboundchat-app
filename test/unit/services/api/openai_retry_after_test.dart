// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _RateLimited implements HttpClientAdapter {
  _RateLimited({this.retryAfter, this.code});
  final String? retryAfter;
  final String? code;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode({
      'error': {'message': 'synthetic', 'code': ?code},
    }),
    429,
    headers: {
      Headers.contentTypeHeader: ['application/json'],
      'retry-after': ?(retryAfter == null ? null : [retryAfter!]),
    },
  );

  @override
  void close({bool force = false}) {}
}

Future<OpenAIException> _refusal({String? retryAfter, String? code}) async {
  final dio = Dio()
    ..httpClientAdapter = _RateLimited(retryAfter: retryAfter, code: code);
  addTearDown(() => dio.close(force: true));
  try {
    await OpenAIService(
      apiKey: 'synthetic',
      dio: dio,
    ).streamMessage(modelId: 'gpt-4o', messages: const []).drain<void>();
  } on OpenAIException catch (error) {
    return error;
  }
  fail('the 429 did not surface as an OpenAIException');
}

void main() {
  test('a 429 with Retry-After: 30 carries a 30 s wait', () async {
    final error = await _refusal(retryAfter: '30');
    expect(error.code, 'rate_limit');
    expect(error.statusCode, 429);
    expect(error.retryAfter, const Duration(seconds: 30));
    expect(error.quotaExhausted, isFalse);
  });

  for (final (header, whole) in [
    ('600', const Duration(minutes: 10)),
    ('9223372036854', const Duration(seconds: 9223372036854)),
    ('9223372036855', null),
    ('99999999999999999999', null),
  ]) {
    test('a Retry-After of $header s bounds only the retry', () async {
      final error = await _refusal(retryAfter: header);
      expect(error.retryAfter, const Duration(seconds: 60));
      expect(error.requestedWait, whole);
    });
  }

  test('a 429 without Retry-After carries no wait', () async {
    final error = await _refusal();
    expect(error.code, 'rate_limit');
    expect(error.retryAfter, isNull);
    expect(error.requestedWait, isNull);
  });

  test('a malformed Retry-After is ignored and logged as degraded', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final error = await _refusal(retryAfter: 'soon-ish');
    expect(error.code, 'rate_limit');
    expect(error.retryAfter, isNull);
    expect(
      logs,
      contains(
        allOf(
          contains('event=api.provider.degraded'),
          contains('reason=retry_after_unreadable'),
        ),
      ),
    );
    expect(logs.join('\n'), isNot(contains('soon-ish')));
    expect(
      logs.where((line) => line.contains('retry_after_unreadable')),
      hasLength(1),
    );
  });

  test('a 429 for a used-up plan reads as quota exhausted', () async {
    final error = await _refusal(code: 'insufficient_quota');
    expect(error.code, 'rate_limit');
    expect(error.providerCode, 'insufficient_quota');
    expect(error.quotaExhausted, isTrue);
  });
}
