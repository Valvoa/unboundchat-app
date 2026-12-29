// SPDX-License-Identifier: MIT
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:unboundchat/services/agent/runtime/tools/audio/audio_transcription_service.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/chat/presentation/controllers/attachment_encoder.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart'
    show BudgetExceededException;
import 'package:unboundchat/services/api/openrouter_service.dart'
    show ChatMessage, AiTransferPurpose, AiTransferConsentOperation;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/api/openrouter_service.dart'
    show OpenRouterService;
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/generation_cost_recorder.dart';
import 'package:unboundchat/services/helpers/helper_model_notifier.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';

import '../../../helpers/mock_services.dart';
import '../../../helpers/voice_wav.dart';

/// Runs paid requests in place and notes the boundary each ran under. The
/// boundary itself is covered by the recorder tests.
class _BoundaryRecorder extends Mock implements GenerationCostRecorder {
  final parents = <GenerationAdmissionReservation?>[];
  final free = <bool>[];
  var inside = false;
  var refuse = false;

  @override
  Future<T> runPaid<T>({
    ApiProviderType provider = ApiProviderType.openRouter,
    required String modelId,
    required Future<T> Function(PaidGenerationAttempt attempt) request,
    OpenRouterService? service,
    bool free = false,
    GenerationAdmissionReservation? parent,
  }) async {
    parents.add(parent);
    this.free.add(free);
    if (refuse) throw const BudgetExceededException('refused');
    inside = true;
    try {
      return await request(PaidGenerationAttempt());
    } finally {
      inside = false;
    }
  }
}

