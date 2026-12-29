// SPDX-License-Identifier: MIT
import '../../../helpers/deployment_fixtures.dart';

import 'dart:io';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';

class MockDio extends Mock implements Dio {
  @override
  HttpClientAdapter httpClientAdapter = Dio().httpClientAdapter;

  @override
  BaseOptions options = BaseOptions();
  @override
  Interceptors get interceptors => Interceptors();
}

void main() {
  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        DeploymentFixtures.production,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  late OpenRouterService service;
  late MockDio mockDio;

  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    AppConfig.debugApplePureByokOverride = false;
    mockDio = MockDio();
    service = OpenRouterService(apiKey: 'test-key', dio: mockDio);
  });

  tearDown(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    AppConfig.debugApplePureByokOverride = null;
  });

  test('direct batch dispatch is blocked before the transport', () async {
    var requests = 0;
    final dio = Dio();
    final direct = OpenRouterService(apiKey: 'synthetic-key', dio: dio);
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          requests++;
          handler.resolve(Response(requestOptions: options, data: {}));
        },
      ),
    );
    addTearDown(() => dio.close(force: true));
    await expectLater(
      direct
          .streamMessage(
            modelId: 'vendor/model:batch',
            messages: const [ChatMessage(role: 'user', content: 'synthetic')],
          )
          .drain<void>(),
      throwsA(
        isA<OpenRouterException>().having(
          (e) => e.code,
          'code',
          ApiErrorCode.invalidRequest,
        ),
      ),
    );
    expect(requests, 0);
  });

  test('unconfigured build completes a BYOK chat without a backend', () async {
    BackendBuildProfile.debugSelectedOverride =
        BackendBuildProfile.unconfigured;
    final dio = MockDio();
    when(
      () => dio.post<dynamic>(
        any(),
        data: any(named: 'data'),
        options: any(named: 'options'),
      ),
    ).thenAnswer(
      (_) async => Response<dynamic>(
        requestOptions: RequestOptions(path: '/chat/completions'),
        data: {
          'choices': [
            {
              'message': {'content': 'local-test-answer'},
            },
          ],
        },
      ),
    );
    final byok = OpenRouterService(apiKey: 'synthetic-user-key', dio: dio);
    expect(
      await byok.sendMessage(
        modelId: 'example/model',
        messages: const [
          ChatMessage(role: 'user', content: 'synthetic request'),
        ],
      ),
      'local-test-answer',
    );
    expect(dio.options.headers.containsKey('HTTP-Referer'), isFalse);
    expect(byok.isFreeTier, isFalse);
  });

  test('internal profile rejects free-tier client before Dio use', () {
    BackendBuildProfile.debugSelectedOverride = _internalProfile();
    final dio = MockDio();

    expect(
      () => OpenRouterService.freeTier(deviceId: 'device-1', dio: dio),
      throwsA(
        isA<OpenRouterException>().having(
          (error) => error.code,
          'code',
          ApiErrorCode.freeTierUnavailable,
        ),
      ),
    );
    verifyNever(() => dio.get<dynamic>(any()));
    verifyNever(
      () => dio.post<dynamic>(
        any(),
        data: any(named: 'data'),
        options: any(named: 'options'),
      ),
    );
  });

  group('OpenRouterModel.fromJson', () {
    test('parses standard model correctly', () {
      final json = {
        'id': 'openai/gpt-4o',
        'name': 'GPT-4o',
        'description': 'OpenAI GPT-4o',
        'context_length': 128000,
        'pricing': {'prompt': '0.000005', 'completion': '0.000015'},
        'architecture': {
          'modality': 'text+image->text',
          'input_modalities': ['text', 'image'],
        },
        'top_provider': {'max_completion_tokens': 4096},
        'supported_parameters': ['tools', 'temperature'],
      };

      final model = OpenRouterModel.fromJson(json);

      expect(model.id, 'openai/gpt-4o');
      expect(model.name, 'GPT-4o');
      expect(model.contextLength, 128000);
      expect(model.promptPricing, 0.000005);
      expect(model.completionPricing, 0.000015);
      expect(model.capabilities, contains('vision'));
      expect(model.capabilities, contains('text'));
      expect(model.supportsTools, isTrue);
      expect(model.hasAvailableProvider, isTrue);
    });

    test('parses model with no provider as unavailable', () {
      final json = {
        'id': 'some/unavailable-model',
        'name': 'Unavailable Model',
        'top_provider': null,
      };

      final model = OpenRouterModel.fromJson(json);

      expect(model.hasAvailableProvider, isFalse);
    });

    test('detects image generation model from ID', () {
      final patterns = [
        'black-forest-labs/flux-1.1-pro',
        'openai/dall-e-3',
        'stability/stable-diffusion-xl',
      ];

      for (final id in patterns) {
        final model = OpenRouterModel.fromJson({
          'id': id,
          'name': id,
          'top_provider': {},
        });
        expect(
          model.capabilities,
          contains('image_generation'),
          reason: '$id should be detected as image generation',
        );
      }
    });

    test('parses audio support from input_modalities', () {
      final json = {
        'id': 'openai/gpt-4o-audio',
        'name': 'GPT-4o Audio',
        'architecture': {
          'modality': 'text+audio->text',
          'input_modalities': ['text', 'audio'],
        },
        'top_provider': {},
      };

      final model = OpenRouterModel.fromJson(json);
      expect(model.supportsAudio, isTrue);
    });

    test('parses reasoning support', () {
      final json = {
        'id': 'anthropic/claude-3.5-sonnet',
        'name': 'Claude 3.5 Sonnet',
        'supported_parameters': ['reasoning', 'tools'],
        'top_provider': {},
      };

      final model = OpenRouterModel.fromJson(json);
      expect(model.supportsReasoning, isTrue);
      expect(model.supportsTools, isTrue);
    });

    test('handles null pricing gracefully', () {
      final json = {
        'id': 'free/model',
        'name': 'Free Model',
        'pricing': null,
        'top_provider': {},
      };

      final model = OpenRouterModel.fromJson(json);
      expect(model.promptPricing, isNull);
      expect(model.completionPricing, isNull);
    });

    test('handles numeric pricing (not just string)', () {
      final json = {
        'id': 'test/model',
        'name': 'Test',
        'pricing': {
          'prompt': 0.000005, // numeric, not string
          'completion': '0.000015', // string
        },
        'top_provider': {},
      };

      final model = OpenRouterModel.fromJson(json);
      expect(model.promptPricing, 0.000005);
      expect(model.completionPricing, 0.000015);
    });

    test('copyWithZdr preserves all fields', () {
      const original = OpenRouterModel(
        id: 'test/model',
        name: 'Test',
        contextLength: 4096,
        supportsTools: true,
      );

      final withZdr = original.copyWithZdr(true);

      expect(withZdr.id, original.id);
      expect(withZdr.name, original.name);
      expect(withZdr.contextLength, original.contextLength);
      expect(withZdr.supportsTools, original.supportsTools);
      expect(withZdr.supportsZdr, isTrue);
      expect(original.supportsZdr, isFalse);
    });

    test('humanizes blank API names and exposes capability getters', () {
      final model = OpenRouterModel.fromJson({
        'id': 'google/gemini-3-pro-image:free',
        'name': ' ',
        'pricing': {'prompt': <String>[]},
        'architecture': {
          'modality': 'text+image->text+image',
          'input_modalities': ['text', 'image', 'file'],
          // Declared outputs decide image generation, not the ID.
          'output_modalities': ['image', 'audio'],
        },
        'top_provider': {},
      });

      expect(model.name, 'Gemini 3 Pro Image');
      expect(model.promptPricing, isNull);
      expect(model.supportsVision, isTrue);
      expect(model.supportsImageGeneration, isTrue);
      expect(model.supportsFiles, isTrue);
      expect(model.supportsAudioOutput, isTrue);
    });
  });

  group('attachment value helpers', () {
    test('expose data URLs and MIME helpers', () {
      const image = ImageAttachment(
        base64Data: 'aW1hZ2U=',
        mimeType: 'image/png',
      );
      const pdf = FileAttachment(
        base64Data: 'cGRm',
        mimeType: 'application/pdf',
        fileName: 'report.pdf',
      );
      const text = FileAttachment(
        base64Data: 'dHh0',
        mimeType: 'text/plain',
        fileName: 'notes.txt',
      );
      const audio = AudioAttachment(base64Data: 'YXVkaW8=', format: 'wav');

      expect(image.dataUrl, 'data:image/png;base64,aW1hZ2U=');
      expect(pdf.dataUrl, 'data:application/pdf;base64,cGRm');
      expect(pdf.isPdf, isTrue);
      expect(text.isPdf, isFalse);
      expect(audio.format, 'wav');
    });
  });

  group('OpenRouterBalance', () {
    test('parses balance from JSON', () {
      final json = {
        'label': 'Test Account',
        'limit': 100.0,
        'limit_remaining': 75.5,
        'usage': 24.5,
        'usage_daily': 5.0,
        'usage_weekly': 15.0,
        'usage_monthly': 24.5,
        'is_free_tier': false,
      };

      final balance = OpenRouterBalance.fromJson(json);

      expect(balance.label, 'Test Account');
      expect(balance.limit, 100.0);
      expect(balance.limitRemaining, 75.5);
      expect(balance.usage, 24.5);
      expect(balance.usageDaily, 5.0);
      expect(balance.usageWeekly, 15.0);
      expect(balance.usageMonthly, 24.5);
      expect(balance.isFreeTier, isFalse);
    });

    test('availableBalance uses limitRemaining when present', () {
      const balance = OpenRouterBalance(
        usage: 25.0,
        usageDaily: 5.0,
        usageWeekly: 15.0,
        usageMonthly: 25.0,
        limit: 100.0,
        limitRemaining: 75.0,
        isFreeTier: false,
      );

      expect(balance.availableBalance, 75.0);
    });

    test('availableBalance calculates from limit when no remaining', () {
      const balance = OpenRouterBalance(
        usage: 25.0,
        usageDaily: 5.0,
        usageWeekly: 15.0,
        usageMonthly: 25.0,
        limit: 100.0,
        isFreeTier: false,
      );

      expect(balance.availableBalance, 75.0);
    });

    test('isUnlimited when no limit set', () {
      const balance = OpenRouterBalance(
        usage: 25.0,
        usageDaily: 5.0,
        usageWeekly: 15.0,
        usageMonthly: 25.0,
        isFreeTier: true,
      );

      expect(balance.isUnlimited, isTrue);
      expect(balance.availableBalance, isNull);
    });
  });

  group('OpenRouterException', () {
    test('provides user-friendly message for auth error', () {
      final error = OpenRouterException(
        'Invalid API key',
        code: ApiErrorCode.authError,
      );
      expect(error.userMessage, contains('Invalid API key'));
    });

    test('provides user-friendly message for rate limit', () {
      final error = OpenRouterException(
        'Rate limited',
        code: ApiErrorCode.rateLimit,
      );
      expect(error.userMessage, contains('Too many requests'));
    });

    test('provides user-friendly message for context length', () {
      final error = OpenRouterException(
        'Context too long',
        code: ApiErrorCode.contextLength,
      );
      expect(error.userMessage, contains('too long'));
    });

    test('provides user-friendly message for content policy', () {
      final error = OpenRouterException(
        'Blocked',
        code: ApiErrorCode.contentPolicy,
      );
      expect(error.userMessage, contains('content policy'));
    });

    test('returns raw message for unknown code', () {
      final error = OpenRouterException(
        'Something weird happened',
        code: 'unknown_code',
      );
      expect(error.userMessage, 'Something weird happened');
    });
  });

  group('getModels', () {
    test('interactive catalog excludes only the batch variant', () async {
      const suffixes = [
        '',
        ':batch',
        ':free',
        ':extended',
        ':exacto',
        ':thinking',
        ':online',
        ':nitro',
        ':floor',
        ':future',
      ];
      when(() => mockDio.get(any())).thenAnswer(
        (_) async => Response(
          requestOptions: RequestOptions(),
          statusCode: 200,
          data: {
            'data': [
              for (final suffix in suffixes)
                {
                  'id': 'vendor/model$suffix',
                  'name': 'Model',
                  'top_provider': {'context_length': 8192},
                },
            ],
          },
        ),
      );
      expect((await service.getModels()).map((m) => m.id), [
        for (final suffix in suffixes)
          if (suffix != ':batch') 'vendor/model$suffix',
      ]);
    });

    test('returns filtered models with available providers', () async {
      when(() => mockDio.get(any())).thenAnswer(
        (_) async => Response(
          requestOptions: RequestOptions(),
          statusCode: 200,
          data: {
            'data': [
              {
                'id': 'openai/gpt-4o',
                'name': 'GPT-4o',
                'top_provider': {'max_completion_tokens': 4096},
              },
              {
                'id': 'unavailable/model',
                'name': 'Unavailable',
                'top_provider': null,
              },
            ],
          },
        ),
      );

      final models = await service.getModels();

      expect(models.length, 1);
      expect(models.first.id, 'openai/gpt-4o');
    });

    test('throws OpenRouterException on 401', () async {
      when(() => mockDio.get(any())).thenThrow(
        DioException(
          requestOptions: RequestOptions(),
          response: Response(
            requestOptions: RequestOptions(),
            statusCode: 401,
            data: {
              'error': {'message': 'Invalid key'},
            },
          ),
          type: DioExceptionType.badResponse,
        ),
      );

      expect(
        () => service.getModels(),
        throwsA(
          isA<OpenRouterException>().having(
            (e) => e.code,
            'code',
            ApiErrorCode.authError,
          ),
        ),
      );
    });

    test('throws OpenRouterException on timeout', () async {
      when(() => mockDio.get(any())).thenThrow(
        DioException(
          requestOptions: RequestOptions(),
          type: DioExceptionType.connectionTimeout,
        ),
      );

      expect(
        () => service.getModels(),
        throwsA(
          isA<OpenRouterException>().having(
            (e) => e.code,
            'code',
            ApiErrorCode.timeout,
          ),
        ),
      );
    });
  });

  group('error code detection', () {
    // Test via _handleError by triggering DioExceptions
    test('detects 429 as rate limit', () async {
      when(() => mockDio.get(any())).thenThrow(
        DioException(
          requestOptions: RequestOptions(),
          response: Response(
            requestOptions: RequestOptions(),
            statusCode: 429,
            data: {
              'error': {'message': 'Too many requests'},
            },
          ),
          type: DioExceptionType.badResponse,
        ),
      );

      expect(
        () => service.getModels(),
        throwsA(
          isA<OpenRouterException>().having(
            (e) => e.code,
            'code',
            ApiErrorCode.rateLimit,
          ),
        ),
      );
    });

    test('detects 402 as payment required', () async {
      when(() => mockDio.get(any())).thenThrow(
        DioException(
          requestOptions: RequestOptions(),
          response: Response(
            requestOptions: RequestOptions(),
            statusCode: 402,
            data: {
              'error': {'message': 'Insufficient credits'},
            },
          ),
          type: DioExceptionType.badResponse,
        ),
      );

      expect(
        () => service.getModels(),
        throwsA(
          isA<OpenRouterException>().having(
            (e) => e.code,
            'code',
            ApiErrorCode.paymentRequired,
          ),
        ),
      );
    });

    test('detects 503 as service unavailable', () async {
      when(() => mockDio.get(any())).thenThrow(
        DioException(
          requestOptions: RequestOptions(),
          response: Response(
            requestOptions: RequestOptions(),
            statusCode: 503,
            data: {
              'error': {'message': 'Service down'},
            },
          ),
          type: DioExceptionType.badResponse,
        ),
      );

      expect(
        () => service.getModels(),
        throwsA(
          isA<OpenRouterException>().having(
            (e) => e.code,
            'code',
            ApiErrorCode.serviceUnavailable,
          ),
        ),
      );
    });

    test('detects network error on connection failure', () async {
      when(() => mockDio.get(any())).thenThrow(
        DioException(
          requestOptions: RequestOptions(),
          type: DioExceptionType.connectionError,
          message: 'Connection refused',
        ),
      );

      expect(
        () => service.getModels(),
        throwsA(
          isA<OpenRouterException>().having(
            (e) => e.code,
            'code',
            ApiErrorCode.networkError,
          ),
        ),
      );
    });
  });

  group('isRetryableError', () {
    // We can test this through the streamMessage retry behavior,
    // but the method is private. Test the classification logic
    // through the exception properties instead.
    test('HttpException wrapping preserves its network error code', () {
      // HttpException wrapping is tested implicitly through stream error
      // handling — the service catches HttpException and wraps it
      // with code=network_error
      final error = OpenRouterException(
        'Connection interrupted',
        code: 'network_error',
      );
      expect(error.code, 'network_error');
    });
  });

  group('getZdrModelIds', () {
    test('parses ZDR model IDs from wrapped response', () async {
      when(() => mockDio.get(any())).thenAnswer(
        (_) async => Response(
          requestOptions: RequestOptions(),
          statusCode: 200,
          data: {
            'data': [
              {'id': 'openai/gpt-4o'},
              {'id': 'anthropic/claude-3.5-sonnet'},
            ],
          },
        ),
      );

      final ids = await service.getZdrModelIds();

      expect(ids, contains('openai/gpt-4o'));
      expect(ids, contains('anthropic/claude-3.5-sonnet'));
      expect(ids.length, 2);
    });

    test('parses ZDR model IDs from pipe-separated names', () async {
      when(() => mockDio.get(any())).thenAnswer(
        (_) async => Response(
          requestOptions: RequestOptions(),
          statusCode: 200,
          data: {
            'data': [
              {'name': 'Groq | qwen/qwen3-32b'},
              {'name': 'Together | meta-llama/llama-3-70b'},
            ],
          },
        ),
      );

      final ids = await service.getZdrModelIds();

      expect(ids, contains('qwen/qwen3-32b'));
      expect(ids, contains('meta-llama/llama-3-70b'));
    });

    test('handles direct array response', () async {
      when(() => mockDio.get(any())).thenAnswer(
        (_) async => Response(
          requestOptions: RequestOptions(),
          statusCode: 200,
          data: [
            {'id': 'model-1'},
            {'id': 'model-2'},
          ],
        ),
      );

      final ids = await service.getZdrModelIds();
      expect(ids.length, 2);
    });

    test('returns empty set on error', () async {
      when(() => mockDio.get(any())).thenThrow(
        DioException(
          requestOptions: RequestOptions(),
          type: DioExceptionType.connectionTimeout,
        ),
      );

      final ids = await service.getZdrModelIds();
      expect(ids, isEmpty);
    });

    test('free tier skips direct ZDR lookup', () async {
      final freeTierService = OpenRouterService.freeTier(deviceId: 'device-1');

      final ids = await freeTierService.getZdrModelIds();

      expect(ids, isEmpty);
    });

    test('returns empty set for unexpected ZDR response shape', () async {
      when(() => mockDio.get(any())).thenAnswer(
        (_) async => Response(
          requestOptions: RequestOptions(),
          statusCode: 200,
          data: 'not-json-shape',
        ),
      );

      final ids = await service.getZdrModelIds();

      expect(ids, isEmpty);
    });

    test('returns empty set when wrapped ZDR data has wrong type', () async {
      when(() => mockDio.get(any())).thenAnswer(
        (_) async => Response(
          requestOptions: RequestOptions(),
          statusCode: 200,
          data: {'data': 'not-a-list'},
        ),
      );

      final ids = await service.getZdrModelIds();

      expect(ids, isEmpty);
    });
  });

  group('getModelsWithZdrInfo', () {
    test('marks matching models with ZDR support', () async {
      var call = 0;
      when(() => mockDio.get(any())).thenAnswer((_) async {
        call++;
        if (call == 1) {
          return Response(
            requestOptions: RequestOptions(),
            statusCode: 200,
            data: {
              'data': [
                {'id': 'openai/gpt-4o', 'name': 'GPT-4o', 'top_provider': {}},
                {
                  'id': 'anthropic/claude-3.5-sonnet',
                  'name': 'Claude 3.5 Sonnet',
                  'top_provider': {},
                },
              ],
            },
          );
        }
        return Response(
          requestOptions: RequestOptions(),
          statusCode: 200,
          data: {
            'data': [
              {'id': 'anthropic/claude-3.5-sonnet'},
            ],
          },
        );
      });

      final models = await service.getModelsWithZdrInfo();

      expect(models, hasLength(2));
      expect(
        models.singleWhere((model) => model.id == 'openai/gpt-4o').supportsZdr,
        isFalse,
      );
      expect(
        models
            .singleWhere((model) => model.id == 'anthropic/claude-3.5-sonnet')
            .supportsZdr,
        isTrue,
      );
    });
  });

  group('GenerationInfo', () {
    test('missing cost is not a proved zero', () {
      final info = GenerationInfo.fromJson({'id': 'pending', 'model': 'model'});
      expect(info.settledCost, isNull);
    });

    for (final cost in [null, 'invalid', -1, double.infinity, double.nan]) {
      test('invalid cost $cost stays unknown', () {
        final info = GenerationInfo.fromJson({
          'id': 'pending',
          'model': 'model',
          'total_cost': cost,
        });
        expect(info.settledCost, isNull);
      });
    }
    for (final cost in [0, 0.0, 2, 0.25]) {
      test('explicit finite cost $cost is preserved', () {
        final info = GenerationInfo.fromJson({
          'id': 'settled',
          'model': 'model',
          'total_cost': cost,
        });
        expect(info.totalCost, cost);
      });
    }

    test('parses optional cost, token, provider, and timing fields', () {
      final info = GenerationInfo.fromJson({
        'id': 'gen-1',
        'upstream_id': 'upstream-1',
        'total_cost': 0.0012,
        'cache_discount': 0.0002,
        'model': 'openai/gpt-4o',
        'provider_name': 'OpenAI',
        'tokens_prompt': 12,
        'tokens_completion': 34,
        'native_tokens_cached': 8,
        'num_search_results': 3,
        'latency': 120,
        'generation_time': 95.5,
        'finish_reason': 'stop',
        'cancelled': false,
        'created_at': '2026-05-24T06:45:00Z',
      });

      expect(info.id, 'gen-1');
      expect(info.upstreamId, 'upstream-1');
      expect(info.totalCost, 0.0012);
      expect(info.cacheDiscount, 0.0002);
      expect(info.providerName, 'OpenAI');
      expect(info.promptTokens, 12);
      expect(info.completionTokens, 34);
      expect(info.nativeCachedTokens, 8);
      expect(info.numSearchResults, 3);
      expect(info.latencyMs, 120);
      expect(info.generationTimeMs, 95.5);
      expect(info.finishReason, 'stop');
      expect(info.cancelled, isFalse);
      expect(info.createdAt, DateTime.parse('2026-05-24T06:45:00Z'));
      expect(info.toString(), contains(r'cost: $0.001200'));
    });
  });

  // ── SSE parsing and protocol ──────────────────────────────────
  //
  // Exercises the SSE-event loop in OpenRouterService._streamMessageInternal
  // (lib/services/api/openrouter/openrouter_client.dart) at byte-feed
  // granularity, plus the headers set on every chat-completions
  // request. Drives a controlled Stream<Uint8List> through MockDio's
  // post<ResponseBody>.

  group('SSE parsing and protocol', () {
    setUpAll(() {
      registerFallbackValue(Options());
      registerFallbackValue(<String, dynamic>{});
      registerFallbackValue(RequestOptions(path: ''));
    });

    /// Builds a Dio Response<ResponseBody> whose `.data.stream` is
    /// fed by the returned controller. Caller adds raw bytes for one
    /// or more SSE events and closes the controller to terminate.
    ({Response<ResponseBody> response, StreamController<Uint8List> ctrl})
    fakeSseResponse() {
      final ctrl = StreamController<Uint8List>();
      final body = ResponseBody(
        ctrl.stream,
        200,
        headers: {
          'content-type': ['text/event-stream'],
        },
      );
      final response = Response<ResponseBody>(
        requestOptions: RequestOptions(path: '/chat/completions'),
        data: body,
        statusCode: 200,
      );
      return (response: response, ctrl: ctrl);
    }

    /// Wires `mockDio.post<ResponseBody>(...)` to return [response].
    void stubPost(Response<ResponseBody> response) {
      when(
        () => mockDio.post<ResponseBody>(
          any(),
          data: any(named: 'data'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async => response);
    }

    /// Encode one complete SSE event ("data: ...\n\n").
    Uint8List ev(String json) =>
        Uint8List.fromList(utf8.encode('data: $json\n\n'));

    test('a stream that fails after the provider accepted the request is not '
        'retried', () async {
      // OpenRouter documents no idempotency key and no request
      // deduplication, so resubmitting an accepted request starts a second
      // billable generation. The old guard was hasYieldedContent, which is
      // still false when the connection drops after the response headers
      // but before the first SSE event — exactly the window that billed
      // twice.
      final (:response, :ctrl) = fakeSseResponse();
      stubPost(response);

      final done = service
          .streamMessage(
            modelId: 'google/gemini-3.5-flash',
            messages: const [ChatMessage(role: 'user', content: 'hello')],
          )
          .drain<void>();
      ctrl.addError(const HttpException('connection reset'));
      await ctrl.close();

      await expectLater(done, throwsA(isA<Object>()));
      verify(
        () => mockDio.post<ResponseBody>(
          any(),
          data: any(named: 'data'),
          options: any(named: 'options'),
        ),
      ).called(1);
    });

    test(
      'pre-header connection failure has unknown acceptance and is not retried',
      () async {
        // Missing headers cannot establish that the upstream never ran.
        var attempts = 0;
        when(
          () => mockDio.post<ResponseBody>(
            any(),
            data: any(named: 'data'),
            options: any(named: 'options'),
          ),
        ).thenAnswer((_) async {
          attempts++;
          throw DioException(
            requestOptions: RequestOptions(path: '/chat/completions'),
            type: DioExceptionType.connectionError,
          );
        });

        await expectLater(
          service
              .streamMessage(
                modelId: 'google/gemini-3.5-flash',
                messages: const [ChatMessage(role: 'user', content: 'hello')],
              )
              .drain<void>(),
          throwsA(isA<Object>()),
        );
        expect(attempts, 1);
      },
    );

    test('stream request omits deprecated usage include parameter', () async {
      final (:response, :ctrl) = fakeSseResponse();
      stubPost(response);

      final done = service
          .streamMessage(
            modelId: 'google/gemini-3.5-flash',
            messages: const [ChatMessage(role: 'user', content: 'hello')],
            tools: const [
              {
                'type': 'function',
                'function': {
                  'name': 'agent_test_tool',
                  'description': 'Test tool',
                  'parameters': {'type': 'object', 'properties': {}},
                },
              },
            ],
          )
          .drain<void>();
      ctrl.add(ev('[DONE]'));
      await ctrl.close();
      await done.timeout(const Duration(seconds: 2));

      final captured =
          verify(
                () => mockDio.post<ResponseBody>(
                  any(),
                  data: captureAny(named: 'data'),
                  options: any(named: 'options'),
                ),
              ).captured.single
              as Map<String, dynamic>;

      expect(captured, isNot(contains('usage')));
      expect(captured['stream'], isTrue);
      expect(captured['tools'], isA<List>());
      expect(captured['provider'], {'require_parameters': true});
    });

    test('ordinary free-tier chat omits the naming purpose header', () async {
      final freeTierService = OpenRouterService.freeTier(
        deviceId: 'test-device',
        dio: mockDio,
      );
      final (:response, :ctrl) = fakeSseResponse();
      stubPost(response);

      final done = freeTierService
          .streamMessage(
            modelId: 'google/gemini-3.5-flash-lite',
            messages: const [ChatMessage(role: 'user', content: 'hello')],
          )
          .drain<void>();
      ctrl.add(ev('[DONE]'));
      await ctrl.close();
      await done.timeout(const Duration(seconds: 2));

      final captured =
          verify(
                () => mockDio.post<ResponseBody>(
                  any(),
                  data: any(named: 'data'),
                  options: captureAny(named: 'options'),
                ),
              ).captured.single
              as Options;

      expect(captured.headers, isNot(contains('x-free-tier-purpose')));
    });

    test(
      'stream request includes deny-retention routing when ZDR is on',
      () async {
        final (:response, :ctrl) = fakeSseResponse();
        stubPost(response);

        final done = service
            .streamMessage(
              modelId: 'openai/gpt-4o',
              messages: const [ChatMessage(role: 'user', content: 'private')],
              zdrEnabled: true,
            )
            .drain<void>();
        ctrl.add(ev('[DONE]'));
        await ctrl.close();
        await done.timeout(const Duration(seconds: 2));

        final captured =
            verify(
                  () => mockDio.post<ResponseBody>(
                    any(),
                    data: captureAny(named: 'data'),
                    options: any(named: 'options'),
                  ),
                ).captured.single
                as Map<String, dynamic>;

        expect(captured['provider'], {'zdr': true, 'data_collection': 'deny'});
      },
    );

    test('web search stream keeps deny-retention routing', () async {
      final (:response, :ctrl) = fakeSseResponse();
      stubPost(response);

      final done = service
          .streamMessage(
            modelId: 'openai/gpt-4o',
            messages: const [ChatMessage(role: 'user', content: 'private')],
            webSearchEnabled: true,
            zdrEnabled: true,
          )
          .drain<void>();
      ctrl.add(ev('[DONE]'));
      await ctrl.close();
      await done.timeout(const Duration(seconds: 2));

      final captured =
          verify(
                () => mockDio.post<ResponseBody>(
                  any(),
                  data: captureAny(named: 'data'),
                  options: any(named: 'options'),
                ),
              ).captured.single
              as Map<String, dynamic>;
      expect(captured['plugins'], isA<List>());
      expect(captured['provider'], {'zdr': true, 'data_collection': 'deny'});
    });

    test('non-streaming chat includes deny-retention routing', () async {
      when(
        () => mockDio.post<dynamic>(
          any(),
          data: any(named: 'data'),
          options: any(named: 'options'),
        ),
      ).thenAnswer(
        (_) async => Response<dynamic>(
          requestOptions: RequestOptions(path: '/chat/completions'),
          data: {
            'choices': [
              {
                'message': {'content': 'ok'},
              },
            ],
          },
        ),
      );

      await service.sendMessage(
        modelId: 'openai/gpt-4o',
        messages: const [ChatMessage(role: 'user', content: 'private')],
        zdrEnabled: true,
      );

      final captured =
          verify(
                () => mockDio.post<dynamic>(
                  any(),
                  data: captureAny(named: 'data'),
                  options: any(named: 'options'),
                ),
              ).captured.single
              as Map<String, dynamic>;
      expect(captured['provider'], {'zdr': true, 'data_collection': 'deny'});
    });

    test(
      'free-tier non-streaming helper collects SSE content and usage',
      () async {
        final freeTierService = OpenRouterService.freeTier(
          deviceId: 'device-1',
          dio: mockDio,
        );
        final (:response, :ctrl) = fakeSseResponse();
        stubPost(response);

        String? generationId;
        TokenUsage? usage;
        final resultFuture = freeTierService.sendSingleMessage(
          model: 'google/gemini-3.5-flash',
          systemPrompt: 'Translate the query.',
          userMessage: 'weather tomorrow',
          onGeneration: (id, tokenUsage) {
            generationId = id;
            usage = tokenUsage;
          },
        );

        ctrl.add(
          ev(
            '{"id":"gen-free-1","choices":[{"delta":{"content":"localized "}}]}',
          ),
        );
        ctrl.add(ev('{"choices":[{"delta":{"content":"query"}}]}'));
        ctrl.add(
          ev(
            '{"choices":[],"usage":{"prompt_tokens":12,'
            '"completion_tokens":3,"total_tokens":15,"cost":0.0004}}',
          ),
        );
        ctrl.add(ev('[DONE]'));
        await ctrl.close();

        expect(
          await resultFuture.timeout(const Duration(seconds: 2)),
          'localized query',
        );
        expect(generationId, 'gen-free-1');
        expect(usage?.promptTokens, 12);
        expect(usage?.completionTokens, 3);
        expect(usage?.totalTokens, 15);
        expect(usage?.cost, 0.0004);

        final options =
            verify(
                  () => mockDio.post<ResponseBody>(
                    any(),
                    data: any(named: 'data'),
                    options: captureAny(named: 'options'),
                  ),
                ).captured.single
                as Options;
        expect(options.responseType, ResponseType.stream);
      },
    );

    test('JSON chat includes deny-retention routing', () async {
      when(
        () => mockDio.post<dynamic>(
          any(),
          data: any(named: 'data'),
          options: any(named: 'options'),
        ),
      ).thenAnswer(
        (_) async => Response<dynamic>(
          requestOptions: RequestOptions(path: '/chat/completions'),
          data: {
            'choices': [
              {
                'message': {'content': '{"ok":true}'},
              },
            ],
          },
        ),
      );

      await service.sendJsonMessage(
        model: 'openai/gpt-4o',
        systemPrompt: 'Return JSON.',
        userMessage: 'private',
        zdrEnabled: true,
      );

      final captured =
          verify(
                () => mockDio.post<dynamic>(
                  any(),
                  data: captureAny(named: 'data'),
                  options: any(named: 'options'),
                ),
              ).captured.single
              as Map<String, dynamic>;
      expect(captured['provider'], {'zdr': true, 'data_collection': 'deny'});
    });

    test(
      'speech request includes ZDR and required-parameter routing',
      () async {
        when(
          () => mockDio.post<ResponseBody>(
            any(),
            data: any(named: 'data'),
            options: any(named: 'options'),
          ),
        ).thenAnswer(
          (_) async => Response<ResponseBody>(
            requestOptions: RequestOptions(path: '/chat/completions'),
            data: ResponseBody(const Stream<Uint8List>.empty(), 200),
            statusCode: 200,
          ),
        );

        await service.generateSpeech(
          text: 'private',
          modelId: 'openai/gpt-audio',
          zdrEnabled: true,
        );

        final encoded =
            verify(
                  () => mockDio.post<ResponseBody>(
                    any(),
                    data: captureAny(named: 'data'),
                    options: any(named: 'options'),
                  ),
                ).captured.single
                as String;
        final captured = jsonDecode(encoded) as Map<String, dynamic>;
        expect(captured['provider'], {
          'zdr': true,
          'data_collection': 'deny',
          'require_parameters': true,
        });
      },
    );

    test('multi-chunk JSON parsed once at event boundary', () async {
      final (:response, :ctrl) = fakeSseResponse();
      stubPost(response);

      // Single SSE event split across 3 byte slices.
      final fullEvent =
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': 'hi'},
              },
            ],
          })}\n\n';
      final bytes = utf8.encode(fullEvent);
      final third = (bytes.length / 3).ceil();

      // Use a microtask gap so the consumer drains between adds.
      final consumed = <StreamingChunk>[];
      final done = Completer<void>();
      final sub = service
          .streamMessage(
            modelId: 'openai/gpt-4o',
            messages: const [ChatMessage(role: 'user', content: 'hi')],
          )
          .listen(consumed.add, onDone: done.complete);

      ctrl.add(Uint8List.fromList(bytes.sublist(0, third)));
      await Future<void>.delayed(Duration.zero);
      ctrl.add(Uint8List.fromList(bytes.sublist(third, third * 2)));
      await Future<void>.delayed(Duration.zero);
      ctrl.add(Uint8List.fromList(bytes.sublist(third * 2)));
      ctrl.add(ev('[DONE]'));
      await ctrl.close();
      await done.future.timeout(const Duration(seconds: 2));
      await sub.cancel();

      // The buffer must hold partial bytes until the trailing '\n\n'
      // arrives — exactly one StreamingChunk parsed, with content 'hi'.
      expect(consumed, hasLength(1));
      expect(consumed.single.content, 'hi');
    });

    test("finish_reason 'stop' surfaces on the chunk", () async {
      final (:response, :ctrl) = fakeSseResponse();
      stubPost(response);

      final chunks = await _collectStream(service, () async {
        ctrl.add(
          ev(
            jsonEncode({
              'choices': [
                {
                  'delta': {'content': 'done'},
                  'finish_reason': 'stop',
                },
              ],
            }),
          ),
        );
        await ctrl.close();
      });

      expect(chunks, isNotEmpty);
      expect(chunks.last.finishReason, 'stop');
    });

    test("finish_reason 'tool_calls' surfaces with toolCalls", () async {
      final (:response, :ctrl) = fakeSseResponse();
      stubPost(response);

      final chunks = await _collectStream(service, () async {
        // Tool-call delta in chunk 1, finish_reason in chunk 2.
        ctrl.add(
          ev(
            jsonEncode({
              'choices': [
                {
                  'delta': {
                    'tool_calls': [
                      {
                        'index': 0,
                        'id': 'call_x',
                        'type': 'function',
                        'function': {
                          'name': 'web_search',
                          'arguments': '{"q":"a"}',
                        },
                      },
                    ],
                  },
                },
              ],
            }),
          ),
        );
        ctrl.add(
          ev(
            jsonEncode({
              'choices': [
                {'delta': {}, 'finish_reason': 'tool_calls'},
              ],
            }),
          ),
        );
        await ctrl.close();
      });

      // The final chunk reports finish_reason and carries the
      // accumulated tool calls.
      final terminal = chunks.firstWhere((c) => c.finishReason == 'tool_calls');
      expect(terminal.toolCalls, isNotNull);
      expect(terminal.toolCalls!, hasLength(1));
      expect(terminal.toolCalls!.first['id'], 'call_x');
    });

    test("finish_reason 'length' surfaces", () async {
      final (:response, :ctrl) = fakeSseResponse();
      stubPost(response);

      final chunks = await _collectStream(service, () async {
        ctrl.add(
          ev(
            jsonEncode({
              'choices': [
                {
                  'delta': {'content': 'truncated'},
                  'finish_reason': 'length',
                },
              ],
            }),
          ),
        );
        await ctrl.close();
      });
      expect(chunks.last.finishReason, 'length');
    });

    test("finish_reason 'content_filter' surfaces", () async {
      final (:response, :ctrl) = fakeSseResponse();
      stubPost(response);

      final chunks = await _collectStream(service, () async {
        ctrl.add(
          ev(
            jsonEncode({
              'choices': [
                {
                  'delta': {'content': 'flagged'},
                  'finish_reason': 'content_filter',
                },
              ],
            }),
          ),
        );
        await ctrl.close();
      });
      expect(chunks.last.finishReason, 'content_filter');
    });

    test('top-level id captured as generationId', () async {
      final (:response, :ctrl) = fakeSseResponse();
      stubPost(response);

      final chunks = await _collectStream(service, () async {
        ctrl.add(
          ev(
            jsonEncode({
              'id': 'gen-abc123',
              'choices': [
                {
                  'delta': {'content': 'x'},
                },
              ],
            }),
          ),
        );
        ctrl.add(ev('[DONE]'));
        await ctrl.close();
      });

      expect(chunks, isNotEmpty);
      // Any chunk surfacing the id should expose it on .generationId.
      final ids = chunks.map((c) => c.generationId).whereType<String>();
      expect(ids, contains('gen-abc123'));
    });

    test('annotations -> WebSearchCitation on chunk', () async {
      final (:response, :ctrl) = fakeSseResponse();
      stubPost(response);

      final chunks = await _collectStream(service, () async {
        ctrl.add(
          ev(
            jsonEncode({
              'choices': [
                {
                  'delta': {
                    'content': 'fact',
                    'annotations': [
                      {
                        'type': 'url_citation',
                        'url_citation': {
                          'url': 'https://example.com',
                          'title': 'Example',
                        },
                      },
                    ],
                  },
                },
              ],
            }),
          ),
        );
        ctrl.add(ev('[DONE]'));
        await ctrl.close();
      });

      final allCits = chunks.expand(
        (c) => c.citations ?? const <WebSearchCitation>[],
      );
      expect(allCits.map((c) => c.url), contains('https://example.com'));
    });

    test('in-stream {"error": {...}} body surfaces as '
        'OpenRouterException with classified code', () async {
      final (:response, :ctrl) = fakeSseResponse();
      stubPost(response);

      final chunks = <StreamingChunk>[];
      Object? caught;
      final done = Completer<void>();
      final sub = service
          .streamMessage(
            modelId: 'openai/gpt-4o',
            messages: const [ChatMessage(role: 'user', content: 'oops')],
          )
          .listen(
            chunks.add,
            onError: (e, _) {
              caught ??= e;
              if (!done.isCompleted) done.complete();
            },
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );

      ctrl.add(
        ev(
          jsonEncode({
            'error': {
              'message': 'context length exceeded',
              'code': 'context_length_exceeded',
            },
          }),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await ctrl.close();
      await done.future.timeout(const Duration(seconds: 2));
      await sub.cancel();

      expect(chunks, isEmpty);
      expect(caught, isA<OpenRouterException>());
      final ex = caught as OpenRouterException;
      expect(ex.message, contains('context length exceeded'));
      expect(ex.code, ApiErrorCode.contextLength);
    });

    test('DioException with a 4xx body surfaces server message in '
        'OpenRouterException.rawMessage', () async {
      when(
        () => mockDio.post<ResponseBody>(
          any(),
          data: any(named: 'data'),
          options: any(named: 'options'),
        ),
      ).thenThrow(
        DioException(
          requestOptions: RequestOptions(path: '/chat/completions'),
          response: Response<dynamic>(
            requestOptions: RequestOptions(path: '/chat/completions'),
            statusCode: 402,
            data: {
              'error': {'message': 'out of credits', 'code': 402},
            },
          ),
          type: DioExceptionType.badResponse,
        ),
      );

      final stream = service.streamMessage(
        modelId: 'openai/gpt-4o',
        messages: const [ChatMessage(role: 'user', content: 'pay up')],
      );

      Object? caught;
      try {
        await stream.drain<void>();
      } catch (e) {
        caught = e;
      }
      expect(caught, isA<OpenRouterException>());
      final ex = caught as OpenRouterException;
      // _handleError extracts the nested message into rawMessage and
      // re-throws an OpenRouterException carrying it.
      expect(ex.rawMessage ?? ex.message, contains('out of credits'));
    });

    test('streamed 400 ResponseBody surfaces redacted OpenRouterException '
        'detail', () async {
      final body = ResponseBody(
        Stream.value(
          Uint8List.fromList(
            utf8.encode(
              jsonEncode({
                'error': {
                  'message':
                      'Invalid tool schema near secret sk-12345678901234567890',
                  'code': 'invalid_request',
                },
              }),
            ),
          ),
        ),
        400,
      );
      when(
        () => mockDio.post<ResponseBody>(
          any(),
          data: any(named: 'data'),
          options: any(named: 'options'),
        ),
      ).thenThrow(
        DioException(
          requestOptions: RequestOptions(path: '/chat/completions'),
          response: Response<ResponseBody>(
            requestOptions: RequestOptions(path: '/chat/completions'),
            statusCode: 400,
            data: body,
          ),
          type: DioExceptionType.badResponse,
        ),
      );

      Object? caught;
      try {
        await service
            .streamMessage(
              modelId: 'google/gemini-3.5-flash',
              messages: const [ChatMessage(role: 'user', content: 'oops')],
            )
            .drain<void>();
      } catch (e) {
        caught = e;
      }

      expect(caught, isA<OpenRouterException>());
      final ex = caught as OpenRouterException;
      expect(ex.statusCode, 400);
      expect(ex.code, ApiErrorCode.invalidRequest);
      expect(ex.rawMessage ?? ex.message, contains('Invalid tool schema'));
      expect(ex.rawMessage ?? ex.message, isNot(contains('1234567890')));
    });

    test('Authorization / HTTP-Referer / X-Title headers set on '
        'constructor', () {
      // The OpenRouterService constructor writes BaseOptions onto
      // its Dio. We re-construct here against a fresh mock to assert
      // the headers without going through the streaming path.
      final fresh = MockDio();
      OpenRouterService(apiKey: 'sekrit', dio: fresh);
      expect(fresh.options.headers['Authorization'], 'Bearer sekrit');
      expect(fresh.options.headers['HTTP-Referer'], 'https://unboundchat.net');
      expect(fresh.options.headers['X-Title'], 'UnboundChat');
      expect(fresh.options.headers['Content-Type'], 'application/json');
    });

    test('data: [DONE] terminates the stream cleanly', () async {
      final (:response, :ctrl) = fakeSseResponse();
      stubPost(response);

      final chunks = await _collectStream(service, () async {
        ctrl.add(
          ev(
            jsonEncode({
              'choices': [
                {
                  'delta': {'content': 'bye'},
                },
              ],
            }),
          ),
        );
        ctrl.add(Uint8List.fromList(utf8.encode('data: [DONE]\n\n')));
        // Add a phantom chunk after [DONE] — must be ignored.
        ctrl.add(
          ev(
            jsonEncode({
              'choices': [
                {
                  'delta': {'content': 'NEVER'},
                },
              ],
            }),
          ),
        );
        await ctrl.close();
      });

      expect(chunks.map((c) => c.content), contains('bye'));
      expect(chunks.map((c) => c.content), isNot(contains('NEVER')));
    });

    test("lines that don't start with 'data: ' are ignored", () async {
      final (:response, :ctrl) = fakeSseResponse();
      stubPost(response);

      final chunks = await _collectStream(service, () async {
        // SSE comment line + blank line + a real event.
        ctrl.add(Uint8List.fromList(utf8.encode(':keepalive\n\n')));
        ctrl.add(
          ev(
            jsonEncode({
              'choices': [
                {
                  'delta': {'content': 'real'},
                },
              ],
            }),
          ),
        );
        ctrl.add(ev('[DONE]'));
        await ctrl.close();
      });

      expect(chunks.where((c) => c.content == 'real'), hasLength(1));
    });
  });
}

