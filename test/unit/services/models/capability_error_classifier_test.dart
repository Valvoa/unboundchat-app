// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/domain/model_capability.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/services/models/capability_error_classifier.dart';
import '../../../helpers/service_failure_logs.dart';
import 'package:unboundchat/services/logging/log_events.dart';

const _v = ModelCapability.vision;
const _a = ModelCapability.audio;
const _f = ModelCapability.files;
const _t = ModelCapability.tools;

/// Answers every request with [statusCode] and a JSON error [message].
final class _ErrorAdapter implements HttpClientAdapter {
  _ErrorAdapter(this.statusCode, this.message);

  final int statusCode;
  final String message;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final body = jsonEncode({
      'error': {'message': message},
    });
    return ResponseBody(
      Stream.value(Uint8List.fromList(utf8.encode(body))),
      statusCode,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

Set<ModelCapability> _classify(
  String body, {
  int statusCode = 400,
  Set<ModelCapability> requested = const {_v, _a, _f, _t},
}) => CapabilityErrorClassifier.classify(
  statusCode: statusCode,
  body: body,
  requested: requested,
);

void main() {
  test(
    'error body stream failures log and retain the received prefix',
    () async {
      final failureLogs = captureServiceFailureLogs();
      final error = StateError('private-failure-content');
      final response = Response<dynamic>(
        requestOptions: RequestOptions(path: '/fixture'),
        data: ResponseBody(Stream<Uint8List>.error(error), 400),
      );
      expect(
        await readBoundedErrorBody(
          response,
          onFailure: LogEvents.modelCapabilityStreamDegraded,
        ),
        isEmpty,
      );
      expectServiceFailureLog(
        failureLogs,
        event: 'model.capability_stream.degraded',
        source: 'capability_error_classifier',
      );
    },
  );

  group('CapabilityErrorClassifier', () {
    test('recognises real provider capability rejections', () {
      expect(
        _classify(
          'Audio input modality is not enabled for models/gemma-3-27b-it',
        ),
        {_a},
      );
      expect(
        _classify(
          'Image input modality is not enabled for models/gemma-3-1b-it',
        ),
        {_v},
      );
      expect(
        _classify(
          'Invalid content type. image_url is only supported by certain '
          'models.',
        ),
        {_v},
      );
      expect(
        _classify(
          "Invalid value: 'input_audio'. Supported values are: 'text', "
          "'image_url', and 'file'.",
        ),
        {_a},
      );
      expect(
        _classify(
          'registry.ollama.ai/library/llama2:latest does not support '
          'tools',
        ),
        {_t},
      );
      expect(
        _classify(
          'image input is not supported - hint: if this is unexpected, you '
          'may need to provide the mmproj',
          statusCode: 500,
        ),
        {_v},
      );
      expect(_classify('This model does not support PDF input'), {_f});
    });

    test('only blames inputs the request carried', () {
      expect(
        _classify(
          'Audio input modality is not enabled for models/gemma-3-27b-it',
          requested: {_v},
        ),
        isEmpty,
      );
    });

    test('ignores payload complaints and non-request errors', () {
      expect(_classify('Image format not supported: image/heic'), isEmpty);
      expect(_classify('You uploaded an unsupported image.'), isEmpty);
      expect(_classify('The PDF exceeds the page limit'), isEmpty);
      expect(_classify('Request contains an invalid argument.'), isEmpty);
      expect(
        _classify('The model is overloaded. Please try again later.'),
        isEmpty,
      );
      expect(
        _classify(
          'Image input modality is not enabled for models/x',
          statusCode: 503,
        ),
        isEmpty,
      );
      expect(
        _classify('Image input modality is not enabled', statusCode: 401),
        isEmpty,
      );
    });
  });

  group('requested capabilities', () {
    test('reads OpenAI-compatible content parts and tools', () {
      expect(
        requestedCapabilitiesFromChatMessages([
          {'role': 'user', 'content': 'text only'},
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'hi'},
              {'type': 'image_url'},
              {'type': 'input_audio'},
              {'type': 'file'},
            ],
          },
        ], tools: true),
        {_v, _a, _f, _t},
      );
      expect(
        requestedCapabilitiesFromChatMessages([
          {'role': 'user', 'content': 'text only'},
        ]),
        isEmpty,
      );
    });

    test('reads inline media by MIME type', () {
      expect(
        requestedCapabilitiesFromMimeTypes([
          'image/png',
          'audio/wav',
          'application/pdf',
        ]),
        {_v, _a, _f},
      );
    });
  });

  test('capability model keys match UnifiedModel.uniqueKey', () {
    const openAi = UnifiedModel(
      id: 'gpt-4o',
      name: 'GPT-4o',
      provider: ApiProviderType.openAi,
    );
    const google = UnifiedModel(
      id: 'gemini-3.8-flash',
      name: 'Gemini',
      provider: ApiProviderType.google,
    );
    const selfHosted = UnifiedModel(
      id: 'endpoint-1/llama3.1:8b',
      name: 'Llama',
      provider: ApiProviderType.selfHosted,
    );
    expect(capabilityModelKey('openAi', 'gpt-4o'), openAi.uniqueKey);
    expect(capabilityModelKey('google', 'gemini-3.8-flash'), google.uniqueKey);
    expect(
      capabilityModelKey('selfHosted', 'endpoint-1/llama3.1:8b'),
      selfHosted.uniqueKey,
    );
  });

  group('service hooks', () {
    late CapabilityRejectionReporter reporter;
    late List<CapabilityRejection> rejections;
    late StreamSubscription<CapabilityRejection> subscription;

    setUp(() {
      reporter = CapabilityRejectionReporter();
      rejections = [];
      subscription = reporter.rejections.listen(rejections.add);
    });

    tearDown(() async {
      await subscription.cancel();
      await reporter.close();
    });

    test('OpenAI reports a rejected image input for the model', () async {
      final service = OpenAIService(
        apiKey: 'test-key',
        dio: Dio()
          ..httpClientAdapter = _ErrorAdapter(
            400,
            'Invalid content type. image_url is only supported by certain '
            'models.',
          ),
        capabilityRejections: reporter,
      );

      await expectLater(
        service
            .streamMessage(
              modelId: 'gpt-3.5-turbo',
              messages: const [
                OpenAIChatMessage(
                  role: 'user',
                  content: [
                    {'type': 'text', 'text': 'describe'},
                    {
                      'type': 'image_url',
                      'image_url': {'url': 'data:image/png;base64,AA=='},
                    },
                  ],
                ),
              ],
            )
            .drain<void>(),
        throwsA(isA<OpenAIException>()),
      );
      await pumpEventQueue();

      expect(rejections, hasLength(1));
      expect(rejections.single.modelKey, 'openAi:gpt-3.5-turbo');
      expect(rejections.single.capability, _v);
    });

    test(
      'the streamed error body stays readable after classification',
      () async {
        const body =
            '{"error":{"message":"Audio input modality is not enabled"}}';
        final response = Response<dynamic>(
          requestOptions: RequestOptions(path: '/x'),
          statusCode: 400,
          data: ResponseBody(
            Stream.value(Uint8List.fromList(utf8.encode(body))),
            400,
          ),
        );
        final error = DioException.badResponse(
          statusCode: 400,
          requestOptions: response.requestOptions,
          response: response,
        );

        final rejected = await reporter.reportDioFailure(
          error,
          modelKey: 'google:gemma-3-27b-it',
          requested: {_a},
        );

        expect(rejected, {_a});
        final restored = error.response!.data as ResponseBody;
        expect(await utf8.decodeStream(restored.stream), body);
      },
    );

    test('an error streamed as data is classified the same way', () {
      final rejected = reporter.reportErrorBody(
        statusCode: 400,
        body: '{"code":400,"message":"Audio input modality is not enabled"}',
        modelKey: 'google:gemma-3-27b-it',
        requested: {_a, _v},
      );
      expect(rejected, {_a});
    });

    test('OpenAI does not report an unrelated 400', () async {
      final service = OpenAIService(
        apiKey: 'test-key',
        dio: Dio()
          ..httpClientAdapter = _ErrorAdapter(400, 'Invalid temperature.'),
        capabilityRejections: reporter,
      );

      await expectLater(
        service
            .streamMessage(
              modelId: 'gpt-4o',
              messages: const [
                OpenAIChatMessage(
                  role: 'user',
                  content: [
                    {'type': 'image_url'},
                  ],
                ),
              ],
            )
            .drain<void>(),
        throwsA(isA<OpenAIException>()),
      );
      await pumpEventQueue();

      expect(rejections, isEmpty);
    });

    test('self-hosted reports rejected tools per endpoint model', () async {
      final service = SelfHostedService(
        baseUrl: 'https://llm.invalid/v1',
        endpointId: 'endpoint-1',
        dio: Dio()
          ..httpClientAdapter = _ErrorAdapter(
            400,
            'registry.ollama.ai/library/llama2:latest does not support tools',
          ),
        capabilityRejections: reporter,
      );

      await expectLater(
        service
            .streamMessage(
              modelId: 'llama2:latest',
              messages: const [
                {'role': 'user', 'content': 'hello'},
              ],
              tools: const [
                {'type': 'function'},
              ],
            )
            .drain<void>(),
        throwsA(isA<SelfHostedException>()),
      );
      await pumpEventQueue();

      expect(rejections, hasLength(1));
      expect(rejections.single.modelKey, 'selfHosted:endpoint-1/llama2:latest');
      expect(rejections.single.capability, _t);
    });
  });
}
