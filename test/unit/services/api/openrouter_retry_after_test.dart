// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_errors.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

DioException _rateLimited(List<String>? retryAfter) {
  final request = RequestOptions(path: '/chat/completions');
  return DioException(
    requestOptions: request,
    response: Response<dynamic>(
      requestOptions: request,
      statusCode: 429,
      data: {
        'error': {'message': 'Rate limit exceeded'},
      },
      headers: Headers.fromMap({'retry-after': ?retryAfter}),
    ),
    type: DioExceptionType.badResponse,
  );
}

void main() {
  test('a 429 with delay-seconds carries that wait', () {
    final error = handleOpenRouterDioError(_rateLimited(['7']));
    expect(error.code, ApiErrorCode.rateLimit);
    expect(error.statusCode, 429);
    expect(error.retryAfter, const Duration(seconds: 7));
  });

  test('a 429 with an HTTP-date carries the time left until then', () {
    final target = DateTime.now().toUtc().add(const Duration(seconds: 30));
    final error = handleOpenRouterDioError(
      _rateLimited([HttpDate.format(target)]),
    );
    // HTTP-dates have whole-second resolution.
    expect(error.retryAfter!.inMilliseconds, inInclusiveRange(28000, 30000));
  });

  test('an HTTP-date reads against the given clock', () {
    final headers = Headers.fromMap({
      'retry-after': ['Sun, 06 Nov 1994 08:49:37 GMT'],
    });
    expect(
      parseRetryAfter(headers, now: DateTime.utc(1994, 11, 6, 8, 49, 30)),
      const Duration(seconds: 7),
    );
    expect(
      parseRetryAfter(headers, now: DateTime.utc(1994, 11, 6, 9)),
      Duration.zero,
    );
  });

  test('a garbage Retry-After gives no wait and is logged', () {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final error = handleOpenRouterDioError(_rateLimited(['soon-ish']));
    expect(error.code, ApiErrorCode.rateLimit);
    expect(error.retryAfter, isNull);
    expect(logs.join('\n'), contains('reason=retry_after_unreadable'));
    expect(logs.join('\n'), isNot(contains('soon-ish')));
  });

  test('a huge Retry-After is clamped to the 60 s bound', () {
    expect(
      handleOpenRouterDioError(_rateLimited(['86400'])).retryAfter,
      maxRetryAfter,
    );
    expect(
      handleOpenRouterDioError(
        _rateLimited(['99999999999999999999999999']),
      ).retryAfter,
      maxRetryAfter,
    );
    // One second more than a Duration holds.
    expect(
      handleOpenRouterDioError(_rateLimited(['9223372036855'])).retryAfter,
      maxRetryAfter,
    );
    final farFuture = DateTime.now().toUtc().add(const Duration(days: 2));
    expect(
      handleOpenRouterDioError(
        _rateLimited([HttpDate.format(farFuture)]),
      ).retryAfter,
      maxRetryAfter,
    );
  });

  test('no header, or an ambiguous repeated one, gives no wait', () {
    expect(handleOpenRouterDioError(_rateLimited(null)).retryAfter, isNull);
    expect(
      handleOpenRouterDioError(_rateLimited(['5', '9'])).retryAfter,
      isNull,
    );
  });

  test('the exported error fields carry the wait', () {
    final error = handleOpenRouterDioError(_rateLimited(['7']));
    expect(error.fields['retryAfterMs']?.encoded, '7000');
  });
}
