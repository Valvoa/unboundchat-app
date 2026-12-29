// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/identity_pinned_reader.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/models/budget_settings.dart';
import 'package:unboundchat/features/settings/data/providers/budget_provider.dart';
import 'package:unboundchat/services/agent/runtime/tools/audio/audio_transcription_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/generation_cost_recorder.dart';
import 'package:unboundchat/services/helpers/helper_model_notifier.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_store.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';

import '../../../../../../helpers/long_audio.dart';
import '../../../../../../helpers/mock_services.dart';
import '../../../../../../helpers/voice_wav.dart';

class _SelfHosted extends Mock implements SelfHostedService {}

class _Persistence extends Fake implements AiTransferConsentPersistence {}

class _Recorder extends Fake implements GenerationCostRecorder {
  final providers = <ApiProviderType>[];
  final parents = <GenerationAdmissionReservation?>[];
  final attempts = <PaidGenerationAttempt>[];
  @override
  Future<T> runPaid<T>({
    ApiProviderType provider = ApiProviderType.openRouter,
    required String modelId,
    required Future<T> Function(PaidGenerationAttempt attempt) request,
    OpenRouterService? service,
    bool free = false,
    GenerationAdmissionReservation? parent,
  }) async {
    providers.add(provider);
    parents.add(parent);
    final attempt = PaidGenerationAttempt();
    attempts.add(attempt);
    return request(attempt);
  }
}

class _Budget extends BudgetNotifier {
  int reservations = 0;
  bool released = false;
  GenerationAdmissionReservation? parent;
  @override
  BudgetSettings build() => BudgetSettings.defaults;
  @override
  Future<GenerationAdmissionReservation?> reserveGenerationAdmission({
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
  }) async {
    reservations++;
    return parent = GenerationAdmissionReservation(
      identity: identity,
      reservationId: 'whole-file',
      release: () => released = true,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    registerFallbackValue(<ChatMessage>[]);
    registerFallbackValue(<OpenAIChatMessage>[]);
    registerFallbackValue(<GeminiChatMessage>[]);
    registerFallbackValue(<Map<String, dynamic>>[]);
  });