/// Convenience: drains the streamMessage output produced while
/// [pumpBytes] feeds the underlying byte stream. Cleans up the
/// subscription and returns the accumulated chunks.
Future<List<StreamingChunk>> _collectStream(
  OpenRouterService service,
  Future<void> Function() pumpBytes,
) async {
  final chunks = <StreamingChunk>[];
  final done = Completer<void>();
  final sub = service
      .streamMessage(
        modelId: 'openai/gpt-4o',
        messages: const [ChatMessage(role: 'user', content: 'x')],
      )
      .listen(
        chunks.add,
        onDone: done.complete,
        onError: (e) {
          if (!done.isCompleted) done.completeError(e);
        },
      );
  await pumpBytes();
  await done.future.timeout(const Duration(seconds: 2));
  await sub.cancel();
  return chunks;
}

const _profileFakeKey = 'synthetic-openrouter-profile-key';

BackendBuildProfile _internalProfile() {
  return DeploymentFixtures.validateForTesting(
    values: <String, Object?>{
      BackendBuildProfileDefines.profile:
          BackendBuildProfile.internalStagingMarker,
      BackendBuildProfileDefines.hermesEnvironment: 'staging',
      BackendBuildProfileDefines.hermesRelayOrigin:
          DeploymentFixtures.internalStagingHermesRelayOrigin,
      BackendBuildProfileDefines.supabaseUrl:
          DeploymentFixtures.internalStagingSupabaseUrl,
      BackendBuildProfileDefines.supabasePublishableKey: _profileFakeKey,
      BackendBuildProfileDefines.firebaseProjectId:
          DeploymentFixtures.internalStagingFirebaseProjectId,
      BackendBuildProfileDefines.firebaseProjectNumber:
          DeploymentFixtures.internalStagingFirebaseProjectNumber,
      BackendBuildProfileDefines.firebaseAppId:
          DeploymentFixtures.internalStagingFirebaseAppId,
      BackendBuildProfileDefines.androidPackageName:
          DeploymentFixtures.internalStagingAndroidPackageName,
      BackendBuildProfileDefines.googleWebClientId:
          DeploymentFixtures.internalStagingGoogleWebClientId,
      BackendBuildProfileDefines.revenueCatEnabled: false,
      BackendBuildProfileDefines.sentryEnabled: false,
      BackendBuildProfileDefines.serverFreeTierEnabled: false,
    },
    flutterAppFlavor: BackendBuildProfile.internalStagingFlutterFlavor,
    expectedPublishableKeySha256: sha256
        .convert(utf8.encode(_profileFakeKey))
        .toString(),
  );
}
