// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/chat/presentation/widgets/audio_message_player.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/message_actions.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/cost/generation_cost_recorder.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/voice/text_to_speech_service.dart';
import 'package:unboundchat/services/voice/tts_audio_cache.dart';
import 'package:unboundchat/services/voice/voice_providers.dart';

import '../../helpers/mock_services.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

class _Cache extends Mock implements TtsAudioCache {}

class _Device extends Mock implements TextToSpeechService {}

class _Recorder extends Mock implements GenerationCostRecorder {
  final attempts = <PaidGenerationAttempt>[];
  @override
  Future<T> runPaid<T>({
    ApiProviderType provider = ApiProviderType.openRouter,
    required String modelId,
    required Future<T> Function(PaidGenerationAttempt) request,
    OpenRouterService? service,
    bool free = false,
    GenerationAdmissionReservation? parent,
  }) async {
    final attempt = PaidGenerationAttempt();
    attempts.add(attempt);
    return request(attempt);
  }
}

Finder _read(Key key) => find.descendant(
  of: find.byKey(key),
  matching: find.byWidgetPredicate(
    (w) => w is Interactive && w.semanticLabel == 'Read',
  ),
);

const _cloudRefusedText =
    "OpenRouter refused the voice request, so your device's voice is reading "
    'this instead.';

Future<void> _until(WidgetTester tester, bool Function() predicate) async {
  for (var i = 0; i < 30 && !predicate(); i++) {
    await tester.pump(const Duration(milliseconds: 10));
  }
  expect(predicate(), isTrue);
}