class _SharedVoiceService extends Fake implements AudioTranscriptionService {
  @override
  Future<String?> transcribeAudio(
    Uint8List bytes,
    String format, {
    AiTransferConsentOperation? transferOperation,
    GenerationAdmissionReservation? parentAdmission,
    String? language,
    CancelToken? cancelToken,
    void Function()? checkCurrent,
    bool Function()? ownerIsCurrent,
  }) async => 'One shared service.';
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    registerFallbackValue(const ChatMessage(role: 'user', content: ''));
    registerFallbackValue(<ChatMessage>[]);
  });

  testWidgets('chat transcription calls the shared voice service', (
    tester,
  ) async {
    final service = MockOpenRouterService();
    _stubTranscriptionStream(
      service,
      const StreamingChunk(
        content: 'Old separate chat stack.',
        finishReason: 'stop',
      ),
    );
    final harness = await _pumpHarness(
      tester,
      service,
      shared: _SharedVoiceService(),
    );
    expect(
      await harness.encoder.transcribeAudio(voiceWav(), 'wav'),
      'One shared service.',
    );
  });

  testWidgets('silent audio cannot produce an invented transcript', (
    tester,
  ) async {
    final service = MockOpenRouterService();
    _stubTranscriptionStream(
      service,
      const StreamingChunk(
        content: 'The quick brown fox jumps over the lazy dog.',
        finishReason: 'stop',
      ),
    );
    final harness = await _pumpHarness(tester, service);
    final result = await harness.encoder.transcribeAudio(
      voiceWav(milliseconds: 5000, amplitude: 0),
      'wav',
    );
    expect(result, isNull);
    expect(harness.recorder.parents, isEmpty);
    expect(harness.sentInside, isEmpty);
  });

  testWidgets('imported audio can skip the recorder-only energy check', (
    tester,
  ) async {
    final service = MockOpenRouterService();
    _stubTranscriptionStream(
      service,
      const StreamingChunk(content: 'Imported audio.', finishReason: 'stop'),
    );
    final harness = await _pumpHarness(tester, service);
    expect(
      await harness.encoder.transcribeAudio(
        voiceWav(amplitude: 0),
        'wav',
        validateRecordedSpeech: false,
      ),
      'Imported audio.',
    );
    expect(harness.sentInside, [isTrue]);
  });

  testWidgets('a helper result is rejected when its audio has no energy', (
    tester,
  ) async {
    final service = MockOpenRouterService();
    _stubTranscriptionStream(
      service,
      const StreamingChunk(
        content: 'The quick brown fox jumps over the lazy dog.',
        finishReason: 'stop',
      ),
    );
    final harness = await _pumpHarness(tester, service);
    final audio = voiceWav();
    _onTranscriptionRequest = () {
      harness.sentInside.add(harness.recorder.inside);
      // Model an audio buffer invalidated while the asynchronous helper runs.
      audio.fillRange(44, audio.length, 0);
    };
    expect(await harness.encoder.transcribeAudio(audio, 'wav'), isNull);
    expect(harness.sentInside, [isTrue]);
  });

  testWidgets('transcribeAudio sends strict model-agnostic request settings', (
    tester,
  ) async {
    final mockOpenRouter = MockOpenRouterService();
    _stubTranscriptionStream(
      mockOpenRouter,
      const StreamingChunk(content: 'hello world', finishReason: 'stop'),
    );

    final harness = await _pumpHarness(tester, mockOpenRouter);
    final send = GenerationAdmissionReservation(
      identity: const LocalDataIdentity.guest(),
      reservationId: 'voice-send',
      release: () {},
    );
    final result = await harness.encoder.transcribeAudio(
      voiceWav(),
      'wav',
      parentAdmission: send,
    );

    expect(result, 'hello world');
    // Sent only inside the paid boundary, as a helper of the voice send.
    expect(harness.recorder.parents.single, same(send));
    expect(harness.recorder.free.single, isFalse);
    expect(harness.sentInside, [isTrue]);

    final captured = _verifyTranscriptionCall(mockOpenRouter);
    expect(captured.modelId, 'openai/o3-mini');
    expect(captured.temperature, 0.0);
    expect(captured.maxTokens, 4096);
    expect(captured.reasoningEffort, 'minimal');
    expect(captured.messages, hasLength(1));
    expect(
      captured.messages.single.content,
      contains('strict speech-to-text engine'),
    );
    expect(captured.messages.single.audioFiles.single.format, 'wav');
  });

  testWidgets('a budget refusal sends no audio and yields no transcript', (
    tester,
  ) async {
    final mockOpenRouter = MockOpenRouterService();
    _stubTranscriptionStream(
      mockOpenRouter,
      const StreamingChunk(content: 'hello world', finishReason: 'stop'),
    );

    final harness = await _pumpHarness(tester, mockOpenRouter);
    harness.recorder.refuse = true;
    final result = await harness.encoder.transcribeAudio(voiceWav(), 'wav');

    expect(result, isNull);
    expect(harness.recorder.parents, hasLength(1));
    expect(harness.sentInside, isEmpty);
  });

  testWidgets('transcribeAudio rejects token-limited partial transcripts', (
    tester,
  ) async {
    final mockOpenRouter = MockOpenRouterService();
    _stubTranscriptionStream(
      mockOpenRouter,
      const StreamingChunk(
        content: 'partial transcript',
        finishReason: 'length',
      ),
    );

    final harness = await _pumpHarness(tester, mockOpenRouter);
    final result = await harness.encoder.transcribeAudio(voiceWav(), 'wav');

    expect(result, isNull);
  });
}

Future<_Harness> _pumpHarness(
  WidgetTester tester,
  MockOpenRouterService mockOpenRouter, {
  AudioTranscriptionService? shared,
}) async {
  SharedPreferences.setMockInitialValues({
    'helper_transcription_enabled': true,
    'helper_transcription_model_key': 'openRouter:openai/o3-mini',
  });

  late AttachmentEncoder encoder;
  late ProviderContainer container;
  final recorder = _BoundaryRecorder();
  final sentInside = <bool>[];
  when(() => mockOpenRouter.isFreeTier).thenReturn(false);

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        if (shared != null)
          audioTranscriptionServiceProvider.overrideWith(
            (ref, identity) => shared,
          ),
        asyncOpenRouterServiceProvider.overrideWith(
          (_) async => mockOpenRouter,
        ),
        allModelsProvider.overrideWithValue([_reasoningAudioModel]),
        zdrEnabledProvider.overrideWithValue(false),
        generationCostRecorderProvider.overrideWithValue(recorder),
      ],
      child: Consumer(
        builder: (context, ref, _) {
          container = ProviderScope.containerOf(context, listen: false);
          encoder = AttachmentEncoder(ref: ref, container: container);
          return const SizedBox.shrink();
        },
      ),
    ),
  );
  await tester.pump();
  await container.read(helperModelSettingsProvider.notifier).waitForLoad();

  _onTranscriptionRequest = () => sentInside.add(recorder.inside);
  return _Harness(encoder, recorder, sentInside);
}

