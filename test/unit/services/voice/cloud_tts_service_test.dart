// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/voice/tts_audio_cache.dart';
import 'package:unboundchat/services/voice/text_to_speech_service.dart';
import 'package:unboundchat/services/voice/voice_providers.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/cost/generation_cost_recorder.dart';
import 'package:unboundchat/services/helpers/helper_model_notifier.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/voice/cloud_tts_service.dart';

import '../../../helpers/mock_services.dart';

/// Runs paid requests in place and notes whether the provider call happened
/// inside the boundary. The boundary itself is covered by the recorder tests.
class _BoundaryRecorder extends Mock implements GenerationCostRecorder {
  final attempts = <PaidGenerationAttempt>[];
  var inside = false;

  @override
  Future<T> runPaid<T>({
    ApiProviderType provider = ApiProviderType.openRouter,
    required String modelId,
    required Future<T> Function(PaidGenerationAttempt attempt) request,
    OpenRouterService? service,
    bool free = false,
    GenerationAdmissionReservation? parent,
  }) async {
    final attempt = PaidGenerationAttempt();
    attempts.add(attempt);
    inside = true;
    try {
      return await request(attempt);
    } finally {
      inside = false;
    }
  }
}

class _Cache extends Mock implements TtsAudioCache {}

class _DeviceSpeech extends Mock implements TextToSpeechService {}

final class _UnsentAdapter implements HttpClientAdapter {
  int calls = 0;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls++;
    return ResponseBody.fromString('data: [DONE]\n\n', 200);
  }

  @override
  void close({bool force = false}) {}
}

Future<ProviderContainer> _container({
  required MockOpenRouterService provider,
  required _BoundaryRecorder recorder,
  required _Cache cache,
  LocalDataWorkAdmissionBarrier? barrier,
  _DeviceSpeech? device,
}) async {
  SharedPreferences.setMockInitialValues({
    'helper_playback_enabled': true,
    'helper_playback_model_key': 'openRouter:speech-model',
  });
  when(() => provider.isFreeTier).thenReturn(false);
  when(() => cache.getCachedPath(any(), any())).thenAnswer((_) async => null);
  when(() => cache.store(any(), any(), any())).thenAnswer(
    (call) async => '/synthetic/${call.positionalArguments.first}.wav',
  );
  final container = ProviderContainer(
    overrides: [
      generationCostRecorderProvider.overrideWithValue(recorder),
      asyncOpenRouterServiceProvider.overrideWith((_) async => provider),
      ttsAudioCacheProvider.overrideWithValue(cache),
      zdrEnabledProvider.overrideWithValue(false),
      if (barrier != null)
        localDataWorkAdmissionBarrierProvider.overrideWithValue(barrier),
      if (device != null) textToSpeechServiceProvider.overrideWithValue(device),
    ],
  );
  await container.read(helperModelSettingsProvider.notifier).waitForLoad();
  return container;
}