void main() {
  setUpAll(() {
    registerFallbackValue(CancelToken());
    registerFallbackValue(Uint8List(0));
  });

  for (final interruption in ['Stop', 'disposal', 'message replacement']) {
    for (final outcome in ['audio', 'null', 'refused', 'error']) {
      testWidgets(
        '$interruption refuses late $outcome speech and device fallback',
        (tester) async {
          SharedPreferences.setMockInitialValues({
            'helper_playback_enabled': true,
            'helper_playback_model_key': 'openRouter:speech-model',
          });
          final fixture = createTestOverrides();
          addTearDown(fixture.db.close);
          final conversation = await insertTestConversation(fixture.db);
          final message = await insertTestMessage(
            fixture.db,
            conversationId: conversation.id,
            role: MessageRole.assistant,
            content: 'Read this answer',
          );
          final visible = ValueNotifier<Message?>(message);
          addTearDown(visible.dispose);
          final provider = MockOpenRouterService();
          final cache = _Cache();
          final device = _Device();
          final recorder = _Recorder();
          final reply = Completer<Uint8List?>();
          CancelToken? token;
          void Function(int)? progress;
          void Function()? refused;
          when(() => provider.isFreeTier).thenReturn(false);
          when(
            () => cache.getCachedPath(any(), any()),
          ).thenAnswer((_) async => null);
          when(
            () => provider.generateSpeech(
              transferPurpose: AiTransferPurpose.speech,
              transferOperation: any(named: 'transferOperation'),
              text: any(named: 'text'),
              modelId: any(named: 'modelId'),
              zdrEnabled: any(named: 'zdrEnabled'),
              requestIsCurrent: any(named: 'requestIsCurrent'),
              cancelToken: any(named: 'cancelToken'),
              onProgress: any(named: 'onProgress'),
              onGeneration: any(named: 'onGeneration'),
              onRefused: any(named: 'onRefused'),
            ),
          ).thenAnswer((call) {
            token = call.namedArguments[#cancelToken] as CancelToken;
            progress = call.namedArguments[#onProgress] as void Function(int);
            refused = call.namedArguments[#onRefused] as void Function();
            (call.namedArguments[#onGeneration]
                as OpenRouterGenerationCallback)(
              'actual-held-widget-generation',
              null,
            );
            return reply.future;
          });
          const key = ValueKey('speech-action');
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                ...fixture.overrides,
                generationCostRecorderProvider.overrideWithValue(recorder),
                asyncOpenRouterServiceProvider.overrideWith(
                  (_) async => provider,
                ),
                ttsAudioCacheProvider.overrideWithValue(cache),
                textToSpeechServiceProvider.overrideWithValue(device),
                entitlementAccessProvider.overrideWithValue(
                  const EntitlementAccessState(
                    pro: EntitlementDecision.granted,
                    sync: EntitlementDecision.granted,
                  ),
                ),
              ],
              child: Scaffold(
                body: ValueListenableBuilder<Message?>(
                  valueListenable: visible,
                  builder: (context, current, _) => current == null
                      ? const SizedBox()
                      : MessageActions(
                          key: key,
                          message: current,
                          colorScheme: Theme.of(context).colorScheme,
                          isUser: false,
                        ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.tap(_read(key));
          await _until(tester, () => token != null);
          progress!(10000);
          await tester.pump(const Duration(milliseconds: 250));
          switch (interruption) {
            case 'Stop':
              await tester.tap(_read(key));
            case 'disposal':
              visible.value = null;
            case 'message replacement':
              visible.value = message.copyWith(content: 'Replacement answer');
          }
          await tester.pump();
          expect(token!.isCancelled, isTrue);
          progress!(40000);
          switch (outcome) {
            case 'audio':
              reply.complete(Uint8List.fromList([1, 2]));
            case 'null':
              reply.complete(null);
            case 'refused':
              refused!();
              reply.complete(null);
            case 'error':
              reply.completeError(StateError('Synthetic held speech failure'));
          }
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          expect(find.byType(AudioMessagePlayer), findsNothing);
          expect(find.text(_cloudRefusedText), findsNothing);
          verifyNever(() => cache.store(any(), any(), any()));
          verifyNever(() => device.speak(any()));
          expect(
            recorder.attempts.single.generationId,
            'actual-held-widget-generation',
          );
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox());
          await tester.pump();
        },
      );
    }
  }

  for (final replacement in ['second Read', 'another message bubble']) {
    testWidgets('$replacement retains its own speech after the old caller exits', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({
        'helper_playback_enabled': true,
        'helper_playback_model_key': 'openRouter:speech-model',
      });
      final fixture = createTestOverrides();
      addTearDown(fixture.db.close);
      final conversation = await insertTestConversation(fixture.db);
      final firstMessage = await insertTestMessage(
        fixture.db,
        conversationId: conversation.id,
        role: MessageRole.assistant,
        content:
            '```ui\n{"type":"stats","items":[{"label":"Count","value":"12"}]}\n```',
      );
      final secondMessage = await insertTestMessage(
        fixture.db,
        conversationId: conversation.id,
        role: MessageRole.assistant,
        content:
            '```ui\n{"type":"stats","items":[{"label":"Count","value":"24"}]}\n```',
      );
      final showFirst = ValueNotifier(true);
      addTearDown(showFirst.dispose);
      final provider = MockOpenRouterService();
      final cache = _Cache();
      final device = _Device();
      final recorder = _Recorder();
      final replies = [Completer<Uint8List?>(), Completer<Uint8List?>()];
      final tokens = <CancelToken>[];
      when(() => provider.isFreeTier).thenReturn(false);
      when(
        () => cache.getCachedPath(any(), any()),
      ).thenAnswer((_) async => null);
      when(() => device.speak(any())).thenAnswer((_) async {});
      when(() => device.stop()).thenAnswer((_) async {});
      when(() => device.isSpeaking).thenReturn(false);
      when(
        () => provider.generateSpeech(
          transferPurpose: AiTransferPurpose.speech,
          transferOperation: any(named: 'transferOperation'),
          text: any(named: 'text'),
          modelId: any(named: 'modelId'),
          zdrEnabled: any(named: 'zdrEnabled'),
          requestIsCurrent: any(named: 'requestIsCurrent'),
          cancelToken: any(named: 'cancelToken'),
          onProgress: any(named: 'onProgress'),
          onGeneration: any(named: 'onGeneration'),
          onRefused: any(named: 'onRefused'),
        ),
      ).thenAnswer((call) {
        final index = tokens.length;
        expect(
          call.namedArguments[#text],
          index == 0 || replacement == 'second Read'
              ? 'Count: 12'
              : 'Count: 24',
        );
        tokens.add(call.namedArguments[#cancelToken] as CancelToken);
        (call.namedArguments[#onGeneration] as OpenRouterGenerationCallback)(
          'owned-widget-generation-$index',
          null,
        );
        return replies[index].future;
      });
      const firstKey = ValueKey('first-speech-action');
      const secondKey = ValueKey('second-speech-action');
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...fixture.overrides,
            generationCostRecorderProvider.overrideWithValue(recorder),
            asyncOpenRouterServiceProvider.overrideWith((_) async => provider),
            ttsAudioCacheProvider.overrideWithValue(cache),
            textToSpeechServiceProvider.overrideWithValue(device),
            entitlementAccessProvider.overrideWithValue(
              const EntitlementAccessState(
                pro: EntitlementDecision.granted,
                sync: EntitlementDecision.granted,
              ),
            ),
          ],
          child: Scaffold(
            body: ValueListenableBuilder<bool>(
              valueListenable: showFirst,
              builder: (context, visible, _) => Column(
                children: [
                  if (visible)
                    MessageActions(
                      key: firstKey,
                      message: firstMessage,
                      colorScheme: Theme.of(context).colorScheme,
                      isUser: false,
                    ),
                  if (replacement == 'another message bubble')
                    MessageActions(
                      key: secondKey,
                      message: secondMessage,
                      colorScheme: Theme.of(context).colorScheme,
                      isUser: false,
                    ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(_read(firstKey));
      await _until(tester, () => tokens.length == 1);
      if (replacement == 'second Read') {
        await tester.tap(_read(firstKey));
        await tester.pump();
        await tester.tap(_read(firstKey));
      } else {
        await tester.tap(_read(secondKey));
        await tester.pump();
        showFirst.value = false;
      }
      await tester.pump();
      expect(tokens.single.isCancelled, isTrue);
      // The replacement waits for the actual old transport to finish.
      expect(recorder.attempts, hasLength(1));
      replies.first.complete(Uint8List.fromList([1, 2]));
      await _until(tester, () => tokens.length == 2);
      expect(tokens.last.isCancelled, isFalse);
      expect(recorder.attempts, hasLength(2));
      verifyNever(() => cache.store(any(), any(), any()));
      verifyNever(() => device.speak(any()));
      replies.last.complete(null);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      verify(
        () => device.speak(
          replacement == 'second Read' ? 'Count: 12' : 'Count: 24',
        ),
      ).called(1);
      expect(recorder.attempts.map((attempt) => attempt.generationId), [
        'owned-widget-generation-0',
        'owned-widget-generation-1',
      ]);
      expect(find.byType(AudioMessagePlayer), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  }

  for (final refused in [true, false]) {
    testWidgets(
      refused
          ? 'refused cloud speech warns once before the device voice'
          : 'plain null cloud speech starts the device voice silently',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          'helper_playback_enabled': true,
          'helper_playback_model_key': 'openRouter:openai/gpt-audio-mini',
        });
        final fixture = createTestOverrides();
        addTearDown(fixture.db.close);
        final conversation = await insertTestConversation(fixture.db);
        final message = await insertTestMessage(
          fixture.db,
          conversationId: conversation.id,
          role: MessageRole.assistant,
          content: 'Read this answer',
        );
        final provider = MockOpenRouterService();
        final cache = _Cache();
        final device = _Device();
        final recorder = _Recorder();
        when(() => provider.isFreeTier).thenReturn(false);
        when(
          () => cache.getCachedPath(any(), any()),
        ).thenAnswer((_) async => null);
        when(() => device.speak(any())).thenAnswer((_) async {});
        when(() => device.stop()).thenAnswer((_) async {});
        when(() => device.isSpeaking).thenReturn(false);
        when(
          () => provider.generateSpeech(
            transferPurpose: AiTransferPurpose.speech,
            transferOperation: any(named: 'transferOperation'),
            text: any(named: 'text'),
            modelId: any(named: 'modelId'),
            zdrEnabled: any(named: 'zdrEnabled'),
            requestIsCurrent: any(named: 'requestIsCurrent'),
            cancelToken: any(named: 'cancelToken'),
            onProgress: any(named: 'onProgress'),
            onGeneration: any(named: 'onGeneration'),
            onRefused: any(named: 'onRefused'),
          ),
        ).thenAnswer((call) async {
          if (refused) (call.namedArguments[#onRefused] as void Function())();
          return null;
        });
        const key = ValueKey('refused-speech-action');
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...fixture.overrides,
              generationCostRecorderProvider.overrideWithValue(recorder),
              asyncOpenRouterServiceProvider.overrideWith(
                (_) async => provider,
              ),
              ttsAudioCacheProvider.overrideWithValue(cache),
              textToSpeechServiceProvider.overrideWithValue(device),
              entitlementAccessProvider.overrideWithValue(
                const EntitlementAccessState(
                  pro: EntitlementDecision.granted,
                  sync: EntitlementDecision.granted,
                ),
              ),
            ],
            child: Scaffold(
              body: Builder(
                builder: (context) => MessageActions(
                  key: key,
                  message: message,
                  colorScheme: Theme.of(context).colorScheme,
                  isUser: false,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.tap(_read(key));
        await _until(tester, () => recorder.attempts.isNotEmpty);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));

        verify(() => device.speak('Read this answer')).called(1);
        expect(
          find.text(_cloudRefusedText),
          refused ? findsOneWidget : findsNothing,
        );
        expect(tester.takeException(), isNull);
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
      },
    );
  }
}