void Function()? _onTranscriptionRequest;

void _stubTranscriptionStream(
  MockOpenRouterService mockOpenRouter,
  StreamingChunk chunk,
) {
  when(
    () => mockOpenRouter.streamMessage(
      transferPurpose: AiTransferPurpose.transcription,
      transferOperation: any(named: 'transferOperation'),
      requestIsCurrent: any(named: 'requestIsCurrent'),
      cancelToken: any(named: 'cancelToken'),
      modelId: any(named: 'modelId'),
      messages: any(named: 'messages'),
      temperature: any(named: 'temperature'),
      maxTokens: any(named: 'maxTokens'),
      reasoningEffort: any(named: 'reasoningEffort'),
      topP: any(named: 'topP'),
      topK: any(named: 'topK'),
      minP: any(named: 'minP'),
      topA: any(named: 'topA'),
      frequencyPenalty: any(named: 'frequencyPenalty'),
      presencePenalty: any(named: 'presencePenalty'),
      repetitionPenalty: any(named: 'repetitionPenalty'),
      seed: any(named: 'seed'),
      stopSequences: any(named: 'stopSequences'),
      supportsImageGeneration: any(named: 'supportsImageGeneration'),
      zdrEnabled: any(named: 'zdrEnabled'),
      webSearchEnabled: any(named: 'webSearchEnabled'),
      webSearchSettings: any(named: 'webSearchSettings'),
      tools: any(named: 'tools'),
    ),
  ).thenAnswer((invocation) {
    final current =
        invocation.namedArguments[#requestIsCurrent] as bool Function()?;
    expect(current, isNotNull);
    expect(current!(), isTrue);
    _onTranscriptionRequest?.call();
    return Stream<StreamingChunk>.fromIterable([chunk]);
  });
}

_CapturedTranscriptionCall _verifyTranscriptionCall(
  MockOpenRouterService mockOpenRouter,
) {
  final captured = verify(
    () => mockOpenRouter.streamMessage(
      transferPurpose: AiTransferPurpose.transcription,
      transferOperation: any(named: 'transferOperation'),
      requestIsCurrent: any(named: 'requestIsCurrent'),
      cancelToken: any(named: 'cancelToken'),
      modelId: captureAny(named: 'modelId'),
      messages: captureAny(named: 'messages'),
      temperature: captureAny(named: 'temperature'),
      maxTokens: captureAny(named: 'maxTokens'),
      reasoningEffort: captureAny(named: 'reasoningEffort'),
      topP: any(named: 'topP'),
      topK: any(named: 'topK'),
      minP: any(named: 'minP'),
      topA: any(named: 'topA'),
      frequencyPenalty: any(named: 'frequencyPenalty'),
      presencePenalty: any(named: 'presencePenalty'),
      repetitionPenalty: any(named: 'repetitionPenalty'),
      seed: any(named: 'seed'),
      stopSequences: any(named: 'stopSequences'),
      supportsImageGeneration: any(named: 'supportsImageGeneration'),
      zdrEnabled: any(named: 'zdrEnabled'),
      webSearchEnabled: any(named: 'webSearchEnabled'),
      webSearchSettings: any(named: 'webSearchSettings'),
      tools: any(named: 'tools'),
    ),
  ).captured;

  return _CapturedTranscriptionCall(
    modelId: captured[0] as String,
    messages: captured[1] as List<ChatMessage>,
    temperature: captured[2] as double,
    maxTokens: captured[3] as int,
    reasoningEffort: captured[4] as String?,
  );
}

const _reasoningAudioModel = UnifiedModel(
  id: 'openai/o3-mini',
  name: 'o3-mini',
  provider: ApiProviderType.openRouter,
  supportsReasoning: true,
  supportsAudio: true,
);

class _Harness {
  final AttachmentEncoder encoder;
  final _BoundaryRecorder recorder;
  final List<bool> sentInside;

  const _Harness(this.encoder, this.recorder, this.sentInside);
}

class _CapturedTranscriptionCall {
  final String modelId;
  final List<ChatMessage> messages;
  final double temperature;
  final int maxTokens;
  final String? reasoningEffort;

  const _CapturedTranscriptionCall({
    required this.modelId,
    required this.messages,
    required this.temperature,
    required this.maxTokens,
    required this.reasoningEffort,
  });
}
