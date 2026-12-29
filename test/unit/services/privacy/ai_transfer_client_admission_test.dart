// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_consent_routes.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

void main() {
  late AiTransferConsentService service;
  late AiTransferClientAdmission admission;
  late bool current;
  late _Adapter adapter;
  late Dio dio;
  final route = directAiTransferRoute(
    id: 'openai',
    name: 'OpenAI',
    baseUrl: 'https://api.openai.com/v1',
  );
  final body = <String, dynamic>{
    'model': 'fixture',
    'messages': [
      {'role': 'user', 'content': 'synthetic'},
    ],
  };
  final scope = route.scope(AiTransferPurpose.chat, {
    AiTransferData.text,
    AiTransferData.instructions,
  });
  setUp(() {
    current = true;
    service = AiTransferConsentService(
      identity: LocalDataIdentity.authenticated('synthetic'),
      store: AiTransferConsentStore(_Persistence()),
      identityIsCurrent: () => true,
    )..configure('apple-ai-sharing-v2');
    admission = AiTransferClientAdmission(
      service: service,
      authorityIsCurrent: () async => current,
    );
    adapter = _Adapter();
    dio = Dio(BaseOptions(baseUrl: 'https://synthetic.invalid'))
      ..httpClientAdapter = adapter;
    dio.interceptors.add(
      AiTransferAdmissionInterceptor(
        admission: admission,
        resolveRoute: (_) async => route,
        enabled: true,
      ),
    );
  });
  Future<void> send({
    AiTransferPurpose? purpose = AiTransferPurpose.chat,
  }) async {
    await dio.post<void>(
      '/chat',
      data: body,
      options: Options(
        extra: {
          aiTransferOperationOption: service.beginOperation(),
          aiTransferPurposeOption: purpose,
        },
      ),
    );
  }

  test(
    'unknown, missing purpose and revoked permission send no content',
    () async {
      await expectLater(send(), throwsA(isA<DioException>()));
      expect(adapter.requests, isEmpty);
      expect(await service.approve(service.beginReview(scope)), isTrue);
      await expectLater(send(purpose: null), throwsA(isA<DioException>()));
      expect(adapter.requests, isEmpty);
      await send();
      expect(adapter.requests, hasLength(1));
      await service.revoke(scope: scope);
      await expectLater(send(), throwsA(isA<DioException>()));
      expect(adapter.requests, hasLength(1));
    },
  );
  test(
    'a fresh client cannot reuse an operation from an earlier account lifetime',
    () async {
      await service.approve(service.beginReview(scope));
      final oldOperation = service.beginOperation();
      final freshService = AiTransferConsentService(
        identity: service.identity,
        store: service.store,
        identityIsCurrent: () => true,
      )..configure('apple-ai-sharing-v2');
      dio.interceptors.clear();
      dio.interceptors.add(
        AiTransferAdmissionInterceptor(
          admission: AiTransferClientAdmission(
            service: freshService,
            authorityIsCurrent: () async => true,
          ),
          resolveRoute: (_) async => route,
          enabled: true,
        ),
      );
      await expectLater(
        dio.post<void>(
          '/chat',
          data: body,
          options: Options(
            extra: {
              aiTransferPurposeOption: AiTransferPurpose.chat,
              aiTransferOperationOption: oldOperation,
            },
          ),
        ),
        throwsA(isA<DioException>()),
      );
      expect(adapter.requests, isEmpty);
    },
  );
  test(
    'conditional parser grant never substitutes for exact plain route',
    () async {
      final parsed = AiTransferRoute(
        destination: route.destination,
        recipients: [
          ...route.recipients,
          AiTransferRecipient(id: 'synthetic-parser', name: 'Synthetic parser'),
        ],
        routingContext: 'synthetic-pdf',
        pdfEngine: 'mistral-ocr',
      );
      await service.approve(
        service.beginReview(
          parsed.scope(AiTransferPurpose.chat, {
            AiTransferData.text,
            AiTransferData.instructions,
            AiTransferData.document,
            AiTransferData.image,
          }),
        ),
      );
      // A PDF dropped by token pruning changes the actual route to plain text.
      await expectLater(send(), throwsA(isA<DioException>()));
      expect(adapter.requests, isEmpty);
      await service.approve(service.beginReview(scope));
      await send();
      expect(adapter.requests, hasLength(1));
    },
  );
  test('stale credential authority denies despite durable grant', () async {
    await service.approve(service.beginReview(scope));
    current = false;
    await expectLater(send(), throwsA(isA<DioException>()));
    expect(adapter.requests, isEmpty);
    current = true;
    await send();
    expect(adapter.requests, hasLength(1));
  });
  test('revoke during final authority check invalidates live permit', () async {
    await service.approve(service.beginReview(scope));
    var checks = 0;
    dio.interceptors.clear();
    dio.interceptors.add(
      AiTransferAdmissionInterceptor(
        admission: AiTransferClientAdmission(
          service: service,
          authorityIsCurrent: () async {
            if (++checks == 3) await service.revoke(scope: scope);
            return true;
          },
        ),
        resolveRoute: (_) async => route,
        enabled: true,
      ),
    );
    await expectLater(send(), throwsA(isA<DioException>()));
    expect(adapter.requests, isEmpty);
  });
  for (final invalidate in ['revoke', 'credential']) {
    test(
      'final adapter fence blocks $invalidate during downstream interceptor delay',
      () async {
        await service.approve(service.beginReview(scope));
        final paused = Completer<void>();
        final resume = Completer<void>();
        dio.httpClientAdapter = AiTransferAdmissionAdapter(
          adapter,
          enabled: true,
        );
        dio.interceptors.add(
          InterceptorsWrapper(
            onRequest: (options, handler) async {
              paused.complete();
              await resume.future;
              handler.next(options);
            },
          ),
        );
        final sending = send();
        final failure = expectLater(sending, throwsA(isA<DioException>()));
        await paused.future;
        if (invalidate == 'revoke') {
          await service.revoke(scope: scope);
        } else {
          current = false;
        }
        resume.complete();
        await failure;
        expect(adapter.requests, isEmpty);
      },
    );
  }

  for (final invalidGuard in <Object?>[null, true, () => 'invalid']) {
    test(
      'malformed final policy guard $invalidGuard refuses before transport',
      () async {
        dio.interceptors.clear();
        dio.httpClientAdapter = AiTransferAdmissionAdapter(
          adapter,
          enabled: false,
        );
        await expectLater(
          dio.post<void>(
            '/chat',
            data: body,
            options: Options(
              extra: {aiTransferRequestCurrentOption: invalidGuard},
            ),
          ),
          throwsA(
            isA<DioException>().having(
              (error) => error.error,
              'known unsent refusal',
              isA<AiTransferAdmissionException>().having(
                (error) => error.reason,
                'reason',
                AiTransferAdmissionFailure.contextChanged,
              ),
            ),
          ),
        );
        expect(adapter.requests, isEmpty);
      },
    );
  }

  test(
    'Apple revocation during endpoint admission still denies dispatch',
    () async {
      await service.approve(service.beginReview(scope));
      dio.httpClientAdapter = AiTransferAdmissionAdapter(
        adapter,
        enabled: true,
        finalAdmission: (_) async => service.revoke(scope: scope),
      );
      await expectLater(send(), throwsA(isA<DioException>()));
      expect(adapter.requests, isEmpty);
    },
  );

  test(
    'endpoint admission runs after delayed interceptors without Apple consent',
    () async {
      dio.interceptors.clear();
      final entered = Completer<void>();
      final resume = Completer<void>();
      var enabled = true;
      dio.httpClientAdapter = AiTransferAdmissionAdapter(
        adapter,
        enabled: false,
        finalAdmission: (_) async {
          if (!enabled) {
            throw const AiTransferAdmissionException(
              AiTransferAdmissionFailure.contextChanged,
            );
          }
        },
      );
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) async {
            entered.complete();
            await resume.future;
            handler.next(options);
          },
        ),
      );
      final sending = send();
      final refused = expectLater(sending, throwsA(isA<DioException>()));
      await entered.future;
      enabled = false;
      resume.complete();
      await refused;
      expect(adapter.requests, isEmpty);
    },
  );

  test('throwing final guard is a sanitized known unsent refusal', () async {
    dio.interceptors.clear();
    dio.httpClientAdapter = AiTransferAdmissionAdapter(adapter, enabled: false);
    await expectLater(
      dio.post<void>(
        '/chat',
        data: body,
        options: Options(
          extra: {
            aiTransferRequestCurrentOption: () =>
                throw StateError('synthetic private detail'),
          },
        ),
      ),
      throwsA(
        isA<DioException>().having(
          (error) => error.error.toString(),
          'sanitized failure',
          'AI transfer admission: contextChanged',
        ),
      ),
    );
    expect(adapter.requests, isEmpty);
  });

  test('current explicit guard permits every admitted retry handoff', () async {
    dio.interceptors.clear();
    dio.httpClientAdapter = AiTransferAdmissionAdapter(adapter, enabled: false);
    var checks = 0;
    var policyCurrent = true;
    final options = Options(
      extra: {
        aiTransferRequestCurrentOption: () {
          checks++;
          return policyCurrent;
        },
      },
    );
    await dio.post<void>('/chat', data: body, options: options);
    expect(checks, 1);
    expect(adapter.requests, hasLength(1));
    policyCurrent = false;
    await expectLater(
      dio.post<void>('/chat', data: body, options: options),
      throwsA(isA<DioException>()),
    );
    expect(checks, 2);
    expect(adapter.requests, hasLength(1));
  });

  for (final appleConsentEnabled in [false, true]) {
    test(
      'final policy fence rejects held edit with Apple consent $appleConsentEnabled',
      () async {
        await service.approve(service.beginReview(scope));
        dio.interceptors.clear();
        dio.interceptors.add(
          AiTransferAdmissionInterceptor(
            admission: admission,
            resolveRoute: (_) async => route,
            enabled: appleConsentEnabled,
          ),
        );
        dio.httpClientAdapter = AiTransferAdmissionAdapter(
          adapter,
          enabled: appleConsentEnabled,
        );
        final entered = Completer<void>();
        final release = Completer<void>();
        var policyCurrent = true;
        dio.interceptors.add(
          InterceptorsWrapper(
            onRequest: (options, handler) async {
              entered.complete();
              await release.future;
              handler.next(options);
            },
          ),
        );
        final sending = dio.post<void>(
          '/chat',
          data: body,
          options: Options(
            extra: {
              aiTransferOperationOption: service.beginOperation(),
              aiTransferPurposeOption: AiTransferPurpose.chat,
              aiTransferRequestCurrentOption: () => policyCurrent,
            },
          ),
        );
        final refused = expectLater(
          sending,
          throwsA(
            isA<DioException>().having(
              (error) => error.error,
              'known unsent refusal',
              isA<AiTransferAdmissionException>().having(
                (error) => error.reason,
                'reason',
                AiTransferAdmissionFailure.contextChanged,
              ),
            ),
          ),
        );
        await entered.future.timeout(const Duration(seconds: 2));
        policyCurrent = false;
        release.complete();
        await refused;
        expect(adapter.requests, isEmpty);
      },
    );
  }

  for (final mutation in ['destination', 'category', 'purpose']) {
    test('final adapter denies downstream $mutation mutation', () async {
      await service.approve(service.beginReview(scope));
      dio.httpClientAdapter = AiTransferAdmissionAdapter(
        adapter,
        enabled: true,
      );
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            if (mutation == 'destination') {
              options.baseUrl = 'https://other.invalid';
            } else if (mutation == 'purpose') {
              options.extra[aiTransferPurposeOption] = AiTransferPurpose.agent;
            } else {
              options.data = {
                'messages': [
                  {
                    'role': 'user',
                    'content': [
                      {'type': 'image_url'},
                    ],
                  },
                ],
              };
            }
            handler.next(options);
          },
        ),
      );
      await expectLater(send(), throwsA(isA<DioException>()));
      expect(adapter.requests, isEmpty);
    });
  }

  test('cancelled request cannot use saved permission', () async {
    await service.approve(service.beginReview(scope));
    final token = CancelToken()..cancel();
    await expectLater(
      dio.post<void>(
        '/chat',
        data: body,
        cancelToken: token,
        options: Options(
          extra: {
            aiTransferOperationOption: service.beginOperation(),
            aiTransferPurposeOption: AiTransferPurpose.chat,
          },
        ),
      ),
      throwsA(isA<DioException>()),
    );
    expect(adapter.requests, isEmpty);
  });
  test('direct identity excludes credentials and private URL components', () {
    final direct = directAiTransferRoute(
      id: 'self-hosted',
      name: 'Ignored',
      endpointId: 'synthetic-endpoint',
      routingRevision: 'synthetic-revision',
      baseUrl: 'https://user:secret@host.invalid:8443/private?key=secret',
    );
    expect(direct.destination, 'https://host.invalid:8443');
    expect(
      jsonEncode(
        direct.scope(AiTransferPurpose.chat, {AiTransferData.text}).toJson(),
      ),
      isNot(contains('secret')),
    );
  });
  test('memory call metadata discloses memory without inspecting content', () {
    final categories = aiTransferPayloadCategories({
      'messages': [
        {
          'role': 'assistant',
          'tool_calls': [
            {
              'id': 'fixture',
              'function': {'name': 'memory_query', 'arguments': '{}'},
            },
          ],
        },
      ],
    }, AiTransferPurpose.chat);
    expect(
      categories,
      containsAll([
        AiTransferData.history,
        AiTransferData.toolResult,
        AiTransferData.memory,
      ]),
    );
    expect(
      aiTransferPayloadCategories({
        'messages': [
          {'role': 'user', 'content': 'memory_query'},
        ],
      }, AiTransferPurpose.chat),
      isNot(contains(AiTransferData.memory)),
    );
  });
  test('category extraction accounts for multimodal/history/agent data', () {
    expect(
      aiTransferPayloadCategories({
        'messages': [
          {
            'role': 'assistant',
            'content': [
              {'type': 'image_url'},
              {'type': 'input_audio'},
              {'type': 'file'},
            ],
          },
        ],
      }, AiTransferPurpose.agent),
      containsAll(AiTransferData.values),
    );
  });
  test(
    'model routes disclose named hosts and preserve narrower only and ZDR',
    () async {
      adapter.response = {
        'data': {
          'endpoints': [
            {'tag': 'host-a', 'provider_name': 'Host A'},
            {'tag': 'host-b', 'provider_name': 'Host B'},
          ],
        },
      };
      final routes = OpenRouterConsentRoutes(dio);
      final request = <String, dynamic>{
        'model': 'author/model',
        'provider': {
          'only': ['host-a'],
          'zdr': true,
        },
        'plugins': [
          {'id': 'web', 'engine': 'auto'},
        ],
        'messages': body['messages'],
      };
      final resolved = await routes.resolve(request);
      expect(resolved.providerTags, ['host-a']);
      expect(
        resolved.recipients.map((value) => value.name),
        containsAll(['OpenRouter', 'Host A', 'Exa']),
      );
      expect(
        resolved.recipients.map((value) => value.name),
        isNot(contains('Host B')),
      );
      await service.approve(
        service.beginReview(
          resolved.scope(AiTransferPurpose.chat, {
            AiTransferData.text,
            AiTransferData.instructions,
          }),
        ),
      );
      dio.interceptors.clear();
      dio.interceptors.add(
        AiTransferAdmissionInterceptor(
          admission: admission,
          resolveRoute: routes.resolve,
          enabled: true,
        ),
      );
      await dio.post<void>(
        '/chat',
        data: request,
        options: Options(
          extra: {
            aiTransferOperationOption: service.beginOperation(),
            aiTransferPurposeOption: AiTransferPurpose.chat,
          },
        ),
      );
      final sent = adapter.requests.last.data as Map;
      expect(sent['provider'], {
        'only': ['host-a'],
        'zdr': true,
      });
    },
  );
  test(
    'server search and fetch disclose recipients and fingerprint configuration',
    () async {
      adapter.response = {
        'data': {
          'endpoints': [
            {'tag': 'host-a', 'provider_name': 'Host A'},
          ],
        },
      };
      final routes = OpenRouterConsentRoutes(dio);
      final base = <String, dynamic>{'model': 'author/model'};
      final plain = await routes.resolve(base);
      final searched = await routes.resolve({
        ...base,
        'tools': [
          {
            'type': 'openrouter:web_search',
            'parameters': {'engine': 'exa', 'max_results': 3},
          },
          {
            'type': 'openrouter:web_fetch',
            'parameters': {'engine': 'firecrawl'},
          },
        ],
      });
      expect(
        searched.recipients.map((r) => r.id),
        containsAll(['exa', 'firecrawl']),
      );
      expect(searched.routingContext, isNot(plain.routingContext));
      final changed = await routes.resolve({
        ...base,
        'tools': [
          {
            'type': 'openrouter:web_search',
            'parameters': {'engine': 'exa', 'max_results': 4},
          },
          {
            'type': 'openrouter:web_fetch',
            'parameters': {'engine': 'firecrawl'},
          },
        ],
      });
      expect(changed.routingContext, isNot(searched.routingContext));
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      for (final engine in ['unknown', 'auto', null, 7]) {
        await expectLater(
          routes.resolve({
            ...base,
            'tools': [
              {
                'type': 'openrouter:web_search',
                'parameters': {'engine': engine},
              },
            ],
          }),
          throwsA(isA<AiTransferAdmissionException>()),
        );
      }
      expect(
        lines.where((line) => line.contains(LogEvents.apiProviderBlocked.id)),
        hasLength(4),
      );
    },
  );

  for (final mutation in ['recipient', 'configuration']) {
    test(
      'final dispatch revalidates server tool $mutation against consent',
      () async {
        adapter.response = {
          'data': {
            'endpoints': [
              {'tag': 'host-a', 'provider_name': 'Host A'},
            ],
          },
        };
        final routes = OpenRouterConsentRoutes(dio);
        final request = <String, dynamic>{
          'model': 'author/model',
          'messages': body['messages'],
          'provider': {
            'only': ['host-a'],
            'zdr': true,
          },
          if (mutation == 'configuration')
            'tools': [
              {
                'type': 'openrouter:web_search',
                'parameters': {'engine': 'exa', 'max_results': 3},
              },
            ],
        };
        final approved = await routes.resolve(request);
        await service.approve(
          service.beginReview(
            approved.scope(AiTransferPurpose.chat, {
              AiTransferData.text,
              AiTransferData.instructions,
            }),
          ),
        );
        adapter.requests.clear();
        dio.interceptors.clear();
        dio.httpClientAdapter = AiTransferAdmissionAdapter(
          adapter,
          enabled: true,
        );
        dio.interceptors.add(
          AiTransferAdmissionInterceptor(
            admission: admission,
            resolveRoute: routes.resolve,
            enabled: true,
          ),
        );
        dio.interceptors.add(
          InterceptorsWrapper(
            onRequest: (options, handler) {
              (options.data as Map)['tools'] = [
                {
                  'type': 'openrouter:web_search',
                  'parameters': {'engine': 'exa', 'max_results': 4},
                },
              ];
              handler.next(options);
            },
          ),
        );
        await expectLater(
          dio.post<void>(
            '/chat',
            data: request,
            options: Options(
              extra: {
                aiTransferOperationOption: service.beginOperation(),
                aiTransferPurposeOption: AiTransferPurpose.chat,
              },
            ),
          ),
          throwsA(isA<DioException>()),
        );
        expect(adapter.requests, isEmpty);
        expect(request['provider'], {
          'only': ['host-a'],
          'zdr': true,
        });
      },
    );
  }

  test(
    'aliases use finite provider registry and unknown restrictions deny',
    () async {
      adapter.response = {
        'data': [
          {'slug': 'host-a', 'name': 'Host A'},
          {'slug': 'host-b', 'name': 'Host B'},
        ],
      };
      final routes = OpenRouterConsentRoutes(dio);
      final resolved = await routes.resolve({'model': 'openrouter/auto'});
      expect(resolved.providerTags, ['host-a', 'host-b']);
      expect(adapter.requests.single.path, '/providers');
      await expectLater(
        routes.resolve({
          'model': 'openrouter/free',
          'provider': {
            'only': ['unknown'],
          },
        }),
        throwsA(isA<AiTransferAdmissionException>()),
      );
    },
  );
  test(
    'dynamic routing modifiers preserve static free catalog and disclose online search',
    () async {
      adapter.response = {
        'data': {
          'endpoints': [
            {'tag': 'host-a', 'provider_name': 'Host A'},
          ],
        },
      };
      final routes = OpenRouterConsentRoutes(dio);
      final resolved = await routes.resolve({
        'model': 'author/model:free:nitro:online:exacto',
      });
      expect(
        adapter.requests.single.path,
        '/models/author/model%3Afree/endpoints',
      );
      expect(resolved.recipients.map((value) => value.id), contains('exa'));
      await routes.resolve({
        'model': 'author/model:floor',
        'models': ['other/fallback'],
      });
      expect(
        adapter.requests.map((value) => value.path),
        containsAll([
          '/models/author/model/endpoints',
          '/models/other/fallback/endpoints',
        ]),
      );
    },
  );

  test('PDF routing pins native support or named Mistral fallback', () async {
    for (final native in [true, false]) {
      adapter.response = {
        'data': {
          'architecture': {
            'input_modalities': ['text', if (native) 'file'],
          },
          'endpoints': [
            {'tag': 'host-a', 'provider_name': 'Host A'},
          ],
        },
      };
      final resolved = await OpenRouterConsentRoutes(dio).resolve({
        'model': 'author/model',
        'messages': [
          {
            'role': 'user',
            'content': [
              {'type': 'file'},
            ],
          },
        ],
      });
      expect(resolved.pdfEngine, native ? 'native' : 'mistral-ocr');
      expect(
        resolved.recipients.any((recipient) => recipient.id == 'mistral-ocr'),
        !native,
      );
      expect(resolved.automaticPdfOcr, isFalse);
    }
    adapter.response = {
      'data': [
        {'slug': 'host-a', 'name': 'Host A'},
      ],
    };
    final automatic = await OpenRouterConsentRoutes(dio).resolve({
      'model': 'openrouter/auto',
      'messages': [
        {
          'role': 'user',
          'content': [
            {'type': 'file'},
          ],
        },
      ],
    });
    expect(automatic.pdfEngine, 'mistral-ocr');
    expect(automatic.automaticPdfOcr, isTrue);
  });

  test(
    'flattened document category needs explicitly reviewed permission',
    () async {
      await service.approve(service.beginReview(scope));
      await expectLater(
        dio.post<void>(
          '/chat',
          data: body,
          options: Options(
            extra: {
              aiTransferOperationOption: service.beginOperation(),
              aiTransferPurposeOption: AiTransferPurpose.chat,
              aiTransferSourceDataOption: {AiTransferData.document},
            },
          ),
        ),
        throwsA(isA<DioException>()),
      );
      expect(adapter.requests, isEmpty);
    },
  );

  test('ambiguous or hostile catalog identities fail closed', () async {
    for (final entries in [
      [
        {'slug': 'host-a', 'name': 'A'},
        {'slug': 'host-a', 'name': 'B'},
      ],
      [
        {'slug': 'secret?key=bad', 'name': 'A'},
      ],
      [
        {'slug': 'host-a', 'name': 'A\nB'},
      ],
    ]) {
      adapter.response = {'data': entries};
      await expectLater(
        OpenRouterConsentRoutes(dio).resolve({'model': 'openrouter/auto'}),
        throwsA(isA<AiTransferAdmissionException>()),
      );
    }
  });
}

final class _Persistence implements AiTransferConsentPersistence {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

final class _Adapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  Object response = const <String, Object>{};
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return ResponseBody.fromString(
      jsonEncode(response),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
