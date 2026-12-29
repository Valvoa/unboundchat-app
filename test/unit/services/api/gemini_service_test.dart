// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ai_safety_policy.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/api/api_logging_interceptor.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/debug_control/log_ring_buffer.dart';
import 'package:unboundchat/services/debug_control/session_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

class MockDio extends Mock implements Dio {
  @override
  HttpClientAdapter httpClientAdapter = Dio().httpClientAdapter;

  @override
  BaseOptions options = BaseOptions();

  @override
  Interceptors get interceptors => Interceptors();
}

void main() {
  late GeminiService service;
  late MockDio mockDio;

  setUpAll(() {
    registerFallbackValue(Options());
  });

  setUp(() {
    mockDio = MockDio();
    service = GeminiService(apiKey: 'test-key', dio: mockDio);
  });

  for (final (status, contentType, body, keyRejected, label) in [
    (403, 'text/html', '<html>PRIVATE_BODY</html>', false, 'HTML'),
    (
      403,
      Headers.jsonContentType,
      '{"error":{"status":"PERMISSION_DENIED","message":"PRIVATE_BODY"}}',
      false,
      'permission JSON',
    ),
    (
      403,
      Headers.jsonContentType,
      '{"error":{"status":"PERMISSION_DENIED",'
          '"message":{"reason":"API_KEY_INVALID","value":"PRIVATE_BODY"}}}',
      false,
      'object message',
    ),
    (
      403,
      Headers.jsonContentType,
      '{"error":{"status":"PERMISSION_DENIED","details":['
          '{"@type":"type.googleapis.com/google.rpc.ErrorInfo",'
          '"domain":"googleapis.com","reason":"API_KEY_INVALID"}],'
          '"message":["PRIVATE_BODY"]}}',
      true,
      'key discriminator with list message',
    ),
    (401, 'text/html', '<html>PRIVATE_BODY</html>', true, 'HTML'),
  ]) {
    test(
      'Gemini stream $status with key refused: $keyRejected ($label)',
      () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final adapter = _RejectionAdapter(status, body, contentType);
        final dio = Dio()..httpClientAdapter = adapter;
        addTearDown(() => dio.close(force: true));
        final gemini = GeminiService(apiKey: 'synthetic-key', dio: dio);
        dio.interceptors.add(ApiLoggingInterceptor());

        await expectLater(
          gemini
              .streamMessage(modelId: 'gemini-test', messages: const [])
              .drain<void>(),
          throwsA(
            (keyRejected
                    ? isA<GeminiException>()
                    : isA<GeminiHttpAccessDenied>())
                .having((error) => error.statusCode, 'status', status)
                .having(
                  (error) => error.credentialRejected,
                  'key refused',
                  keyRejected,
                ),
          ),
        );
        final reason = !keyRejected
            ? 'http_access_denied'
            : status == 403
            ? 'provider_key_rejected'
            : 'http_auth_rejected';
        final code = keyRejected
            ? 'provider_authentication_failed'
            : 'provider_api_error';
        final http = lines.singleWhere(
          (line) => line.contains('operation=http_request'),
        );
        final terminal = lines.singleWhere(
          (line) => line.contains('event=api.provider.failed'),
        );
        expect(http, contains('reason=$reason'));
        expect(http, contains('errorCode=$code'));
        expect(terminal, contains('errorCode=$code'));
        if (!keyRejected) {
          expect(terminal, contains('reason=$reason'));
        } else {
          expect(terminal, isNot(contains('reason=http_access_denied')));
        }
        expect(adapter.requests, 1);
        expect(lines.join('\n'), isNot(contains('PRIVATE_BODY')));
        expect(lines.join('\n'), isNot(contains('synthetic-key')));
      },
    );
  }

  test('catalogue 403 retains the Gemini credential copy and flag', () async {
    final dio = Dio()
      ..httpClientAdapter = _RejectionAdapter(
        403,
        '<html>Access denied</html>',
        'text/html',
      );
    addTearDown(() => dio.close(force: true));
    final gemini = GeminiService(apiKey: 'synthetic-key', dio: dio);
    await expectLater(
      gemini.getModels(),
      throwsA(
        isA<GeminiException>()
            .having((error) => error.credentialRejected, 'key refused', false)
            .having(
              (error) => error.userMessage,
              'catalogue copy',
              'Invalid Google API key. Please check your settings.',
            ),
      ),
    );
  });

  test('non-streaming usage counts toward the harness token cap', () async {
    final logger = SessionLogger(ringBuffer: LogRingBuffer());
    await logger.start(tokenCap: 12);
    final dir = logger.sessionDir!;
    SessionLogger.registerForStaticHelpers(logger);
    addTearDown(() async {
      SessionLogger.registerForStaticHelpers(null);
      await logger.stop();
      await dir.delete(recursive: true);
    });
    when(
      () => mockDio.post<dynamic>(
        any(),
        queryParameters: any(named: 'queryParameters'),
        data: any(named: 'data'),
        options: any(named: 'options'),
      ),
    ).thenAnswer(
      (_) async => Response<dynamic>(
        requestOptions: RequestOptions(path: '/generateContent'),
        data: {
          'usageMetadata': {
            'promptTokenCount': 5,
            'candidatesTokenCount': 4,
            'thoughtsTokenCount': 3,
          },
          'candidates': [
            {
              'content': {
                'parts': [
                  {'text': 'answer'},
                ],
              },
            },
          ],
        },
      ),
    );
    await service.sendMessage(
      modelId: 'gemini-test',
      messages: const [GeminiChatMessage(role: 'user', content: 'hello')],
    );
    expect(logger.tokensUsed, 12);
    expect(logger.tokenCapExceeded, isTrue);
  });

  test(
    'invalid non-streaming usage reports a structured provider failure',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      when(
        () => mockDio.post<dynamic>(
          any(),
          queryParameters: any(named: 'queryParameters'),
          data: any(named: 'data'),
          options: any(named: 'options'),
        ),
      ).thenAnswer(
        (_) async => Response<dynamic>(
          requestOptions: RequestOptions(path: '/generateContent'),
          data: {
            'usageMetadata': {'promptTokenCount': -1},
          },
        ),
      );
      await expectLater(
        service.sendMessage(
          modelId: 'gemini-test',
          messages: const [GeminiChatMessage(role: 'user', content: 'hello')],
        ),
        throwsA(isA<GeminiException>()),
      );
      expect(
        logs.any(
          (line) =>
              line.contains('event=api.provider.failed') &&
              line.contains('errorCode='),
        ),
        isTrue,
      );
    },
  );

  void stubSseResponse(List<List<int>> chunks) {
    final body = ResponseBody(
      Stream<Uint8List>.fromIterable(chunks.map(Uint8List.fromList)),
      200,
      headers: {
        'content-type': ['text/event-stream'],
      },
    );
    when(
      () => mockDio.post<ResponseBody>(
        any(),
        queryParameters: any(named: 'queryParameters'),
        data: any(named: 'data'),
        options: any(named: 'options'),
      ),
    ).thenAnswer(
      (_) async => Response<ResponseBody>(
        requestOptions: RequestOptions(path: '/streamGenerateContent'),
        data: body,
        statusCode: 200,
      ),
    );
  }

  Future<List<StreamingChunk>> collectStream() => service
      .streamMessage(
        modelId: 'gemini-test',
        messages: const [GeminiChatMessage(role: 'user', content: 'hello')],
      )
      .toList();

  List<int> eventBytes(
    Map<String, dynamic> event, {
    bool spaceAfterColon = true,
    bool trailingNewline = true,
  }) => utf8.encode(
    'data:${spaceAfterColon ? ' ' : ''}${jsonEncode(event)}'
    '${trailingNewline ? '\n\n' : ''}',
  );

  Map<String, dynamic> contentEvent(String text, {bool terminal = true}) => {
    'candidates': [
      {
        if (terminal) 'finishReason': 'STOP',
        'content': {
          'parts': [
            {'text': text},
          ],
        },
      },
    ],
  };

  for (final mode in ['success', 'repeat', 'failure', 'bound']) {
    test('catalog pagination $mode', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final tokens = <Object?>[];
      when(
        () =>
            mockDio.get(any(), queryParameters: any(named: 'queryParameters')),
      ).thenAnswer((invocation) async {
        final query = invocation.namedArguments[#queryParameters] as Map;
        tokens.add(query['pageToken']);
        if (mode == 'failure' && tokens.length == 2) {
          throw DioException(
            requestOptions: RequestOptions(path: '/models'),
            type: DioExceptionType.connectionError,
          );
        }
        return Response(
          requestOptions: RequestOptions(path: '/models'),
          data: {
            'models': [
              {
                'name': 'models/gemini-${tokens.length}',
                'supportedGenerationMethods': ['generateContent'],
              },
              {
                'name': 'models/embedding',
                'supportedGenerationMethods': ['embedContent'],
              },
            ],
            if (tokens.length == 1 || mode == 'repeat' || mode == 'bound')
              'nextPageToken': mode == 'bound'
                  ? 'page-${tokens.length}'
                  : 'page-2',
          },
        );
      });
      if (mode == 'success') {
        final models = await service.getModels();
        expect(models.map((model) => model.id), ['gemini-1', 'gemini-2']);
        expect(tokens, [null, 'page-2']);
      } else {
        await expectLater(service.getModels(), throwsA(isA<GeminiException>()));
        expect(
          lines.any((line) => line.contains(LogEvents.apiProviderFailed.id)),
          true,
        );
        expect(
          lines.any((line) => line.contains(LogEvents.apiModelCatalogOk.id)),
          false,
        );
        expect(tokens.length, lessThanOrEqualTo(100));
      }
    });
  }

  test('Gemini includes a system instruction only when needed', () async {
    stubSseResponse([eventBytes(contentEvent('Hi')), utf8.encode('\n')]);
    await collectStream();
    final request =
        verify(
              () => mockDio.post<ResponseBody>(
                any(),
                queryParameters: any(named: 'queryParameters'),
                data: captureAny(named: 'data'),
                options: any(named: 'options'),
              ),
            ).captured.single
            as Map<String, dynamic>;
    if (includeAiSafetyPolicy) {
      expect(
        request['systemInstruction']['parts'].first['text'],
        aiSafetySystemPrompt,
      );
    } else {
      expect(request.containsKey('systemInstruction'), isFalse);
    }
  });

  test('connection error without a Dio message has meaningful text', () async {
    when(
      () => mockDio.get(any(), queryParameters: any(named: 'queryParameters')),
    ).thenThrow(
      DioException(
        requestOptions: RequestOptions(path: '/models'),
        type: DioExceptionType.connectionError,
      ),
    );

    await expectLater(
      service.getModels(),
      throwsA(
        isA<GeminiException>()
            .having((error) => error.code, 'code', 'network_error')
            .having(
              (error) => error.message,
              'message',
              contains('connection failed'),
            )
            .having(
              (error) => error.message,
              'message',
              isNot(contains('null')),
            ),
      ),
    );
  });

  for (final doneMarker in [true, false]) {
    test(
      'prompt plus thinking usage survives without candidates ($doneMarker)',
      () async {
        stubSseResponse([
          eventBytes({
            'usageMetadata': {
              'promptTokenCount': 30,
              'thoughtsTokenCount': 12,
              'cachedContentTokenCount': 8,
            },
          }),
          if (doneMarker) utf8.encode('data: [DONE]\n\n'),
        ]);
        final chunks = <StreamingChunk>[];
        await expectLater(
          service
              .streamMessage(
                modelId: 'gemini-test',
                messages: const [
                  GeminiChatMessage(role: 'user', content: 'hello'),
                ],
              )
              .map((chunk) {
                chunks.add(chunk);
                return chunk;
              })
              .toList(),
          throwsA(
            isA<GeminiException>().having(
              (error) => error.code,
              'code',
              'network_error',
            ),
          ),
        );
        expect(chunks, isNotEmpty);
        for (final chunk in chunks) {
          expect(chunk.usage?.promptTokens, 30);
          expect(chunk.usage?.completionTokens, 12);
          expect(chunk.usage?.totalTokens, 42);
          expect(chunk.usage?.cachedTokens, 8);
        }
      },
    );
  }

  test('double usage counters parse', () async {
    stubSseResponse([
      eventBytes({
        'candidates': [
          {'finishReason': 'STOP'},
        ],
        'usageMetadata': {
          'promptTokenCount': 30.0,
          'candidatesTokenCount': 5.0,
        },
      }),
      utf8.encode('data: [DONE]\n\n'),
    ]);
    final chunks = await collectStream();
    expect(chunks.single.usage?.promptTokens, 30);
    expect(chunks.single.usage?.completionTokens, 5);
  });

  test('malformed content after text fails the stream', () async {
    stubSseResponse([
      utf8.encode(': keep-alive\n\ndata:\n\ndata: ping\n\n'),
      eventBytes(contentEvent('before', terminal: false)),
      utf8.encode('data: {broken json}\n\n'),
      utf8.encode('data: [DONE]\n\n'),
    ]);
    final received = <String?>[];

    await expectLater(
      service
          .streamMessage(
            modelId: 'gemini-test',
            messages: const [GeminiChatMessage(role: 'user', content: 'hello')],
          )
          .map((chunk) {
            received.add(chunk.content);
            return chunk;
          })
          .toList(),
      throwsA(
        isA<GeminiException>().having(
          (error) => error.errorCode,
          'errorCode',
          AppErrorCode.providerApiError,
        ),
      ),
    );
    expect(received, ['before']);
  });

  group('streaming SSE decoding', () {
    test('invalid byte does not starve following events', () async {
      stubSseResponse([
        [...eventBytes(contentEvent('before', terminal: false)), 0xFF, 0x0A],
        [
          ...eventBytes(contentEvent('after')),
          ...utf8.encode('data: [DONE]\n\n'),
        ],
      ]);

      final chunks = await collectStream().timeout(const Duration(seconds: 1));

      expect(chunks.map((chunk) => chunk.content), ['before', 'after']);
    });

    test('accepts data field without a space', () async {
      stubSseResponse([
        eventBytes(contentEvent('no space'), spaceAfterColon: false),
      ]);

      final chunks = await collectStream();

      expect(chunks.map((chunk) => chunk.content), ['no space']);
    });

    test('reassembles a multibyte codepoint split across chunks', () async {
      final bytes = eventBytes(
        contentEvent('split 😀'),
        trailingNewline: false,
      );
      final emojiStart = bytes.indexOf(0xF0);
      stubSseResponse([
        bytes.sublist(0, emojiStart + 2),
        bytes.sublist(emojiStart + 2),
      ]);

      final chunks = await collectStream();

      expect(chunks.map((chunk) => chunk.content), ['split 😀']);
    });

    test('delivers final event without a trailing newline', () async {
      stubSseResponse([
        eventBytes(contentEvent('at eof'), trailingNewline: false),
      ]);

      final chunks = await collectStream();

      expect(chunks.map((chunk) => chunk.content), ['at eof']);
    });

    test('usage-only final event yields a usage chunk', () async {
      stubSseResponse([
        [
          ...eventBytes({
            'candidates': [
              {'finishReason': 'STOP'},
            ],
            'usageMetadata': {
              'promptTokenCount': 12,
              'candidatesTokenCount': 7,
            },
          }),
          ...utf8.encode('data: [DONE]\n\n'),
        ],
      ]);

      final chunks = await collectStream();

      expect(chunks, hasLength(1));
      expect(chunks.single.content, isNull);
      expect(chunks.single.reasoning, isNull);
      expect(chunks.single.usage?.promptTokens, 12);
      expect(chunks.single.usage?.completionTokens, 7);
      expect(chunks.single.usage?.totalTokens, 19);
    });
  });
}

final class _RejectionAdapter implements HttpClientAdapter {
  _RejectionAdapter(this.status, this.body, this.contentType);

  final int status;
  final String body;
  final String contentType;
  int requests = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests++;
    return ResponseBody.fromString(
      body,
      status,
      headers: {
        Headers.contentTypeHeader: [contentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
