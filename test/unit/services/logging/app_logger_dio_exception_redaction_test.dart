// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

const _syntheticApiKey = 'sk-FAKE-HNLL-KEY-20260729-X';

enum _Provider { openRouter }

typedef _DioExceptionFactory =
    DioException Function({required bool embedKeyInReadableText});

final class _DioExceptionCase {
  const _DioExceptionCase({
    required this.name,
    required this.build,
    this.hasEchoedResponseBody = false,
  });

  final String name;
  final _DioExceptionFactory build;
  final bool hasEchoedResponseBody;
}

RequestOptions _requestOptions() {
  return RequestOptions(
    path: 'https://openrouter.ai/api/v1/models',
    headers: {'Authorization': 'Bearer $_syntheticApiKey'},
  );
}

DioException _badResponse({required bool embedKeyInReadableText}) {
  final requestOptions = _requestOptions();
  final response = Response<Map<String, Object?>>(
    requestOptions: requestOptions,
    statusCode: 401,
    data: {
      'error': 'The synthetic test credential was rejected',
      'echoedKey': _syntheticApiKey,
    },
  );
  if (!embedKeyInReadableText) {
    return DioException.badResponse(
      statusCode: response.statusCode!,
      requestOptions: requestOptions,
      response: response,
    );
  }
  return DioException(
    requestOptions: requestOptions,
    response: response,
    type: DioExceptionType.badResponse,
    message: 'The provider echoed $_syntheticApiKey',
  );
}

DioException _connectionError({required bool embedKeyInReadableText}) {
  return DioException.connectionError(
    requestOptions: _requestOptions(),
    reason: embedKeyInReadableText
        ? 'The provider rejected $_syntheticApiKey'
        : 'Connection reset by peer',
  );
}

DioException _unknownError({required bool embedKeyInReadableText}) {
  return DioException(
    requestOptions: _requestOptions(),
    type: DioExceptionType.unknown,
    error: StateError(
      embedKeyInReadableText
          ? 'The provider rejected $_syntheticApiKey'
          : 'Response decoding failed',
    ),
  );
}

void main() {
  const cases = <_DioExceptionCase>[
    _DioExceptionCase(
      name: 'badResponse',
      build: _badResponse,
      hasEchoedResponseBody: true,
    ),
    _DioExceptionCase(name: 'connectionError', build: _connectionError),
    _DioExceptionCase(
      name: 'unknown with an inner error',
      build: _unknownError,
    ),
  ];

  for (final dioCase in cases) {
    test(
      '${dioCase.name} cannot put its authorization key in the durable log',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'unboundchat-dio-key-redaction-',
        );
        addTearDown(() async {
          if (await directory.exists()) {
            await directory.delete(recursive: true);
          }
        });
        final logFile = File('${directory.path}/app_logs.txt');
        await logFile.create();
        final logger = AppLogger.forTesting(logFile: logFile);
        final omissionLogFile = File(
          '${directory.path}/app_logs_default_omission.txt',
        );
        await omissionLogFile.create();
        final omissionLogger = AppLogger.forTesting(logFile: omissionLogFile);

        final headerOnly = dioCase.build(embedKeyInReadableText: false);
        final readableText = dioCase.build(embedKeyInReadableText: true);

        for (final exception in [headerOnly, readableText]) {
          expect(
            exception.requestOptions.headers['Authorization'],
            'Bearer $_syntheticApiKey',
            reason: 'the fixture must retain the credential-bearing header',
          );
          logger.event(
            LogEvents.settingsApiKeyValidationDegraded,
            fields: {'provider': LogValue.name(_Provider.openRouter)},
            error: exception,
            localErrorDetail: true,
          );
          omissionLogger.event(
            LogEvents.settingsApiKeyValidationDegraded,
            fields: {'provider': LogValue.name(_Provider.openRouter)},
            error: exception,
          );
          logger.error(
            'API key validation failed',
            exception,
            null,
            LogCategory.api,
          );
        }

        if (dioCase.hasEchoedResponseBody) {
          expect(
            (headerOnly.response!.data! as Map<String, Object?>)['echoedKey'],
            _syntheticApiKey,
            reason: 'the fixture must retain the echoed response credential',
          );
        }

        await logger.waitForPendingWrites();
        await omissionLogger.waitForPendingWrites();
        final durableOutput = await logFile.readAsString();
        final omissionOutput = await omissionLogFile.readAsString();

        expect(
          durableOutput,
          isNot(contains(_syntheticApiKey)),
          reason:
              '${dioCase.name} leaked synthetic API-key material into the '
              'final on-disk log output',
        );
        expect(
          RegExp(
            'event=${RegExp.escape(LogEvents.settingsApiKeyValidationDegraded.id)} '
            r'provider=open_router errorType=DioException',
          ).allMatches(durableOutput),
          hasLength(2),
          reason: 'the real API-key validation event path must be exercised',
        );
        expect(
          RegExp(r'Error type: DioException').allMatches(durableOutput),
          hasLength(4),
          reason:
              'both the structured and legacy AppLogger formatters must be '
              'exercised',
        );
        final statusCode = readableText.response?.statusCode;
        final detail =
            '  Error: type=${readableText.type.name}'
            '${statusCode == null ? '' : ' statusCode=$statusCode'}';
        expect(
          (await logFile.readAsLines()).where(
            (line) => line.startsWith('  Error: '),
          ),
          List.filled(4, detail),
        );
        expect(
          RegExp(
            'event=${RegExp.escape(LogEvents.settingsApiKeyValidationDegraded.id)} '
            r'provider=open_router errorType=DioException$',
            multiLine: true,
          ).allMatches(omissionOutput),
          hasLength(2),
          reason:
              'default event output must retain bounded error type metadata',
        );
        expect(omissionOutput, isNot(contains('Error type:')));
        expect(omissionOutput, isNot(contains('Error:')));
        expect(omissionOutput, isNot(contains(_syntheticApiKey)));
      },
    );
  }
}