void _speech(
  MockOpenRouterService provider,
  Future<Uint8List?> Function(Invocation) answer,
) {
  when(
    () => provider.generateSpeech(
      transferPurpose: AiTransferPurpose.speech,
      transferOperation: any(named: 'transferOperation'),
      text: any(named: 'text'),
      modelId: any(named: 'modelId'),
      zdrEnabled: any(named: 'zdrEnabled'),
      cancelToken: any(named: 'cancelToken'),
      onProgress: any(named: 'onProgress'),
      onGeneration: any(named: 'onGeneration'),
      requestIsCurrent: any(named: 'requestIsCurrent'),
    ),
  ).thenAnswer(answer);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    registerFallbackValue(CancelToken());
    registerFallbackValue(Uint8List(0));
  });

  test(
    'speech refuses saved ZDR with unknown entitlement before payment',
    () async {
      SharedPreferences.setMockInitialValues({
        'helper_playback_enabled': true,
        'helper_playback_model_key': 'openRouter:speech-model',
        'privacy_zdr_enabled': true,
      });
      final recorder = _BoundaryRecorder();
      final adapter = _UnsentAdapter();
      final dio = Dio()..httpClientAdapter = adapter;
      final service = OpenRouterService(apiKey: 'synthetic', dio: dio);
      final container = ProviderContainer(
        overrides: [
          generationCostRecorderProvider.overrideWithValue(recorder),
          asyncOpenRouterServiceProvider.overrideWith((_) async => service),
          entitlementAccessProvider.overrideWithValue(
            const EntitlementAccessState(
              pro: EntitlementDecision.unknown,
              sync: EntitlementDecision.unknown,
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(helperModelSettingsProvider.notifier).waitForLoad();
      final speech = container.read(cloudTtsServiceProvider);
      final owner = speech.beginGeneration();
      expect(await speech.generateAudio('private', generation: owner), isNull);
      expect(owner.isCancelled, isTrue);
      expect(adapter.calls, 0);
      expect(recorder.attempts, isEmpty);
    },
  );

  test(
    'speech final Dio handoff refuses a policy edit after paid admission',
    () async {
      SharedPreferences.setMockInitialValues({
        'helper_playback_enabled': true,
        'helper_playback_model_key': 'openRouter:speech-model',
        'privacy_zdr_enabled': true,
      });
      final entered = Completer<void>();
      final release = Completer<void>();
      final adapter = _UnsentAdapter();
      final recorder = _BoundaryRecorder();
      final dio = Dio()..httpClientAdapter = adapter;
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) async {
            entered.complete();
            await release.future;
            handler.next(options);
          },
        ),
      );
      final provider = OpenRouterService(apiKey: 'synthetic', dio: dio);
      final container = ProviderContainer(
        overrides: [
          generationCostRecorderProvider.overrideWithValue(recorder),
          asyncOpenRouterServiceProvider.overrideWith((_) async => provider),
          entitlementAccessProvider.overrideWithValue(
            const EntitlementAccessState(
              pro: EntitlementDecision.granted,
              sync: EntitlementDecision.granted,
            ),
          ),
          allModelsProvider.overrideWithValue(const [
            UnifiedModel(
              id: 'speech-model',
              name: 'Qualified synthetic speech recipient',
              provider: ApiProviderType.openRouter,
              supportsZdr: true,
            ),
          ]),
        ],
      );
      addTearDown(container.dispose);
      await container.read(helperModelSettingsProvider.notifier).waitForLoad();
      final service = container.read(cloudTtsServiceProvider);
      final owner = service.beginGeneration();
      final audio = service.generateAudio('private', generation: owner);
      await entered.future;
      expect(recorder.attempts, hasLength(1));
      await container
          .read(privacySettingsProvider.notifier)
          .setZdrEnabled(false);
      release.complete();
      expect(await audio, isNull);
      expect(adapter.calls, 0);
      expect(owner.isCancelled, isTrue);
    },
  );

  test('cloud speech is requested only inside the paid boundary', () async {
    SharedPreferences.setMockInitialValues({
      'helper_playback_enabled': true,
      'helper_playback_model_key': 'openRouter:speech-model',
    });
    final service = MockOpenRouterService();
    final recorder = _BoundaryRecorder();
    final sentInside = <bool>[];
    when(() => service.isFreeTier).thenReturn(false);
    when(
      () => service.generateSpeech(
        transferPurpose: AiTransferPurpose.speech,
        transferOperation: any(named: 'transferOperation'),
        text: any(named: 'text'),
        modelId: any(named: 'modelId'),
        cancelToken: any(named: 'cancelToken'),
        zdrEnabled: any(named: 'zdrEnabled'),
        onProgress: any(named: 'onProgress'),
        onGeneration: any(named: 'onGeneration'),
        requestIsCurrent: any(named: 'requestIsCurrent'),
      ),
    ).thenAnswer((call) async {
      sentInside.add(recorder.inside);
      (call.namedArguments[#onGeneration] as OpenRouterGenerationCallback)(
        'gen-speech',
        null,
      );
      // A lost response after handoff: its hold must already be saved.
      throw StateError('response lost');
    });
    final container = ProviderContainer(
      overrides: [
        generationCostRecorderProvider.overrideWithValue(recorder),
        asyncOpenRouterServiceProvider.overrideWith((_) async => service),
        zdrEnabledProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    await container.read(helperModelSettingsProvider.notifier).waitForLoad();

    expect(
      await container.read(cloudTtsServiceProvider).generateAudio('hello'),
      isNull,
    );
    expect(sentInside, [true]);
    expect(recorder.attempts.single.generationId, 'gen-speech');
  });
  test(
    'Stop cancels the dispatched token, joins billing and refuses late audio',
    () async {
      final provider = MockOpenRouterService();
      final recorder = _BoundaryRecorder();
      final cache = _Cache();
      final dispatched = Completer<CancelToken>();
      final reply = Completer<Uint8List?>();
      void Function(int)? progress;
      _speech(provider, (call) {
        dispatched.complete(call.namedArguments[#cancelToken] as CancelToken);
        progress = call.namedArguments[#onProgress] as void Function(int);
        (call.namedArguments[#onGeneration] as OpenRouterGenerationCallback)(
          'gen-stopped',
          null,
        );
        return reply.future;
      });
      final container = await _container(
        provider: provider,
        recorder: recorder,
        cache: cache,
      );
      addTearDown(container.dispose);
      final service = container.read(cloudTtsServiceProvider);
      final owner = service.beginGeneration();
      final result = service.generateAudio(
        'hello',
        messageId: 1,
        generation: owner,
      );
      final token = await dispatched.future;
      progress!(20000);
      expect(owner.progressPercent, greaterThan(0));
      owner.cancel();
      expect(token.isCancelled, isTrue);
      progress!(40000);
      expect(owner.progressPercent, 0);
      var settled = false;
      unawaited(owner.completed.then((_) => settled = true));
      await Future<void>.delayed(Duration.zero);
      expect(settled, isFalse);
      reply.complete(Uint8List.fromList([1, 2]));
      expect(await result, isNull);
      await owner.completed;
      expect(recorder.attempts.single.generationId, 'gen-stopped');
      verifyNever(() => cache.store(any(), any(), any()));
    },
  );

  test(
    'replacement waits for old dispatch and stale Stop cannot cancel it',
    () async {
      final provider = MockOpenRouterService();
      final recorder = _BoundaryRecorder();
      final cache = _Cache();
      final sent = <Completer<Uint8List?>>[];
      final tokens = <CancelToken>[];
      final firstSent = Completer<void>();
      final secondSent = Completer<void>();
      _speech(provider, (call) {
        tokens.add(call.namedArguments[#cancelToken] as CancelToken);
        final response = Completer<Uint8List?>();
        sent.add(response);
        if (sent.length == 1) {
          firstSent.complete();
        } else {
          secondSent.complete();
        }
        return response.future;
      });
      final container = await _container(
        provider: provider,
        recorder: recorder,
        cache: cache,
      );
      addTearDown(container.dispose);
      final service = container.read(cloudTtsServiceProvider);
      final first = service.beginGeneration();
      final a = service.generateAudio('first', messageId: 1, generation: first);
      await firstSent.future;
      final second = service.beginGeneration();
      final b = service.generateAudio(
        'second',
        messageId: 2,
        generation: second,
      );
      await Future<void>.delayed(Duration.zero);
      expect(tokens, hasLength(1));
      expect(tokens.first.isCancelled, isTrue);
      sent.first.complete(Uint8List.fromList([1]));
      expect(await a, isNull);
      await secondSent.future;
      first.cancel();
      expect(tokens.last.isCancelled, isFalse);
      sent.last.complete(Uint8List.fromList([2]));
      expect(await b, '/synthetic/2.wav');
      verify(() => cache.store(2, 'second', any())).called(1);
      verifyNever(() => cache.store(1, any(), any()));
    },
  );

  test(
    'partition closure joins dispatched speech and invalidates Guest ABA',
    () async {
      final provider = MockOpenRouterService();
      final recorder = _BoundaryRecorder();
      final cache = _Cache();
      final barrier = LocalDataWorkAdmissionBarrier(
        const LocalDataIdentity.guest(),
      );
      final sent = Completer<CancelToken>();
      final reply = Completer<Uint8List?>();
      _speech(provider, (call) {
        sent.complete(call.namedArguments[#cancelToken] as CancelToken);
        (call.namedArguments[#onGeneration] as OpenRouterGenerationCallback)(
          'gen-partition',
          null,
        );
        return reply.future;
      });
      final container = await _container(
        provider: provider,
        recorder: recorder,
        cache: cache,
        barrier: barrier,
      );
      addTearDown(container.dispose);
      final service = container.read(cloudTtsServiceProvider);
      final owner = service.beginGeneration();
      final audio = service.generateAudio(
        'hello',
        messageId: 1,
        generation: owner,
      );
      final token = await sent.future;
      var closed = false;
      final closing = barrier.closeAndWait().then((_) => closed = true);
      expect(token.isCancelled, isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      reply.complete(Uint8List.fromList([1]));
      expect(await audio, isNull);
      await closing;
      barrier.open(const LocalDataIdentity.guest());
      expect(owner.isCurrent, isFalse);
      expect(recorder.attempts.single.generationId, 'gen-partition');
      verifyNever(() => cache.store(any(), any(), any()));
    },
  );

  test(
    'unstarted cancelled intermediary joins the actual predecessor',
    () async {
      final provider = MockOpenRouterService();
      final recorder = _BoundaryRecorder();
      final cache = _Cache();
      final sent = Completer<void>();
      final reply = Completer<Uint8List?>();
      var requests = 0;
      _speech(provider, (_) {
        requests++;
        if (requests == 1) {
          sent.complete();
          return reply.future;
        }
        return Future<Uint8List?>.value(null);
      });
      final container = await _container(
        provider: provider,
        recorder: recorder,
        cache: cache,
      );
      addTearDown(container.dispose);
      final service = container.read(cloudTtsServiceProvider);
      final a = service.beginGeneration();
      final first = service.generateAudio('synthetic first', generation: a);
      await sent.future;
      final intermediary = service.beginGeneration();
      final c = service.beginGeneration();
      final next = service.generateAudio('synthetic next', generation: c);
      var intermediarySettled = false;
      final middle = intermediary.completed.then((_) {
        intermediarySettled = true;
      });
      try {
        await pumpEventQueue(times: 30);
        expect(intermediarySettled, isFalse);
        expect(requests, 1);
        reply.complete(null);
        await first;
        await middle;
        await next;
        expect(requests, 2);
      } finally {
        if (!reply.isCompleted) reply.complete(null);
        await first;
        await middle;
        await next;
      }
    },
  );

  test('replacement cloud waits for previous native stop receipt', () async {
    final provider = MockOpenRouterService();
    final recorder = _BoundaryRecorder();
    final cache = _Cache();
    final device = _DeviceSpeech();
    final stopEntered = Completer<void>();
    final stopReceipt = Completer<void>();
    when(() => device.isSpeaking).thenReturn(true);
    when(() => device.speak(any())).thenAnswer((_) async {});
    when(() => device.stop()).thenAnswer((_) {
      if (!stopEntered.isCompleted) stopEntered.complete();
      return stopReceipt.future;
    });
    var requests = 0;
    _speech(
      provider,
      (_) async => ++requests == 1 ? null : Uint8List.fromList([1]),
    );
    final container = await _container(
      provider: provider,
      recorder: recorder,
      cache: cache,
      device: device,
    );
    addTearDown(container.dispose);
    final service = container.read(cloudTtsServiceProvider);
    final first = service.beginGeneration();
    expect(await service.generateAudio('first', generation: first), isNull);
    await service.speakWithLocalTts('first', generation: first);
    final second = service.beginGeneration();
    final next = service.generateAudio(
      'second',
      messageId: 2,
      generation: second,
    );
    try {
      await stopEntered.future;
      await Future<void>.delayed(Duration.zero);
      expect(
        requests,
        1,
        reason: 'Old native playback is still owned until its stop receipt.',
      );
    } finally {
      stopReceipt.complete();
      await next;
    }
  });

  test(
    'native fallback Stop joins a late start before replacement can speak',
    () async {
      final provider = MockOpenRouterService();
      final recorder = _BoundaryRecorder();
      final cache = _Cache();
      final device = _DeviceSpeech();
      final nativeStart = Completer<void>();
      final dispatched = Completer<void>();
      final events = <String>[];
      when(() => device.isSpeaking).thenReturn(true);
      when(() => device.speak(any())).thenAnswer((call) {
        events.add('start:${call.positionalArguments.first}');
        if (events.length == 1) {
          dispatched.complete();
          return nativeStart.future;
        }
        return Future<void>.value();
      });
      when(() => device.stop()).thenAnswer((_) async {
        events.add('stop');
      });
      _speech(provider, (_) async => null);
      final container = await _container(
        provider: provider,
        recorder: recorder,
        cache: cache,
        device: device,
      );
      addTearDown(container.dispose);
      final service = container.read(cloudTtsServiceProvider);
      final a = service.beginGeneration();
      await service.generateAudio('first', generation: a);
      final first = service.speakWithLocalTts('first', generation: a);
      await dispatched.future;
      final b = service.beginGeneration();
      final secondCloud = service.generateAudio('second', generation: b);
      await Future<void>.delayed(Duration.zero);
      expect(events, ['start:first']);
      nativeStart.complete();
      await first;
      await secondCloud;
      final second = service.speakWithLocalTts('second', generation: b);
      await second;
      expect(events, ['start:first', 'stop', 'start:second']);
      await service.stopLocalTts(generation: a);
      expect(events, ['start:first', 'stop', 'start:second']);
      b.cancel();
      await service.stopLocalTts(generation: b);
      expect(events, ['start:first', 'stop', 'start:second', 'stop']);
    },
  );
}
