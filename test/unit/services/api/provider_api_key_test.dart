// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

class _RealHttp extends HttpOverrides {}

const _key = 'synthetic-key-material-never-log';

void main() {
  late HttpServer server;
  late List<String?> headers;
  late List<String?> queryKeys;
  late List<String> logs;

  setUp(() async {
    headers = [];
    queryKeys = [];
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      headers.add(request.headers.value('authorization'));
      queryKeys.add(request.uri.queryParameters['key']);
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"data":[],"models":[]}');
      await request.response.close();
    });
  });

  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    await server.close(force: true);
  });

  Dio transport() => Dio()
    ..interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          options.baseUrl = 'http://127.0.0.1:${server.port}';
          handler.next(options);
        },
      ),
    );

  Future<void> request(String provider, String key, Dio dio) async {
    switch (provider) {
      case 'openrouter':
        await OpenRouterService(apiKey: key, dio: dio).getModels();
      case 'openai':
        await OpenAIService(apiKey: key, dio: dio).getModels();
      case 'google':
        await GeminiService(apiKey: key, dio: dio).getModels();
      case 'self_hosted':
        await SelfHostedService(
          apiKey: key,
          baseUrl: 'https://configured.invalid/v1',
          dio: dio,
        ).getModels(endpointId: 'fixture-endpoint', endpointName: 'Fixture');
    }
  }

  void expectPrivateLogs() {
    for (final line in logs) {
      expect(line.contains(_key), isFalse);
      expect(line.contains('synthetic-key'), isFalse);
      expect(line.contains('\u200B'), isFalse);
      expect(line.toLowerCase().contains('u200b'), isFalse);
    }
  }

  for (final provider in ['openrouter', 'openai', 'google', 'self_hosted']) {
    for (final suffix in ['\n', '\u200B', '\r\n\u200B']) {
      test('$provider loaded key produces a clean credential on the wire '
          '(suffix ${suffix.codeUnits.join(',')})', () async {
        await HttpOverrides.runWithHttpOverrides(
          () => request(provider, '\uFEFF$_key$suffix', transport()),
          _RealHttp(),
        );
        expect(headers, hasLength(1));
        expect(
          provider == 'google'
              ? queryKeys.single == _key
              : headers.single == 'Bearer $_key',
          isTrue,
        );
        expectPrivateLogs();
      });
    }

    test(
      '$provider refuses a loaded inner illegal character before HTTP',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          await expectLater(
            request(
              provider,
              'synthetic-key\u200B-material-never-log',
              transport(),
            ),
            throwsA(
              isA<LoggableError>().having(
                (error) => error.errorCode,
                'invalid-key code',
                AppErrorCode.providerAuthenticationFailed,
              ),
            ),
          );
        }, _RealHttp());
        expect(headers, isEmpty);
        final rows = logs.where(
          (line) => line.contains('event=${LogEvents.apiProviderFailed.id} '),
        );
        expect(rows, hasLength(1));
        expect(rows.single, contains('reason=key_invalid_characters'));
        expectPrivateLogs();
      },
    );
  }
}
