// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/chat/title_generation_service.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/icon_classifier/conversation_icon_classifier.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/icon_classifier_asset.dart';
import '../../../helpers/silent_error_log_capture.dart';
import 'package:unboundchat/services/cost/generation_cost_recorder.dart';
import 'package:unboundchat/services/free_tier/free_tier_service.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';

class _MockDio extends Mock implements Dio {
  @override
  HttpClientAdapter httpClientAdapter = Dio().httpClientAdapter;

  @override
  BaseOptions options = BaseOptions();

  @override
  Interceptors get interceptors => Interceptors();
}

class _MockGenerationCostRecorder extends Mock
    implements GenerationCostRecorder {}

class _UnreadableFile extends Fake implements File {
  @override
  Future<bool> exists() async => true;

  @override
  Future<Uint8List> readAsBytes() async =>
      throw const FileSystemException('private-canary');

  @override
  Stream<Uint8List> openRead([int? start, int? end]) =>
      Stream.error(const FileSystemException('private-canary'));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final logs = SilentErrorLogCapture();
  setUp(logs.install);
  tearDown(logs.clear);
  // Naming on the free tier exists only in the cloud/store build; P7 made an
  // absent build profile local BYOK.
  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        DeploymentFixtures.production,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  setUpAll(() {
    registerFallbackValue(Options());
    registerFallbackValue(const GenerationCostMetadata());
  });

