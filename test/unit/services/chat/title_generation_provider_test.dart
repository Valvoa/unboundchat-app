// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart'
    show conversationRepositoryProvider;
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/openrouter/model_retry_scope.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/chat/title_generation_service.dart';
import 'package:unboundchat/services/cost/generation_cost_recorder.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/services/helpers/helper_model_notifier.dart';
import 'package:unboundchat/services/helpers/helper_model_settings.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';

import '../../../helpers/mock_services.dart';
import '../../../helpers/silent_error_log_capture.dart';
import '../../../helpers/test_data_builders.dart';

class _Gemini extends Mock implements GeminiService {}

class _SelfHosted extends Mock implements SelfHostedService {}

class _Recorder extends Mock implements GenerationCostRecorder {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final logs = SilentErrorLogCapture();
  setUp(() {
    logs.lines.clear();
    logs.install();
  });
  tearDown(logs.clear);

  for (final scenario in [
    'own server',
    'OpenAI',
    'Gemini',
    'OpenRouter',
    'free tier',
    'key removed',
    'key added',
    'old default',
    'chosen model',
    'chosen default',
    'disabled',
    'ZDR',
    'error',
    'refusal',
    'length',
    'no answer',
    'reasoning',
    'changed client',
  ]) {
    test('$scenario first message reaches only the title recipient', () async {
      const defaultKey = HelperModelSettings.defaultNamingKey;
      SharedPreferences.setMockInitialValues({
        if (scenario == 'old default') ...{
          'helper_chat_naming_model_key': defaultKey,
          'helper_playback_enabled': false,
        },
        if (scenario == 'chosen model')
          'helper_chat_naming_model_key': 'google:custom',
        if (scenario == 'ZDR') 'privacy_zdr_enabled': true,
        if (scenario == 'disabled') 'helper_chat_naming_enabled': false,
      });
      final repo = MockConversationRepository();
      final saved = Completer<String>();
      when(
        () => repo.getConversation(1),
      ).thenAnswer((_) async => buildTestConversation(title: 'New Chat'));
      when(() => repo.updateTitleAndEmoji(1, any(), any())).thenAnswer((
        call,
      ) async {
        saved.complete(call.positionalArguments[1] as String);
      });
      final recipients = <String>[];
      final router = MockOpenRouterService();
      final server = _SelfHosted();
      final openAI = MockOpenAIService();
      final gemini = _Gemini();
      final recorder = _Recorder();
      final free = scenario == 'free tier' || scenario == 'key removed';
      final original = MockOpenRouterService();
      when(() => original.isFreeTier).thenReturn(scenario != 'key removed');
      when(() => router.isFreeTier).thenReturn(free);
      for (final provider in [
        ApiProviderType.openRouter,
        ApiProviderType.google,
        ApiProviderType.openAi,
      ]) {
        when(
          () => recorder.runPaid<void>(
            provider: provider,
            service: provider == ApiProviderType.openRouter ? router : null,
            free: free,
            modelId: any(named: 'modelId'),
            request: any(named: 'request'),
          ),
        ).thenAnswer((call) async {
          await (call.namedArguments[#request]
              as Future<void> Function(PaidGenerationAttempt))(
            PaidGenerationAttempt(),
          );
        });
      }
      Stream<StreamingChunk> reply(String name, Invocation call) async* {
        final message = (call.namedArguments[#messages] as List).single;
        final content = switch (message) {
          ChatMessage m => m.content,
          GeminiChatMessage m => m.content,
          OpenAIChatMessage m => m.content,
          Map m => m['content'],
          _ => null,
        };
        recipients.add('$name:${call.namedArguments[#modelId]}');
        expect(content, contains('private input'));
        expect(ModelRetryScope.callerOwnsRetries, isTrue);
        if (scenario == 'error') throw const FormatException('synthetic');
        if (scenario == 'no answer') return;
        if (scenario == 'reasoning') {
          yield const StreamingChunk(
            content: '<think>\nTITLE: Hidden reasoning\n</think>',
          );
          return;
        }
        yield StreamingChunk(
          content: 'ICON: chats\nHUE: teal\nTITLE: Generated title',
          finishReason: scenario == 'refusal'
              ? 'content_filter'
              : scenario == 'length'
              ? 'length'
              : 'stop',
        );
      }

      when(
        () => router.streamMessage(
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          maxTokens: 100,
          cancelToken: any(named: 'cancelToken'),
          transferPurpose: AiTransferPurpose.title,
          transferOperation: any(named: 'transferOperation'),
          requestIsCurrent: any(named: 'requestIsCurrent'),
          freeTierPurpose: any(named: 'freeTierPurpose'),
          zdrEnabled: false,
        ),
      ).thenAnswer((call) => reply(free ? 'proxy' : 'OpenRouter', call));
      when(
        () => server.streamMessage(
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          maxTokens: 100,
          cancelToken: any(named: 'cancelToken'),
          transferPurpose: AiTransferPurpose.title,
          transferOperation: any(named: 'transferOperation'),
          requestIsCurrent: any(named: 'requestIsCurrent'),
        ),
      ).thenAnswer((call) => reply('own server', call));
      when(
        () => gemini.streamMessage(
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          maxTokens: 100,
          cancelToken: any(named: 'cancelToken'),
          transferPurpose: AiTransferPurpose.title,
          transferOperation: any(named: 'transferOperation'),
          requestIsCurrent: any(named: 'requestIsCurrent'),
        ),
      ).thenAnswer((call) => reply('Gemini', call));
      when(
        () => openAI.streamMessage(
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
          maxTokens: 100,
          cancelToken: any(named: 'cancelToken'),
          transferPurpose: AiTransferPurpose.title,
          transferOperation: any(named: 'transferOperation'),
          requestIsCurrent: any(named: 'requestIsCurrent'),
        ),
      ).thenAnswer((call) => reply('OpenAI', call));
      final container = ProviderContainer(
        overrides: [
          conversationRepositoryProvider.overrideWithValue(repo),
          asyncOpenRouterServiceProvider.overrideWith((_) async => router),
          asyncOpenAIServiceProvider.overrideWith((_) async => openAI),
          asyncGeminiServiceProvider.overrideWith((_) async => gemini),
          selfHostedServiceProvider(
            'endpoint',
          ).overrideWith((_) async => server),
          generationCostRecorderProvider.overrideWithValue(recorder),
          zdrEnabledProvider.overrideWithValue(false),
          allModelsProvider.overrideWithValue(const [
            UnifiedModel(
              id: 'gpt-4o-mini',
              name: 'small',
              provider: ApiProviderType.openAi,
            ),
            UnifiedModel(
              id: 'gemini-3.5-flash-lite',
              name: 'small',
              provider: ApiProviderType.google,
            ),
          ]),
        ],
      );
      addTearDown(container.dispose);
      if (scenario == 'chosen default') {
        final notifier = container.read(helperModelSettingsProvider.notifier);
        await notifier.waitForLoad();
        await notifier.setChatNamingModelKey(defaultKey);
      }
      final (provider, client) = switch (scenario) {
        'OpenAI' => (ApiProviderType.openAi, openAI),
        'Gemini' => (ApiProviderType.google, gemini),
        'free tier' ||
        'key removed' ||
        'key added' => (ApiProviderType.openRouter, original),
        'OpenRouter' => (ApiProviderType.openRouter, router),
        'changed client' => (ApiProviderType.selfHosted, _SelfHosted()),
        _ => (ApiProviderType.selfHosted, server),
      };
      final session =
          StreamingSession(
              conversationId: 1,
              assistantMessageId: 2,
              model: UnifiedModel(
                id: provider == ApiProviderType.selfHosted
                    ? 'endpoint/org/model:tag'
                    : 'large',
                name: 'chat',
                provider: provider,
              ),
            )
            ..chatClient = client
            ..isComplete = true;
      container
          .read(chatStreamingServiceProvider)
          .triggerTitleGenerationAfterStream(
            session: session,
            conversationId: 1,
            userMessage: 'private input',
          );
      final title = await saved.future.timeout(const Duration(seconds: 5));
      expect(recipients, switch (scenario) {
        'ZDR' ||
        'disabled' ||
        'changed client' ||
        'key removed' ||
        'key added' => <String>[],
        'OpenAI' => ['OpenAI:gpt-4o-mini'],
        'Gemini' => ['Gemini:gemini-3.5-flash-lite'],
        'OpenRouter' ||
        'chosen default' => ['OpenRouter:google/gemini-3-flash-preview'],
        'free tier' => ['proxy:$freeTierNamingModelId'],
        'chosen model' => ['Gemini:custom'],
        _ => ['own server:org/model:tag'],
      });
      final failure = [
        'ZDR',
        'changed client',
        'key removed',
        'key added',
        'error',
        'reasoning',
        'refusal',
        'length',
        'no answer',
      ].contains(scenario);
      expect(
        title,
        failure || scenario == 'disabled' ? 'private input' : 'Generated title',
      );
      if (failure) {
        expect(
          logs.lines.join('\n'),
          contains('event=chat.title_generation.degraded'),
        );
      }
    });
  }
  for (final google in [true, false]) {
    for (final scenario in [
      'ok',
      'stream_error',
      'unavailable',
      if (!google) 'invalid',
    ]) {
      final fail = scenario != 'ok';
      final unavailable = scenario == 'unavailable';
      final invalid = scenario == 'invalid';
      test('${google ? 'Google' : 'self-hosted'} naming $scenario', () async {
        SharedPreferences.setMockInitialValues({
          'helper_chat_naming_enabled': true,
          'helper_chat_naming_model_key': google
              ? 'google:gemini-test'
              : invalid
              ? 'selfHosted:invalid'
              : 'selfHosted:endpoint/org/model:tag',
        });
        final gemini = _Gemini();
        final selfHosted = _SelfHosted();
        final recorder = _Recorder();
        var paid = false;
        var dispatched = false;
        Stream<StreamingChunk> respond(Invocation call) async* {
          dispatched = true;
          expect(
            call.namedArguments[#modelId],
            google ? 'gemini-test' : 'org/model:tag',
          );
          expect(
            call.namedArguments[#transferPurpose],
            AiTransferPurpose.title,
          );
          expect(call.namedArguments[#cancelToken], isA<CancelToken>());
          expect(
            (call.namedArguments[#requestIsCurrent] as bool Function())(),
            isTrue,
          );
          if (google) expect(paid, isTrue);
          if (fail) throw const FormatException('private-canary');
          yield const StreamingChunk(
            content: 'ICON: chats\nHUE: teal\nTITLE: Generated title',
            generationId: 'naming-generation',
            usage: TokenUsage(
              promptTokens: 10,
              completionTokens: 5,
              totalTokens: 15,
            ),
          );
        }

        when(
          () => gemini.streamMessage(
            modelId: any(named: 'modelId'),
            messages: any(named: 'messages'),
            maxTokens: 100,
            cancelToken: any(named: 'cancelToken'),
            transferPurpose: AiTransferPurpose.title,
            transferOperation: any(named: 'transferOperation'),
            requestIsCurrent: any(named: 'requestIsCurrent'),
          ),
        ).thenAnswer(respond);
        when(
          () => selfHosted.streamMessage(
            modelId: any(named: 'modelId'),
            messages: any(named: 'messages'),
            maxTokens: 100,
            cancelToken: any(named: 'cancelToken'),
            transferPurpose: AiTransferPurpose.title,
            transferOperation: any(named: 'transferOperation'),
            requestIsCurrent: any(named: 'requestIsCurrent'),
          ),
        ).thenAnswer(respond);
        when(
          () => recorder.runPaid<void>(
            provider: ApiProviderType.google,
            modelId: 'gemini-test',
            request: any(named: 'request'),
          ),
        ).thenAnswer((call) async {
          paid = true;
          final attempt = PaidGenerationAttempt();
          await (call.namedArguments[#request]
              as Future<void> Function(PaidGenerationAttempt))(attempt);
          expect(attempt.generationId, 'naming-generation');
          expect(attempt.usage?.totalTokens, 15);
        });
        final container = ProviderContainer(
          overrides: [
            asyncGeminiServiceProvider.overrideWith(
              (_) async => unavailable ? null : gemini,
            ),
            selfHostedServiceProvider(
              'endpoint',
            ).overrideWith((_) async => unavailable ? null : selfHosted),
            generationCostRecorderProvider.overrideWithValue(recorder),
            zdrEnabledProvider.overrideWithValue(false),
          ],
        );
        addTearDown(container.dispose);
        final result = await container
            .read(titleGenerationServiceProvider)
            .generateTitleAndEmoji('private input');
        expect(dispatched, !unavailable && !invalid);
        if (fail) {
          expect(result, isNull);
          expect(
            logs.lines.join('\n'),
            contains('event=chat.title_generation.degraded'),
          );
          expect(
            logs.lines.join('\n'),
            contains('errorCode=operation_invalid_format'),
          );
          expect(logs.lines.join('\n'), isNot(contains('private-canary')));
        } else {
          expect(result?.title, 'Generated title');
          expect(result?.emoji, 'phosphor:chats@teal');
          expect(
            logs.lines.join('\n'),
            contains('event=chat.title_generation.started'),
          );
          expect(
            logs.lines.join('\n'),
            contains('event=chat.title_generation.ok'),
          );
        }
      });
    }
  }
}
