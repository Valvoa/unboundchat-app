// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/runtime/session/drift_session_store.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/chat/title_generation_service.dart';
import 'package:unboundchat/services/cost/generation_cost_recorder.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';

import '../../../helpers/test_database.dart';
import '../agent/runtime/facade/runtime_facade_harness.dart';

class _PaidBoundary extends Fake implements GenerationCostRecorder {
  _PaidBoundary([this.expected = ApiProviderType.openAi]);
  final ApiProviderType expected;
  int calls = 0;
  @override
  Future<T> runPaid<T>({
    ApiProviderType provider = ApiProviderType.openRouter,
    required String modelId,
    required Future<T> Function(PaidGenerationAttempt attempt) request,
    OpenRouterService? service,
    bool free = false,
    GenerationAdmissionReservation? parent,
  }) async {
    expect(provider, expected);
    calls++;
    return request(PaidGenerationAttempt());
  }
}

class _TitleAdapter implements HttpClientAdapter {
  _TitleAdapter({this.refuse = false, this.release});
  final bool refuse;
  final Future<void>? release;
  final entered = Completer<void>();
  final paths = <String>[];
  final bodies = <Map<String, dynamic>>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    paths.add(options.path);
    bodies.add(Map<String, dynamic>.from(options.data as Map));
    if (!entered.isCompleted) {
      entered.complete();
    }
    await release;
    if (refuse) {
      return ResponseBody.fromString(
        '{"error":{"message":"Synthetic refusal"}}',
        503,
      );
    }
    if (options.path.contains('streamGenerateContent')) {
      const reply =
          '{"candidates":[{"content":{"parts":[{"text":"TITLE: Synthetic title"}]},"finishReason":"STOP"}]}';
      return ResponseBody.fromString(
        'data: $reply\n\n',
        200,
        headers: {
          Headers.contentTypeHeader: ['text/event-stream'],
        },
      );
    }
    final delta = jsonEncode({
      'choices': [
        {
          'delta': {
            'content': 'ICON: chats\nHUE: navy\nTITLE: Synthetic title',
          },
        },
      ],
    });
    return ResponseBody.fromString(
      'data: $delta\n\ndata: [DONE]\n\n',
      200,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

ProviderContainer _titles(String model, _TitleAdapter adapter) {
  SharedPreferences.setMockInitialValues({
    'helper_chat_naming_enabled': true,
    'helper_chat_naming_model_key': 'openAi:$model',
  });
  final service = OpenAIService(
    apiKey: 'synthetic',
    dio: Dio()..httpClientAdapter = adapter,
  );
  return ProviderContainer(
    overrides: [
      asyncOpenAIServiceProvider.overrideWith((_) async => service),
      generationCostRecorderProvider.overrideWithValue(_PaidBoundary()),
      zdrEnabledProvider.overrideWithValue(false),
    ],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  UnifiedModel openAI(String id) =>
      UnifiedModel.fromOpenAI(OpenAIModel(id: id, name: id, ownedBy: 'openai'));
  UnifiedModel google(String id, bool thinking) => UnifiedModel.fromGemini(
    GeminiModel(id: id, name: id, thinking: thinking),
  );
  for (final (catalog, expected, effort, limit) in [
    ([openAI('gpt-5-mini'), openAI('gpt-4o-mini')], 'gpt-4o-mini', null, 100),
    ([openAI('gpt-5-mini')], 'gpt-5-mini', 'minimal', 256),
    ([openAI('gpt-5-nano')], 'gpt-5-nano', 'minimal', 256),
    ([openAI('gpt-5.4-nano')], 'gpt-5.4-nano', 'none', 100),
    ([openAI('o4-mini')], 'o4-mini', 'low', 256),
    (
      [
        google('gemini-3.5-flash-lite', true),
        google('gemini-2.0-flash-lite', false),
      ],
      'gemini-2.0-flash-lite',
      null,
      100,
    ),
    (
      [google('gemini-3.5-flash-lite', true)],
      'gemini-3.5-flash-lite',
      null,
      512,
    ),
    (<UnifiedModel>[], 'gemini-2.5-pro', null, 512),
  ]) {
    test('automatic title sends one bounded request to $expected', () async {
      SharedPreferences.setMockInitialValues({});
      final gemini = expected.startsWith('gemini');
      final model = gemini ? google('gemini-2.5-pro', true) : openAI('gpt-5');
      final adapter = _TitleAdapter();
      final dio = Dio()..httpClientAdapter = adapter;
      final direct = gemini
          ? null
          : OpenAIService(apiKey: 'synthetic', dio: dio);
      final googleClient = gemini
          ? GeminiService(apiKey: 'synthetic', dio: dio)
          : null;
      final recorder = _PaidBoundary(model.provider);
      final container = ProviderContainer(
        overrides: [
          asyncOpenAIServiceProvider.overrideWith((_) async => direct),
          asyncGeminiServiceProvider.overrideWith((_) async => googleClient),
          generationCostRecorderProvider.overrideWithValue(recorder),
          allModelsProvider.overrideWithValue(catalog),
          zdrEnabledProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      final title = await container
          .read(titleGenerationServiceProvider)
          .generateTitleAndEmoji(
            'Synthetic request',
            recipient: (model: model, client: direct ?? googleClient!),
          );
      expect(recorder.calls, 1);
      final body = adapter.bodies.single;
      if (gemini) {
        expect(adapter.paths.single, contains(expected));
        expect(body['generationConfig']['maxOutputTokens'], limit);
      } else {
        expect(body['model'], expected);
        expect(body['reasoning_effort'], effort);
        expect(body['max_completion_tokens'], limit);
      }
      expect(title?.title, 'Synthetic title');
    });
  }

  for (final model in const ['o1', 'o3', 'o4-mini', 'gpt-4o']) {
    test('actual title helper $model sends modern completion budget', () async {
      final adapter = _TitleAdapter();
      final container = _titles(model, adapter);
      addTearDown(container.dispose);
      final title = await container
          .read(titleGenerationServiceProvider)
          .generateTitleAndEmoji('Synthetic request');
      expect(title?.title, 'Synthetic title');
      final body = adapter.bodies.single;
      expect(body['model'], model);
      expect(body['max_completion_tokens'], 100);
      expect(body, isNot(contains('max_tokens')));
    });

    test(
      'late refused $model title helper does not prevent real main turn completion',
      () async {
        final release = Completer<void>();
        final adapter = _TitleAdapter(refuse: true, release: release.future);
        final container = _titles(model, adapter);
        final db = createTestDatabase();
        final conversations = ConversationRepositoryImpl(db);
        final messages = MessageRepositoryImpl(db);
        final chat = await conversations.createConversation(
          title: 'Synthetic helper failure',
        );
        final titleJoined = Completer<void>();
        TitleGenerationResult? title;
        final facade = buildHarnessFacade(
          db: db,
          sessions: DriftSessionStore(db),
          runs: AgentRunRepository(db),
          messages: messages,
          conversations: conversations,
          model: ScriptedModel([textReply('Synthetic main answer')]),
          gateway: CountingGateway(),
          onOwnedTitle:
              (
                _,
                text,
                _,
                transfer,
                parent,
                policy,
                current,
                cancellation,
              ) async {
                try {
                  title = await container
                      .read(titleGenerationServiceProvider)
                      .generateTitleAndEmoji(
                        text,
                        transferOperation: transfer,
                        parentAdmission: parent,
                        privacyPolicy: policy,
                        requestIsCurrent: current,
                        cancellationSignal: cancellation,
                      );
                } finally {
                  titleJoined.complete();
                }
              },
        );
        final terminal = facade
            .watchTurn(chat.id)
            .firstWhere(
              (state) =>
                  !state.active &&
                  state.lastStopReason == TurnStopReason.completed,
            );
        try {
          expect(
            (await facade.send(
              RuntimeSendRequest(
                conversationId: chat.id,
                text: 'Synthetic request',
                isNewConversation: true,
                model: harnessModel,
                identity: db.localDataIdentity,
              ),
            )).status,
            RuntimeSendStatus.started,
          );
          await adapter.entered.future;
          await terminal;
          expect(
            (await messages.getMessages(chat.id)).last.content,
            'Synthetic main answer',
          );
          expect(titleJoined.isCompleted, isFalse);
          expect(adapter.bodies.single['max_completion_tokens'], 100);
          expect(adapter.bodies.single, isNot(contains('max_tokens')));
          release.complete();
          await titleJoined.future;
          await facade.stop(chat.id);
          expect(title, isNull);
          expect(facade.isTurnInProgress(chat.id), isFalse);
        } finally {
          if (!release.isCompleted) {
            release.complete();
          }
          await facade.stop(chat.id);
          facade.dispose();
          container.dispose();
          await db.close();
        }
      },
    );
  }
}
