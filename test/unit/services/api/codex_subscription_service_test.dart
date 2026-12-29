// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/chat/title_generation_service.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/codex_auth_service.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/api/codex_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/api/model_server_tools.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/features/chat/domain/ai_safety_policy.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

class _MemoryStorage extends SecureStorageService {
  _MemoryStorage({super.localDataIdentity});
  String? value;

  @override
  Future<String?> readCodexCredentials() async => value;

  @override
  Future<void> writeCodexCredentials(String value) async => this.value = value;

  @override
  Future<void> deleteCodexCredentials() async => value = null;
}

class _BlockingStorage extends _MemoryStorage {
  final writeStarted = Completer<void>();
  final allowWrite = Completer<void>();

  @override
  Future<void> writeCodexCredentials(String value) async {
    writeStarted.complete();
    await allowWrite.future;
    await super.writeCodexCredentials(value);
  }
}

class _Adapter implements HttpClientAdapter {
  _Adapter({this.responseOverride});

  final String? responseOverride;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    final payload = switch (options.path) {
      '/api/accounts/deviceauth/usercode' => jsonEncode({
        'user_code': 'ABCD-EFGH',
        'device_auth_id': 'device-test',
        'interval': 3,
      }),
      '/api/accounts/deviceauth/token' => jsonEncode({
        'authorization_code': 'authorization-test',
        'code_verifier': 'verifier-test',
      }),
      '/oauth/token' => jsonEncode({
        'access_token': _token(DateTime.now().add(const Duration(hours: 1))),
        'refresh_token': 'rotated-refresh',
      }),
      '/models' => jsonEncode({
        'models': [
          {
            'slug': 'gpt-test',
            'display_name': 'GPT Test',
            'visibility': 'list',
            'supported_in_api': true,
            'input_modalities': ['text', 'image'],
          },
          {'slug': 'hidden-test', 'visibility': 'hide'},
          {
            'slug': 'unsupported-test',
            'visibility': 'list',
            'supported_in_api': false,
          },
        ],
      }),
      '/responses' =>
        responseOverride ??
            [
              'data: ${jsonEncode({'type': 'response.output_text.delta', 'delta': 'hello'})}',
              'data: ${jsonEncode({
                'type': 'response.output_text.annotation.added',
                'annotation': {'type': 'url_citation', 'url': 'https://example.com', 'title': 'Example'},
              })}',
              'data: ${jsonEncode({
                'type': 'response.output_item.done',
                'item': {'type': 'function_call', 'call_id': 'call_1', 'name': 'lookup', 'arguments': '{"q":"x"}'},
              })}',
              'data: ${jsonEncode({
                'type': 'response.completed',
                'response': {
                  'usage': {'input_tokens': 10, 'output_tokens': 4},
                },
              })}',
              'data: [DONE]',
              '',
            ].join('\n\n'),
      _ => throw StateError('Unexpected request path: ${options.path}'),
    };
    return ResponseBody(
      Stream.value(Uint8List.fromList(utf8.encode(payload))),
      200,
      headers: {
        Headers.contentTypeHeader: [
          options.path == '/responses'
              ? 'text/event-stream'
              : 'application/json',
        ],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

String _token(DateTime expiry) {
  String segment(Map<String, dynamic> data) =>
      base64Url.encode(utf8.encode(jsonEncode(data))).replaceAll('=', '');
  return '${segment({'alg': 'none'})}.${segment({
    'exp': expiry.millisecondsSinceEpoch ~/ 1000,
    'https://api.openai.com/auth': {'chatgpt_account_id': 'account-test'},
  })}.signature';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('ChatGPT alone gets the first message for the title', () async {
    SharedPreferences.setMockInitialValues({});
    final storage = _MemoryStorage()
      ..value = CodexCredentials(
        accessToken: _token(DateTime.now().add(const Duration(hours: 1))),
        refreshToken: 'refresh',
      ).encode();
    final adapter = _Adapter(
      responseOverride: [
        'data: ${jsonEncode({'type': 'response.output_text.delta', 'delta': 'ICON: chats\nHUE: teal\nTITLE: Test title'})}',
        'data: ${jsonEncode({
          'type': 'response.completed',
          'response': {
            'usage': {'input_tokens': 10, 'output_tokens': 5},
          },
        })}',
        '',
      ].join('\n\n'),
    );
    final service = CodexService(
      auth: CodexAuthService(storage: storage),
      dio: Dio()..httpClientAdapter = adapter,
    );
    var otherLookups = 0;
    final container = ProviderContainer(
      overrides: [
        asyncCodexServiceProvider.overrideWith((_) async => service),
        asyncOpenRouterServiceProvider.overrideWith((_) async {
          otherLookups++;
          return null;
        }),
        asyncOpenAIServiceProvider.overrideWith((_) async {
          otherLookups++;
          return null;
        }),
        asyncGeminiServiceProvider.overrideWith((_) async {
          otherLookups++;
          return null;
        }),
        allModelsProvider.overrideWithValue(const [
          UnifiedModel(
            id: 'gpt-5.4-mini',
            name: 'Mini',
            provider: ApiProviderType.chatGpt,
            supportsReasoning: true,
          ),
        ]),
        zdrEnabledProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    const model = UnifiedModel(
      id: 'gpt-test',
      name: 'chat',
      provider: ApiProviderType.chatGpt,
    );
    final result = await container
        .read(titleGenerationServiceProvider)
        .generateTitleAndEmoji(
          'First private message',
          recipient: (model: model, client: service),
        );
    expect(otherLookups, 0);
    expect(adapter.requests.single.path, '/responses');
    expect(
      jsonEncode(adapter.requests.single.data),
      contains('First private message'),
    );
    expect(adapter.requests.single.data['model'], 'gpt-5.4-mini');
    expect(adapter.requests.single.data['reasoning']['effort'], 'low');
    expect(result?.title, 'Test title');
  });

  test('malformed stored credentials fail without exposing their value', () {
    expect(
      () => CodexCredentials.decode('sensitive-but-invalid-value'),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          isNot(contains('sensitive-but-invalid-value')),
        ),
      ),
    );
  });

  test(
    'device authorization stores a complete token pair and signs out',
    () async {
      final storage = _MemoryStorage();
      final adapter = _Adapter();
      final auth = CodexAuthService(
        storage: storage,
        dio: Dio(
          BaseOptions(
            baseUrl: 'https://auth.openai.com',
            validateStatus: (_) => true,
          ),
        )..httpClientAdapter = adapter,
      );
      final challenge = await auth.beginLogin();
      expect(challenge.userCode, 'ABCD-EFGH');
      await auth.finishLogin(
        CodexDeviceChallenge(
          userCode: challenge.userCode,
          deviceAuthId: challenge.deviceAuthId,
          interval: Duration.zero,
        ),
      );
      expect((await auth.readCredentials())?.accountId, 'account-test');
      expect(adapter.requests.map((request) => request.path), [
        '/api/accounts/deviceauth/usercode',
        '/api/accounts/deviceauth/token',
        '/oauth/token',
      ]);
      await auth.signOut();
      expect(await auth.readCredentials(), isNull);
    },
  );

  test(
    'sign-out joins an admitted login write before deleting the pair',
    () async {
      final storage = _BlockingStorage();
      final auth = CodexAuthService(
        storage: storage,
        dio: Dio()..httpClientAdapter = _Adapter(),
      );
      final login = auth.finishLogin(
        CodexDeviceChallenge(
          userCode: 'test',
          deviceAuthId: 'test',
          interval: Duration.zero,
        ),
      );
      await storage.writeStarted.future;
      var signedOut = false;
      final otherAuth = CodexAuthService(storage: storage);
      final signOut = otherAuth.signOut().then((_) => signedOut = true);
      await Future<void>.delayed(Duration.zero);
      final completedBeforeWrite = signedOut;
      storage.allowWrite.complete();
      await login;
      await signOut;
      expect(completedBeforeWrite, false);
      expect(await auth.readCredentials(), isNull);
    },
  );

  test(
    'sign-out retires login authority before a queued exchange installs',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final storage = _MemoryStorage();
      final auth = CodexAuthService(
        storage: storage,
        dio: Dio()..httpClientAdapter = _Adapter(),
      );
      final login = auth.finishLogin(
        CodexDeviceChallenge(
          userCode: 'test',
          deviceAuthId: 'test',
          interval: Duration.zero,
        ),
      );
      await auth.signOut();
      await login;
      expect(await auth.readCredentials(), isNull);
      expect(
        lines.any((line) => line.contains(LogEvents.apiProviderCancelled.id)),
        true,
      );
    },
  );

  test('sign-out authority is isolated to its credential namespace', () async {
    final storage = _MemoryStorage(
      localDataIdentity: LocalDataIdentity.authenticated('login-owner'),
    );
    final otherStorage = _MemoryStorage(
      localDataIdentity: LocalDataIdentity.authenticated('other-owner'),
    );
    final auth = CodexAuthService(
      storage: storage,
      dio: Dio()..httpClientAdapter = _Adapter(),
    );
    final login = auth.finishLogin(
      CodexDeviceChallenge(
        userCode: 'test',
        deviceAuthId: 'test',
        interval: Duration.zero,
      ),
    );
    await CodexAuthService(storage: otherStorage).signOut();
    await login;
    expect(await auth.readCredentials(), isNotNull);
    expect(otherStorage.value, isNull);
  });

  for (final arguments in [null, 7, '{broken', '[]', '{}']) {
    test(
      'completed Codex cohort validates raw arguments: $arguments',
      () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final storage = _MemoryStorage()
          ..value = CodexCredentials(
            accessToken: _token(DateTime.now().add(const Duration(hours: 1))),
            refreshToken: 'refresh',
          ).encode();
        final frames = [
          {
            'type': 'response.output_item.done',
            'item': {
              'type': 'function_call',
              'call_id': 'valid',
              'name': 'lookup',
              'arguments': '{}',
            },
          },
          {
            'type': 'response.output_item.done',
            'item': {
              'type': 'function_call',
              'call_id': 'bad',
              'name': 'lookup',
              'arguments': ?arguments,
            },
          },
          {
            'type': 'response.completed',
            'response': {
              'usage': {'input_tokens': 2, 'output_tokens': 3},
            },
          },
        ];
        final service = CodexService(
          auth: CodexAuthService(storage: storage),
          dio: Dio()
            ..httpClientAdapter = _Adapter(
              responseOverride: frames
                  .map((frame) => 'data: ${jsonEncode(frame)}\n\n')
                  .join(),
            ),
        );
        final chunks = <StreamingChunk>[];
        final done = service
            .streamMessage(modelId: 'test', messages: const [])
            .forEach(chunks.add);
        if (arguments == '{}') {
          await done;
          expect(chunks.last.toolCalls, hasLength(2));
        } else {
          await expectLater(
            done,
            throwsA(isA<InvalidCompletedFunctionToolCalls>()),
          );
          expect(chunks.where((chunk) => chunk.hasToolCalls), isEmpty);
          expect(
            lines.any(
              (line) => line.contains(LogEvents.agentToolArgumentsDegraded.id),
            ),
            true,
          );
        }
        expect(
          chunks
              .where((chunk) => chunk.usage != null)
              .single
              .usage!
              .totalTokens,
          5,
        );
      },
    );
  }

  test('parallel refreshes rotate the token pair once', () async {
    final storage = _MemoryStorage()
      ..value = CodexCredentials(
        accessToken: _token(DateTime.now().subtract(const Duration(hours: 1))),
        refreshToken: 'old-refresh',
      ).encode();
    final adapter = _Adapter();
    final dio = Dio(
      BaseOptions(
        baseUrl: 'https://auth.openai.com',
        validateStatus: (_) => true,
      ),
    )..httpClientAdapter = adapter;
    final auth = CodexAuthService(storage: storage, dio: dio);
    final values = await Future.wait([
      auth.validCredentials(),
      auth.validCredentials(),
      auth.validCredentials(),
    ]);
    expect(
      adapter.requests.where((r) => r.path == '/oauth/token'),
      hasLength(1),
    );
    expect(values.map((v) => v.refreshToken).toSet(), {'rotated-refresh'});
    expect(
      CodexCredentials.decode(storage.value)?.refreshToken,
      'rotated-refresh',
    );
  });

  test(
    'sign-out waits for a token refresh before deleting credentials',
    () async {
      final storage = _BlockingStorage()
        ..value = CodexCredentials(
          accessToken: _token(
            DateTime.now().subtract(const Duration(hours: 1)),
          ),
          refreshToken: 'old-refresh',
        ).encode();
      final auth = CodexAuthService(
        storage: storage,
        dio: Dio(
          BaseOptions(
            baseUrl: 'https://auth.openai.com',
            validateStatus: (_) => true,
          ),
        )..httpClientAdapter = _Adapter(),
      );
      final refresh = auth.validCredentials();
      await storage.writeStarted.future;
      final signOut = auth.signOut();
      storage.allowWrite.complete();
      await refresh;
      await signOut;
      expect(await auth.readCredentials(), isNull);
    },
  );

  test(
    'Responses stream maps content and tool calls for the app agent loop',
    () async {
      final storage = _MemoryStorage()
        ..value = CodexCredentials(
          accessToken: _token(DateTime.now().add(const Duration(hours: 1))),
          refreshToken: 'refresh',
        ).encode();
      final auth = CodexAuthService(storage: storage);
      final adapter = _Adapter();
      final service = CodexService(
        auth: auth,
        dio: Dio()..httpClientAdapter = adapter,
      );
      final chunks = await service
          .streamMessage(
            modelId: 'gpt-test',
            maxTokens: 100,
            messages: const [
              ChatMessage(role: 'system', content: 'Follow instructions'),
              ChatMessage(role: 'user', content: 'Search'),
            ],
            tools: const [
              {
                'type': 'function',
                'function': {
                  'name': 'lookup',
                  'parameters': {'type': 'object'},
                },
              },
            ],
          )
          .toList();
      final request = adapter.requests.single;
      final body = request.data as Map;
      expect(body['store'], false);
      expect(body.containsKey('max_output_tokens'), isFalse);
      expect(body['instructions'], contains(aiSafetyPolicyPromptMarker));
      expect(body['instructions'], contains('Follow instructions'));
      expect((body['input'] as List).single['role'], 'user');
      expect((body['tools'] as List).single['name'], 'lookup');
      expect(request.headers['ChatGPT-Account-ID'], 'account-test');
      expect(chunks.where((c) => c.content != null).single.content, 'hello');
      expect(
        chunks.where((c) => c.citations != null).single.citations!.single.url,
        'https://example.com',
      );
      expect(
        chunks.where((c) => c.toolCalls != null).single.toolCalls!.single['id'],
        'call_1',
      );
      expect(
        chunks.where((c) => c.usage != null).single.usage!.totalTokens,
        14,
      );
    },
  );

  test('a stream ending with [DONE] before response.completed is reported as '
      'ended early', () async {
    final storage = _MemoryStorage()
      ..value = CodexCredentials(
        accessToken: _token(DateTime.now().add(const Duration(hours: 1))),
        refreshToken: 'refresh',
      ).encode();
    final service = CodexService(
      auth: CodexAuthService(storage: storage),
      dio: Dio()
        ..httpClientAdapter = _Adapter(responseOverride: 'data: [DONE]\n\n'),
    );
    await expectLater(
      service.streamMessage(
        modelId: 'gpt-test',
        messages: const [ChatMessage(role: 'user', content: 'Hello')],
      ),
      emitsError(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('ended early'),
        ),
      ),
    );
  });

  test('a stream cut off mid-answer keeps the partial text unfinished and is '
      'reported as ended early', () async {
    final storage = _MemoryStorage()
      ..value = CodexCredentials(
        accessToken: _token(DateTime.now().add(const Duration(hours: 1))),
        refreshToken: 'refresh',
      ).encode();
    final service = CodexService(
      auth: CodexAuthService(storage: storage),
      dio: Dio()
        ..httpClientAdapter = _Adapter(
          responseOverride:
              'data: ${jsonEncode({'type': 'response.output_text.delta', 'delta': 'partial'})}\n\n',
        ),
    );
    final chunks = <StreamingChunk>[];
    await expectLater(
      service
          .streamMessage(
            modelId: 'gpt-test',
            messages: const [ChatMessage(role: 'user', content: 'Hello')],
          )
          .forEach(chunks.add),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('ended early'),
        ),
      ),
    );
    expect(chunks.where((c) => c.content != null).single.content, 'partial');
    expect(chunks.where((c) => c.finishReason != null), isEmpty);
  });

  test('malformed response events are reported as an error', () async {
    final storage = _MemoryStorage()
      ..value = CodexCredentials(
        accessToken: _token(DateTime.now().add(const Duration(hours: 1))),
        refreshToken: 'refresh',
      ).encode();
    final service = CodexService(
      auth: CodexAuthService(storage: storage),
      dio: Dio()
        ..httpClientAdapter = _Adapter(
          responseOverride: 'data: {broken}\\n\\n',
        ),
    );
    await expectLater(
      service.streamMessage(
        modelId: 'gpt-test',
        messages: const [ChatMessage(role: 'user', content: 'Hello')],
      ),
      emitsError(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('malformed'),
        ),
      ),
    );
  });

  test('catalog exposes supported visible models and image input', () async {
    final storage = _MemoryStorage()
      ..value = CodexCredentials(
        accessToken: _token(DateTime.now().add(const Duration(hours: 1))),
        refreshToken: 'refresh',
      ).encode();
    final service = CodexService(
      auth: CodexAuthService(storage: storage),
      dio: Dio()..httpClientAdapter = _Adapter(),
    );
    final models = await service.getModels();
    expect(models, hasLength(1));
    expect(models.single.id, 'gpt-test');
    expect(models.single.supportsVision, isTrue);
  });

  test('tool follow-up replays the paired function call and result', () async {
    final storage = _MemoryStorage()
      ..value = CodexCredentials(
        accessToken: _token(DateTime.now().add(const Duration(hours: 1))),
        refreshToken: 'refresh',
      ).encode();
    final adapter = _Adapter();
    final service = CodexService(
      auth: CodexAuthService(storage: storage),
      dio: Dio()..httpClientAdapter = adapter,
    );
    await service
        .streamMessage(
          modelId: 'gpt-test',
          messages: const [
            ChatMessage(role: 'user', content: 'Look up ping'),
            ChatMessage(
              role: 'assistant',
              content: '',
              toolCalls: [
                {
                  'id': 'call_1',
                  'type': 'function',
                  'function': {
                    'name': 'lookup',
                    'arguments': '{"query":"ping"}',
                  },
                },
              ],
            ),
            ChatMessage(role: 'tool', content: 'pong', toolCallId: 'call_1'),
          ],
        )
        .drain<void>();
    final input = (adapter.requests.single.data as Map)['input'] as List;
    expect(input[1], {
      'type': 'function_call',
      'call_id': 'call_1',
      'name': 'lookup',
      'arguments': '{"query":"ping"}',
    });
    expect(input[2], {
      'type': 'function_call_output',
      'call_id': 'call_1',
      'output': 'pong',
    });
  });

  test(
    'v2 Codex request uses cache key and echoes encrypted reasoning',
    () async {
      final storage = _MemoryStorage()
        ..value = CodexCredentials(
          accessToken: _token(DateTime.now().add(const Duration(hours: 1))),
          refreshToken: 'refresh',
        ).encode();
      final adapter = _Adapter(
        responseOverride: [
          'data: ${jsonEncode({
            'type': 'response.output_item.done',
            'item': {'type': 'reasoning', 'encrypted_content': 'new-opaque'},
          })}',
          'data: ${jsonEncode({
            'type': 'response.completed',
            'response': {'output': <Object>[]},
          })}',
          'data: [DONE]',
          '',
        ].join('\n\n'),
      );
      final service = CodexService(
        auth: CodexAuthService(storage: storage),
        dio: Dio()..httpClientAdapter = adapter,
      );
      final chunks = await service
          .streamMessage(
            modelId: 'gpt-test',
            reasoningEffort: 'medium',
            promptCache: const PromptCacheDirectives(
              promptCacheKey: 'session-1',
            ),
            captureProviderReplay: true,
            messages: const [
              ChatMessage(
                role: 'assistant',
                content: '',
                providerReplay: {
                  'reasoning_items': [
                    {'type': 'reasoning', 'encrypted_content': 'old-opaque'},
                  ],
                },
                toolCalls: [
                  {
                    'id': 'call-1',
                    'function': {'name': 'lookup', 'arguments': '{}'},
                  },
                ],
              ),
            ],
          )
          .toList();
      final body = adapter.requests.single.data as Map;
      expect(body['prompt_cache_key'], 'session-1');
      expect(body['include'], ['reasoning.encrypted_content']);
      expect((body['input'] as List).first['encrypted_content'], 'old-opaque');
      expect(chunks.last.providerReplay, {
        'reasoning_items': [
          {'type': 'reasoning', 'encrypted_content': 'new-opaque'},
        ],
      });
    },
  );

  test('web search toggle uses the Codex native search tool', () async {
    final storage = _MemoryStorage()
      ..value = CodexCredentials(
        accessToken: _token(DateTime.now().add(const Duration(hours: 1))),
        refreshToken: 'refresh',
      ).encode();
    final adapter = _Adapter();
    final service = CodexService(
      auth: CodexAuthService(storage: storage),
      dio: Dio()..httpClientAdapter = adapter,
    );
    await service
        .streamMessage(
          modelId: 'gpt-test',
          messages: const [ChatMessage(role: 'user', content: 'Find a site')],
          webSearchEnabled: true,
        )
        .drain<void>();
    final tools = (adapter.requests.single.data as Map)['tools'] as List;
    expect(tools, [
      {'type': 'web_search'},
    ]);
  });

  test(
    'native search tool and stream fixture report sources and activity',
    () async {
      final storage = _MemoryStorage()
        ..value = CodexCredentials(
          accessToken: _token(DateTime.now().add(const Duration(hours: 1))),
          refreshToken: 'refresh',
        ).encode();
      final adapter = _Adapter(
        responseOverride: await File(
          'test/fixtures/web_extract/codex_stream.sse',
        ).readAsString(),
      );
      final service = CodexService(
        auth: CodexAuthService(storage: storage),
        dio: Dio()..httpClientAdapter = adapter,
      );
      final activity = <ModelServerToolActivity>[];
      final chunks = await service
          .streamMessage(
            modelId: 'gpt-test',
            messages: const [ChatMessage(role: 'user', content: 'Weather?')],
            tools: const [
              {
                'type': 'function',
                'function': {'name': 'lookup'},
              },
            ],
            serverTools: const [
              ModelServerTool.webSearch(
                searchContextSize: 'high',
                allowedDomains: ['example.org'],
              ),
            ],
            onServerToolActivity: activity.add,
          )
          .toList();
      final tools = (adapter.requests.single.data as Map)['tools'] as List;
      expect(tools, [
        {
          'type': 'function',
          'name': 'lookup',
          'description': '',
          'parameters': {},
        },
        {
          'type': 'web_search',
          'search_context_size': 'high',
          'filters': {
            'allowed_domains': ['example.org'],
          },
        },
      ]);
      expect(activity.first.count, 1);
      expect(activity.last.count, 1);
      expect(activity.last.queries, ['weather today']);
      expect(chunks.last.citations!.single.url, 'https://example.org/weather');
      expect(chunks.last.webSearchUsed, true);
    },
  );
}