  Future<_Harness> harness({
    List<String>? words,
    String finishReason = 'stop',
    ApiProviderType provider = ApiProviderType.openRouter,
    bool supportsAudio = true,
    bool zdr = false,
    bool refuseTinyMp3 = false,
  }) async {
    SharedPreferences.setMockInitialValues({
      'privacy_zdr_enabled': zdr,
      'helper_transcription_enabled': true,
      'helper_transcription_model_key':
          '${provider.name}:test/any-audio-helper',
    });
    final api = MockOpenRouterService();
    final openAi = MockOpenAIService();
    final google = MockGeminiService();
    final selfHosted = _SelfHosted();
    final recorder = _Recorder();
    final budget = _Budget();
    final requests = <Uint8List>[];
    final tokens = <int?>[];
    final transfers = <AiTransferConsentOperation?>[];
    final consent = AiTransferConsentService(
      identity: const LocalDataIdentity.guest(),
      store: AiTransferConsentStore(_Persistence()),
      identityIsCurrent: () => true,
    )..configure('test');
    final admission = AiTransferClientAdmission(
      service: consent,
      authorityIsCurrent: () async => true,
    );
    when(() => api.consentAdmission).thenReturn(admission);
    when(() => openAi.consentAdmission).thenReturn(admission);
    when(() => google.consentAdmission).thenReturn(admission);
    when(() => selfHosted.consentAdmission).thenReturn(admission);
    final operation = consent.beginOperation();
    final container = ProviderContainer(
      overrides: [
        asyncOpenRouterServiceProvider.overrideWith((_) async => api),
        asyncOpenAIServiceProvider.overrideWith((_) async => openAi),
        asyncGeminiServiceProvider.overrideWith((_) async => google),
        selfHostedServiceProvider('test').overrideWith((_) async => selfHosted),
        allModelsProvider.overrideWithValue([
          UnifiedModel(
            id: 'test/any-audio-helper',
            name: 'Any audio helper',
            provider: provider,
            supportsAudio: supportsAudio,
            supportsZdr: provider == ApiProviderType.openRouter,
          ),
        ]),
        entitlementAccessProvider.overrideWithValue(
          const EntitlementAccessState(
            pro: EntitlementDecision.granted,
            sync: EntitlementDecision.granted,
          ),
        ),
        generationCostRecorderProvider.overrideWithValue(recorder),
        budgetProvider.overrideWith(() => budget),
      ],
    );
    addTearDown(container.dispose);
    final result = _Harness(
      container,
      recorder,
      budget,
      requests,
      tokens,
      transfers,
      operation,
    );
    Stream<StreamingChunk> answer(Invocation invocation) async* {
      final index = requests.length;
      final messages = invocation.namedArguments[#messages] as List;
      final message = messages.single;
      final String encoded;
      if (message is ChatMessage) {
        encoded = message.audioFiles.single.base64Data;
      } else if (message is GeminiChatMessage) {
        encoded = message.files.single.base64Data;
        expect(message.files.single.mimeType, 'audio/wav');
      } else {
        final json = message is OpenAIChatMessage
            ? message.toJson()
            : message as Map;
        final content = json['content'] as List;
        encoded = (content.last as Map)['input_audio']['data'] as String;
      }
      expect(
        invocation.namedArguments[#modelId],
        provider == ApiProviderType.selfHosted
            ? 'any-audio-helper'
            : 'test/any-audio-helper',
      );
      requests.add(base64Decode(encoded));
      tokens.add(invocation.namedArguments[#maxTokens] as int?);
      transfers.add(
        invocation.namedArguments[#transferOperation]
            as AiTransferConsentOperation?,
      );
      expect(
        (invocation.namedArguments[#requestIsCurrent] as bool Function())(),
        isTrue,
      );
      if (result.failAt == index) {
        throw result.failure ?? StateError('controlled refusal');
      }
      yield StreamingChunk(
        content: refuseTinyMp3 && requests.last.length < 160000
            ? 'I cannot transcribe music lyrics.'
            : words == null
            ? 'part ${index + 1}'
            : words[index],
        finishReason: result.lengthAt == index ? 'length' : finishReason,
        generationId: 'generation-$index',
      );
      result.afterPiece?.call(index);
    }

    when(() => api.isFreeTier).thenReturn(false);
    when(
      () => api.streamMessage(
        transferPurpose: AiTransferPurpose.transcription,
        transferOperation: any(named: 'transferOperation'),
        requestIsCurrent: any(named: 'requestIsCurrent'),
        cancelToken: any(named: 'cancelToken'),
        modelId: any(named: 'modelId'),
        messages: any(named: 'messages'),
        temperature: any(named: 'temperature'),
        maxTokens: any(named: 'maxTokens'),
        reasoningEffort: any(named: 'reasoningEffort'),
        zdrEnabled: any(named: 'zdrEnabled'),
      ),
    ).thenAnswer(answer);
    when(
      () => openAi.streamMessage(
        transferPurpose: AiTransferPurpose.transcription,
        transferOperation: any(named: 'transferOperation'),
        requestIsCurrent: any(named: 'requestIsCurrent'),
        cancelToken: any(named: 'cancelToken'),
        modelId: any(named: 'modelId'),
        messages: any(named: 'messages'),
        temperature: any(named: 'temperature'),
        maxTokens: any(named: 'maxTokens'),
        reasoningEffort: any(named: 'reasoningEffort'),
      ),
    ).thenAnswer(answer);
    when(
      () => google.streamMessage(
        transferPurpose: AiTransferPurpose.transcription,
        transferOperation: any(named: 'transferOperation'),
        requestIsCurrent: any(named: 'requestIsCurrent'),
        cancelToken: any(named: 'cancelToken'),
        modelId: any(named: 'modelId'),
        messages: any(named: 'messages'),
        temperature: any(named: 'temperature'),
        maxTokens: any(named: 'maxTokens'),
      ),
    ).thenAnswer(answer);
    when(
      () => selfHosted.streamMessage(
        transferPurpose: AiTransferPurpose.transcription,
        transferOperation: any(named: 'transferOperation'),
        requestIsCurrent: any(named: 'requestIsCurrent'),
        cancelToken: any(named: 'cancelToken'),
        modelId: any(named: 'modelId'),
        messages: any(named: 'messages'),
        temperature: any(named: 'temperature'),
        maxTokens: any(named: 'maxTokens'),
        reasoningEffort: any(named: 'reasoningEffort'),
      ),
    ).thenAnswer(answer);
    await container.read(helperModelSettingsProvider.notifier).waitForLoad();
    return result;
  }

  for (final words in ['12:30 is the appointment time', '12:30', '[12:30]']) {
    test('spoken time remains verbatim: $words', () async {
      final h = await harness(words: [words]);
      expect(await h.transcribe(voiceWav(), 'wav'), words);
    });
  }

  for (final provider in ApiProviderType.values) {
    test('$provider helper routes audio or reports unavailable', () async {
      final h = await harness(provider: provider);
      final text = await h.transcribe(voiceWav(), 'wav');
      if (provider == ApiProviderType.chatGpt) {
        expect(text, isNull);
        expect(h.requests, isEmpty);
        expect(h.recorder.providers, isEmpty);
      } else {
        expect(text, 'part 1');
        expect(h.requests.single, voiceWav());
        expect(h.transfers.single, same(h.operation));
        expect(h.recorder.providers, [provider]);
        expect(h.recorder.parents.single, same(h.parent));
      }
    });
    test(
      '$provider without audio reports unavailable without dispatch',
      () async {
        final h = await harness(provider: provider, supportsAudio: false);
        expect(await h.transcribe(voiceWav(), 'wav'), isNull);
        expect(h.requests, isEmpty);
        expect(h.recorder.providers, isEmpty);
      },
    );
  }

  for (final provider in [
    ApiProviderType.openRouter,
    ApiProviderType.openAi,
    ApiProviderType.google,
    ApiProviderType.selfHosted,
  ]) {
    test('$provider provider deadline stays a timeout', () async {
      final h = (await harness(provider: provider))..failAt = 0;
      h.failure = switch (provider) {
        ApiProviderType.openRouter => OpenRouterException(
          'synthetic deadline',
          code: ApiErrorCode.timeout,
        ),
        ApiProviderType.openAi => OpenAIException(
          'synthetic deadline',
          code: 'timeout',
        ),
        ApiProviderType.google => GeminiException(
          'synthetic deadline',
          code: 'timeout',
        ),
        _ => SelfHostedException('synthetic deadline', code: 'timeout'),
      };
      await expectLater(
        h.transcribe(voiceWav(), 'wav'),
        throwsA(isA<TimeoutException>()),
      );
      expect(h.requests, hasLength(1));
    });
    test('$provider refuses audio without a consent operation', () async {
      final h = await harness(provider: provider);
      await expectLater(
        h.transcribe(voiceWav(), 'wav', useConsent: false),
        throwsA(
          isA<AiTransferAdmissionException>().having(
            (error) => error.reason,
            'reason',
            AiTransferAdmissionFailure.permissionRequired,
          ),
        ),
      );
      expect(h.recorder.parents, isEmpty);
      expect(h.requests, isEmpty);
    });
    test('$provider keeps chunks and per-file paid admission', () async {
      final h = await harness(provider: provider);
      expect(
        await h.transcribe(
          voiceWav(milliseconds: 150000),
          'wav',
          useParent: false,
        ),
        'part 1\npart 2\npart 3',
      );
      expect(h.requests, hasLength(3));
      expect(h.tokens, everyElement(4096));
      expect(h.recorder.providers, everyElement(provider));
      expect(h.recorder.parents, everyElement(same(h.budget.parent)));
      expect(h.budget.released, isTrue);
    });
    test('$provider length finish is failure and empty is no speech', () async {
      final truncated = await harness(
        provider: provider,
        finishReason: 'length',
      );
      expect(await truncated.transcribe(voiceWav(), 'wav'), isNull);
      final silent = await harness(provider: provider, words: ['']);
      await expectLater(
        silent.transcribe(voiceWav(), 'wav'),
        throwsA(isA<AudioNoSpeechException>()),
      );
    });
    test('$provider enforces saved ZDR before paid dispatch', () async {
      final h = await harness(provider: provider, zdr: true);
      if (provider == ApiProviderType.openRouter) {
        expect(await h.transcribe(voiceWav(), 'wav'), 'part 1');
      } else {
        await expectLater(
          h.transcribe(voiceWav(), 'wav'),
          throwsA(
            isA<AiTransferAdmissionException>().having(
              (error) => error.reason,
              'reason',
              AiTransferAdmissionFailure.retentionUnavailable,
            ),
          ),
        );
        expect(h.recorder.parents, isEmpty);
        expect(h.requests, isEmpty);
      }
    });
  }

  for (final format in ['wav', 'mp3']) {
    test('five-minute $format calls the helper five times in order', () async {
      final h = await harness();
      final bytes = format == 'wav'
          ? voiceWav(milliseconds: 300000)
          : fiveMinuteMp3();
      if (format == 'wav') {
        final samples = ByteData.sublistView(bytes);
        for (var minute = 0; minute < 5; minute++) {
          samples.setInt16(
            44 + minute * 1920000,
            (minute + 1) * 1000,
            Endian.little,
          );
        }
      }
      final text = await h.transcribe(bytes, format);
      expect(text, 'part 1\npart 2\npart 3\npart 4\npart 5');
      expect(h.requests, hasLength(5));
      expect(
        h.requests.map(
          (piece) => format == 'wav'
              ? ByteData.sublistView(piece).getInt16(44, Endian.little) ~/ 1000
              : piece.last,
        ),
        [1, 2, 3, 4, 5],
      );
      expect(h.tokens, everyElement(4096));
      expect(h.transfers, everyElement(same(h.operation)));
      expect(h.recorder.parents, everyElement(same(h.parent)));
      expect(h.recorder.attempts.map((attempt) => attempt.generationId), [
        'generation-0',
        'generation-1',
        'generation-2',
        'generation-3',
        'generation-4',
      ]);
      expect(h.requests.first, isNot(same(bytes)));
    });
  }
  for (final seconds in [90, 150, 600]) {
    test(
      '$seconds second M4A is one request with a scaled output budget',
      () async {
        final h = await harness();
        final bytes = timedM4a(seconds);
        expect(await h.transcribe(bytes, 'mp4'), 'part 1');
        expect(h.requests.single, bytes);
        expect(
          h.tokens.single,
          seconds == 90
              ? 4096
              : seconds == 150
              ? 8192
              : 16384,
        );
      },
    );
  }
  test(
    'T8 two-minute MP3 never asks the helper about an isolated tiny tail',
    () async {
      final h = await harness(refuseTinyMp3: true);
      final audio = Uint8List.sublistView(
        fiveMinuteMp3(id3: false),
        0,
        5001 * 384,
      );
      expect(await h.transcribe(audio, 'mp3'), 'part 1\npart 2\npart 3');
      expect(h.requests, hasLength(3));
      expect(h.requests.expand((piece) => piece).toList(), audio);
    },
  );

  test('M4A length finish rejects the whole transcript', () async {
    final h = await harness(finishReason: 'length');
    expect(await h.transcribe(timedM4a(90), 'mp4'), isNull);
    expect(h.requests, hasLength(1));
  });
  test('cancellation between pieces stops further requests', () async {
    final h = await harness();
    final token = CancelToken();
    h.afterPiece = (_) => token.cancel('test');
    await expectLater(
      h.transcribe(voiceWav(milliseconds: 300000), 'wav', token: token),
      throwsA(isA<DioException>()),
    );
    expect(h.requests, hasLength(1));
  });
  test('owner changes between pieces stop further requests', () async {
    final h = await harness();
    var current = true;
    h.afterPiece = (_) => current = false;
    await expectLater(
      h.transcribe(
        voiceWav(milliseconds: 300000),
        'wav',
        check: () {
          if (!current) throw StateError('owner changed');
        },
      ),
      throwsStateError,
    );
    expect(h.requests, hasLength(1));
  });
  test('one failed piece discards every earlier transcript', () async {
    final h = (await harness())..failAt = 2;
    await expectLater(
      h.transcribe(voiceWav(milliseconds: 300000), 'wav'),
      throwsStateError,
    );
    expect(h.requests, hasLength(3));
    expect(h.recorder.attempts, hasLength(3));
  });
  test('a cut-off second piece discards the first transcript too', () async {
    final h = (await harness())..lengthAt = 1;
    expect(await h.transcribe(voiceWav(milliseconds: 300000), 'wav'), isNull);
    expect(h.requests, hasLength(2));
  });
  test(
    'a provider timeout stays a timeout and stops the remaining pieces',
    () async {
      final h = (await harness())
        ..failAt = 1
        ..failure = OpenRouterException(
          'controlled timeout',
          code: ApiErrorCode.timeout,
        );
      await expectLater(
        h.transcribe(voiceWav(milliseconds: 300000), 'wav'),
        throwsA(isA<TimeoutException>()),
      );
      expect(h.requests, hasLength(2));
    },
  );
  test('deadline cancellation from a piece stays a timeout', () async {
    final h = (await harness())
      ..failAt = 1
      ..failure = DioException.requestCancelled(
        requestOptions: RequestOptions(path: '/fixture'),
        reason: 'audio_timeout',
      );
    await expectLater(
      h.transcribe(voiceWav(milliseconds: 300000), 'wav'),
      throwsA(isA<TimeoutException>()),
    );
    expect(h.requests, hasLength(2));
  });
  test('empty pieces keep speech from the other pieces', () async {
    final h = await harness(
      words: ['', 'hello', 'No speech detected', 'world', ''],
    );
    expect(
      await h.transcribe(voiceWav(milliseconds: 300000), 'wav'),
      'hello\nworld',
    );
    expect(h.requests, hasLength(5));
  });
  test('a file with every piece empty is no speech', () async {
    final h = await harness(words: ['', 'No speech detected', '', '', '']);
    await expectLater(
      h.transcribe(voiceWav(milliseconds: 300000), 'wav'),
      throwsA(isA<AudioNoSpeechException>()),
    );
    expect(h.requests, hasLength(5));
  });
  test('a file without a caller parent reserves one and releases it', () async {
    final h = await harness();
    expect(
      await h.transcribe(
        voiceWav(milliseconds: 300000),
        'wav',
        useParent: false,
      ),
      isNotNull,
    );
    expect(h.budget.reservations, 1);
    expect(h.recorder.parents, everyElement(same(h.budget.parent)));
    expect(h.budget.released, isTrue);
  });
}

class _Harness {
  _Harness(
    this.container,
    this.recorder,
    this.budget,
    this.requests,
    this.tokens,
    this.transfers,
    this.operation,
  );
  final ProviderContainer container;
  final _Recorder recorder;
  final _Budget budget;
  final List<Uint8List> requests;
  final List<int?> tokens;
  final List<AiTransferConsentOperation?> transfers;
  final AiTransferConsentOperation operation;
  final parent = GenerationAdmissionReservation(
    identity: const LocalDataIdentity.guest(),
    reservationId: 'caller-parent',
    release: () {},
  );
  void Function(int)? afterPiece;
  int? failAt;
  int? lengthAt;
  Object? failure;
  Future<String?> transcribe(
    Uint8List bytes,
    String format, {
    CancelToken? token,
    void Function()? check,
    bool useParent = true,
    bool useConsent = true,
  }) =>
      AudioTranscriptionService(
        container.read(
          identityPinnedReaderProvider(const LocalDataIdentity.guest()),
        ),
      ).transcribeAudio(
        bytes,
        format,
        transferOperation: useConsent ? operation : null,
        parentAdmission: useParent ? parent : null,
        cancelToken: token,
        checkCurrent: check,
      );
}