  Future<
    ({
      TitleGenerationResult? result,
      Map<String, dynamic> requestData,
      Options requestOptions,
      bool sentInsidePaidBoundary,
    })
  >
  generateTitle({
    required bool freeTier,
    String response = 'ICON: chats\nHUE: navy\nTITLE: Generated title',
    ConversationIconClassifier? classifier,
    String? audioPath,
    Future<void>? cancellationSignal,
    Future<ResponseBody> Function(CancelToken?)? bodyFactory,
    Future<void> Function(PaidGenerationAttempt)? settle,
  }) async {
    SharedPreferences.setMockInitialValues({
      'helper_chat_naming_enabled': true,
      'helper_chat_naming_model_key':
          'openRouter:configured/title-generation-model',
    });

    final dio = _MockDio();
    final service = freeTier
        ? OpenRouterService.freeTier(deviceId: 'test-device', dio: dio)
        : OpenRouterService(apiKey: 'test-key', dio: dio);
    final recorder = _MockGenerationCostRecorder();
    var insideBoundary = false;
    bool? sentInside;
    // The paid boundary itself is covered by the recorder tests; this
    // fixture only runs the request so its headers can be inspected.
    when(
      () => recorder.runPaid<void>(
        modelId: any(named: 'modelId'),
        service: service,
        free: freeTier,
        request: any(named: 'request'),
      ),
    ).thenAnswer((call) async {
      insideBoundary = true;
      final attempt = PaidGenerationAttempt();
      try {
        await (call.namedArguments[#request]
            as Future<void> Function(PaidGenerationAttempt))(attempt);
      } finally {
        if (settle != null) await settle(attempt);
        insideBoundary = false;
      }
    });

    final event = jsonEncode({
      'choices': [
        {
          'delta': {'content': response},
        },
      ],
    });
    final body = ResponseBody(
      Stream<Uint8List>.value(
        Uint8List.fromList(utf8.encode('data: $event\n\ndata: [DONE]\n\n')),
      ),
      200,
      headers: {
        'content-type': ['text/event-stream'],
      },
    );
    when(
      () => dio.post<ResponseBody>(
        any(),
        data: any(named: 'data'),
        options: any(named: 'options'),
        cancelToken: any(named: 'cancelToken'),
      ),
    ).thenAnswer((call) async {
      sentInside = insideBoundary;
      return Response<ResponseBody>(
        requestOptions: RequestOptions(path: '/chat/completions'),
        data: bodyFactory == null
            ? body
            : await bodyFactory(
                call.namedArguments[#cancelToken] as CancelToken?,
              ),
        statusCode: 200,
      );
    });

    final container = ProviderContainer(
      overrides: [
        if (classifier != null)
          conversationIconClassifierProvider.overrideWithValue(classifier),
        asyncOpenRouterServiceProvider.overrideWith((_) async => service),
        generationCostRecorderProvider.overrideWithValue(recorder),
        zdrEnabledProvider.overrideWithValue(false),
        allModelsProvider.overrideWithValue([
          const UnifiedModel(
            id: 'configured/title-generation-model',
            name: 'Naming model',
            provider: ApiProviderType.openRouter,
            supportsAudio: true,
          ),
        ]),
      ],
    );
    addTearDown(container.dispose);

    final generator = container.read(titleGenerationServiceProvider);
    final result = audioPath == null
        ? await generator.generateTitleAndEmoji(
            'Plan a weekend trip',
            cancellationSignal: cancellationSignal,
          )
        : await generator.generateTitleFromAudio(
            audioPath,
            cancellationSignal: cancellationSignal,
          );
    if (audioPath != null && result == null) {
      return (
        result: result,
        requestData: <String, dynamic>{},
        requestOptions: Options(),
        sentInsidePaidBoundary: false,
      );
    }
    final captured = verify(
      () => dio.post<ResponseBody>(
        any(),
        data: captureAny(named: 'data'),
        options: captureAny(named: 'options'),
        cancelToken: any(named: 'cancelToken'),
      ),
    ).captured;

    return (
      result: result,
      requestData: captured[0] as Map<String, dynamic>,
      requestOptions: captured[1] as Options,
      sentInsidePaidBoundary: sentInside ?? false,
    );
  }

  test(
    'oversized multilingual titles preserve whole graphemes and icon',
    () async {
      const grapheme = '👩🏽‍💻';
      final capture = await generateTitle(
        freeTier: true,
        response: 'ICON: chats\nHUE: rose\nTITLE: ${'界é$grapheme' * 100}',
      );
      expect(capture.result!.title.length, lessThanOrEqualTo(255));
      expect(capture.result!.title, '界é$grapheme' * 25 + '界é');
      expect(capture.result!.emoji, 'phosphor:chats@rose');
      expect(logs.lines.join('\n'), contains('phase=title_length_limited'));
      expect(logs.lines.join('\n'), isNot(contains(grapheme)));
    },
  );

  File recording({int seconds = 30}) {
    final directory = Directory(
      'test/.title_audio_${DateTime.now().microsecondsSinceEpoch}',
    )..createSync();
    addTearDown(() => directory.deleteSync(recursive: true));
    final bytes = Uint8List(44 + seconds * 32000);
    final header = ByteData.sublistView(bytes);
    bytes.setAll(0, ascii.encode('RIFF'));
    header.setUint32(4, bytes.length - 8, Endian.little);
    bytes.setAll(8, ascii.encode('WAVEfmt '));
    header.setUint32(16, 16, Endian.little);
    header.setUint16(20, 1, Endian.little);
    header.setUint16(22, 1, Endian.little);
    header.setUint32(24, 16000, Endian.little);
    header.setUint32(28, 32000, Endian.little);
    header.setUint16(32, 2, Endian.little);
    header.setUint16(34, 16, Endian.little);
    bytes.setAll(36, ascii.encode('data'));
    header.setUint32(40, bytes.length - 44, Endian.little);
    bytes.fillRange(44, bytes.length, 17);
    return File('${directory.path}/recording.wav')..writeAsBytesSync(bytes);
  }

  test(
    'audio naming uploads a valid ten-second WAV and preserves source',
    () async {
      final file = recording();
      final original = file.readAsBytesSync();
      final capture = await generateTitle(
        freeTier: false,
        audioPath: file.path,
      );
      final message =
          (capture.requestData['messages'] as List).firstWhere(
                (message) => message['role'] == 'user',
              )
              as Map;
      final content = message['content'] as List;
      final audio =
          content.firstWhere((part) => part['type'] == 'input_audio') as Map;
      final bytes = base64Decode(
        (audio['input_audio'] as Map)['data'] as String,
      );
      final header = ByteData.sublistView(bytes);
      expect(header.getUint32(4, Endian.little), bytes.length - 8);
      expect(header.getUint32(40, Endian.little), bytes.length - 44);
      expect(bytes.length, 44 + 10 * 32000);
      expect(bytes.sublist(44), everyElement(17));
      expect(bytes.length, lessThanOrEqualTo(500 * 1024));
      expect(file.readAsBytesSync(), original);
    },
  );

  test(
    'audio read errors return null and emit content-free diagnostic',
    () async {
      // The recording passes the existence check, then becomes unreadable.
      final capture = await IOOverrides.runZoned(
        () => generateTitle(freeTier: false, audioPath: 'private-canary.wav'),
        createFile: (_) => _UnreadableFile(),
      );
      expect(capture.result, isNull);
      final output = logs.lines.join('\n');
      expect(output, contains('event=chat.title_generation.failed'));
      expect(output, contains('errorCode=async_read_failed'));
      expect(output, contains('errorRuntimeType=FileSystemException'));
      expect(output, isNot(contains('private-canary')));
    },
  );

  test('invalid and oversized audio preparations log and recover', () async {
    for (final kind in ['incomplete_wav', 'non_pcm', 'oversized_encoded']) {
      final file = recording();
      final bytes = file.readAsBytesSync();
      if (kind == 'incomplete_wav') {
        file.writeAsBytesSync(bytes.sublist(0, 20));
      } else if (kind == 'non_pcm') {
        ByteData.sublistView(bytes).setUint16(20, 3, Endian.little);
        file.writeAsBytesSync(bytes);
      } else {
        bytes.fillRange(0, 12, 0);
        file.writeAsBytesSync(bytes);
      }
      logs.lines.clear();
      final capture = await generateTitle(
        freeTier: false,
        audioPath: file.path,
      );
      expect(capture.result, isNull, reason: kind);
      final output = logs.lines.join('\n');
      expect(output, contains('event=chat.title_generation.failed'));
      expect(output, contains('errorCode=operation_invalid_format'));
      expect(output, contains('errorRuntimeType=FormatException'));
      expect(output, isNot(contains(file.path)));
    }
  });

  for (final audio in [false, true]) {
    test(
      'cancellation joins ${audio ? 'audio' : 'text'} transport and settlement',
      () async {
        final cancel = Completer<void>();
        final started = Completer<CancelToken?>();
        final terminate = Completer<void>();
        final settling = Completer<void>();
        final settled = Completer<void>();
        final stream = StreamController<Uint8List>();
        addTearDown(() async {
          if (!terminate.isCompleted) terminate.complete();
          if (!settled.isCompleted) settled.complete();
          await stream.close();
        });
        var done = false;
        final operation = generateTitle(
          freeTier: false,
          audioPath: audio ? recording().path : null,
          cancellationSignal: cancel.future,
          bodyFactory: (token) async {
            started.complete(token);
            unawaited(
              token?.whenCancel.then((_) async {
                await terminate.future;
                await stream.close();
              }),
            );
            stream.add(
              Uint8List.fromList(
                utf8.encode(
                  'data: {"id":"generation-evidence","choices":[{"delta":{"content":"TITLE: Partial"}}]}\n\n',
                ),
              ),
            );
            return ResponseBody(
              stream.stream,
              200,
              headers: {
                'content-type': ['text/event-stream'],
              },
            );
          },
          settle: (attempt) async {
            expect(attempt.generationId, 'generation-evidence');
            settling.complete();
            await settled.future;
          },
        );
        final checked = expectLater(
          operation.whenComplete(() => done = true),
          throwsA(isA<AiTransferAdmissionException>()),
        );
        try {
          final token = await started.future;
          // A zero-duration turn lets the already-buffered billing evidence drain.
          await Future<void>.delayed(Duration.zero);
          expect(token, isNotNull);
          cancel.complete();
          await Future<void>.delayed(Duration.zero);
          expect(token!.isCancelled, isTrue);
          expect(done, isFalse);
          terminate.complete();
          await settling.future;
          expect(done, isFalse);
          settled.complete();
          await checked;
          expect(logs.lines.join('\n'), contains('phase=admission_cancelled'));
        } finally {
          if (!terminate.isCompleted) terminate.complete();
          if (!settled.isCompleted) settled.complete();
          await stream.close();
        }
      },
    );
  }

  test('free-tier naming pins the model and adds the purpose header', () async {
    final capture = await generateTitle(freeTier: true);

    expect(capture.result?.title, 'Generated title');
    expect(capture.requestData['model'], freeTierNamingModelId);
    expect(capture.requestOptions.headers?['x-free-tier-purpose'], 'naming');
  });

  test(
    'keyed naming keeps the configured model and omits the header',
    () async {
      final capture = await generateTitle(freeTier: false);

      expect(capture.result?.title, 'Generated title');
      expect(capture.requestData['model'], 'configured/title-generation-model');
      expect(capture.sentInsidePaidBoundary, isTrue);
      expect(
        capture.requestOptions.headers ?? const <String, dynamic>{},
        isNot(contains('x-free-tier-purpose')),
      );
    },
  );

  test(
    'native fallback runs only when the naming model has no catalog icon',
    () async {
      var loads = 0;
      final classifier = ConversationIconClassifier(
        loadAsset: () async {
          loads++;
          return testIconAsset();
        },
      );
      for (final response in [
        'ICON: chats\nHUE: rose\nTITLE: Generated title',
        'ICON: calculator\nHUE: green\nTITLE: Generated title',
      ]) {
        final capture = await generateTitle(
          freeTier: true,
          response: response,
          classifier: classifier,
        );
        expect(
          capture.result?.emoji,
          response.contains('calculator')
              ? 'phosphor:calculator@green'
              : 'phosphor:chats@rose',
        );
        expect(loads, 0);
        expect(
          logs.lines.join('\n'),
          isNot(contains('model.icon_classifier_fallback.degraded')),
        );
      }
      for (final response in [
        'TITLE: Generated title',
        'ICON: not-a-catalog-icon\nHUE: navy\nTITLE: Generated title',
        'EMOJI: 🧮\nTITLE: Generated title',
      ]) {
        final capture = await generateTitle(
          freeTier: true,
          response: response,
          classifier: classifier,
        );
        expect(capture.result?.emoji, 'phosphor:briefcase@navy');
      }
      expect(loads, 1);
      final classifierLogs = logs.lines
          .where((line) => line.contains('icon_classifier'))
          .join('\n');
      expect(
        classifierLogs,
        contains('model.icon_classifier_fallback.degraded'),
      );
      expect(classifierLogs, contains('source=native_fallback'));
      expect(classifierLogs, contains('errorRuntimeType='));
      expect(classifierLogs, contains('errorCode=async_read_failed'));
      expect(classifierLogs, isNot(contains('Generated title')));
      expect(classifierLogs, isNot(contains('briefcase')));
      expect(classifierLogs, isNot(contains('calculator')));
    },
  );

  test('native fallback chooses even with low confidence', () async {
    final capture = await generateTitle(
      freeTier: true,
      response: 'TITLE: Hello',
      classifier: ConversationIconClassifier(
        loadAsset: () async => testIconAsset(biasValue: 0),
      ),
    );
    expect(capture.result?.title, 'Hello');
    expect(capture.result?.emoji, startsWith('phosphor:'));
  });
}
