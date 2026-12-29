// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/agent/runtime/loop/model_call_runner.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_request_builder.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_response_decoder.dart';
import 'package:unboundchat/services/api/openrouter/sse_parser.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';

class _MockDio extends Mock implements Dio {
  @override
  HttpClientAdapter httpClientAdapter = Dio().httpClientAdapter;

  @override
  BaseOptions options = BaseOptions();

  @override
  Interceptors get interceptors => Interceptors();
}

/// A PNG-shaped data URL whose base64 body has [length] characters.
String _dataUrl(int length) => 'data:image/png;base64,${'A' * length}';

/// The OpenRouter `/models` entry of an image-output Gemini model.
Map<String, dynamic> _catalogEntry(
  String id, {
  Map<String, dynamic>? architecture,
}) => {
  'id': id,
  'name': id,
  'top_provider': <String, dynamic>{},
  'architecture': ?architecture,
};

void main() {
  setUpAll(() {
    registerFallbackValue(Options());
    registerFallbackValue(<String, dynamic>{});
  });

  group('image-output capability comes from output_modalities', () {
    test('Nano Banana 2 is an image model by its declared outputs', () {
      // The 1.5.156 catalog entry: its ID matches no image-model pattern.
      final model = OpenRouterModel.fromJson(
        _catalogEntry(
          'google/gemini-3.1-flash-image',
          architecture: {
            'modality': 'text+image->text+image',
            'input_modalities': ['image', 'text'],
            'output_modalities': ['image', 'text'],
          },
        ),
      );

      expect(model.supportsImageGeneration, isTrue);
    });

    test('the OpenRouter auto router stays a general chat model', () {
      // The live catalog lists `openrouter/auto` with image output because
      // some routed model can produce it; routing it to image generation
      // would take Auto users out of normal and agent chat.
      for (final id in ['openrouter/auto', 'openrouter/auto-beta']) {
        final model = OpenRouterModel.fromJson(
          _catalogEntry(
            id,
            architecture: {
              'modality': 'text+image+file+audio+video->text+image',
              'input_modalities': ['text', 'image', 'file', 'audio', 'video'],
              'output_modalities': ['text', 'image'],
            },
          ),
        );

        expect(model.supportsImageGeneration, isFalse, reason: id);
      }
    });

    test('a text-output model is never an image model', () {
      final model = OpenRouterModel.fromJson(
        _catalogEntry(
          'openai/gpt-6.1-sol',
          architecture: {
            'modality': 'text+image->text',
            'input_modalities': ['text', 'image'],
            'output_modalities': ['text'],
          },
        ),
      );

      expect(model.supportsImageGeneration, isFalse);
      expect(model.supportsVision, isTrue);
    });

    test('declared outputs beat a matching ID pattern', () {
      final model = OpenRouterModel.fromJson(
        _catalogEntry(
          'vendor/flux-prompt-writer',
          architecture: {
            'modality': 'text->text',
            'output_modalities': ['text'],
          },
        ),
      );

      expect(model.supportsImageGeneration, isFalse);
    });

    test('the output side of modality decides without output_modalities', () {
      expect(
        OpenRouterModel.fromJson(
          _catalogEntry(
            'vendor/painter',
            architecture: {'modality': 'text->image'},
          ),
        ).supportsImageGeneration,
        isTrue,
      );
      expect(
        OpenRouterModel.fromJson(
          _catalogEntry(
            'vendor/reader',
            architecture: {'modality': 'text+image->text'},
          ),
        ).supportsImageGeneration,
        isFalse,
      );
    });
  });

  group('image request shape', () {
    test('modalities are sent only for image-output models', () {
      const messages = [ChatMessage(role: 'user', content: 'a lighthouse')];

      final image = buildStreamRequest(
        modelId: 'google/gemini-3.1-flash-image',
        messages: messages,
        supportsImageGeneration: true,
      );
      final text = buildStreamRequest(
        modelId: 'openai/gpt-6.1-sol',
        messages: messages,
      );

      expect(image['modalities'], unorderedEquals(['image', 'text']));
      expect(text, isNot(contains('modalities')));
    });
  });

  group('image response parsing', () {
    test('a whole response reads choices[].message.images data URLs', () {
      final url = _dataUrl(64);
      final chunk = OpenRouterResponseDecoder(supportsImageGeneration: true)
          .decode({
            'id': 'gen-1',
            'choices': [
              {
                'message': {
                  'role': 'assistant',
                  'content': 'Here is your lighthouse.',
                  'images': [
                    {
                      'type': 'image_url',
                      'image_url': {'url': url},
                    },
                  ],
                },
                'finish_reason': 'stop',
              },
            ],
          });

      expect(chunk?.content, 'Here is your lighthouse.');
      expect(chunk?.imageUrls, [url]);
    });

    test('a streamed delta reads images and image_url content parts', () {
      final first = _dataUrl(16);
      final second = _dataUrl(32);
      final chunk = OpenRouterResponseDecoder(supportsImageGeneration: true)
          .decode({
            'choices': [
              {
                'delta': {
                  'content': [
                    {'type': 'text', 'text': 'Two takes.'},
                    {
                      'type': 'image_url',
                      'image_url': {'url': first},
                    },
                  ],
                  'images': [
                    {
                      'type': 'image_url',
                      'image_url': {'url': second},
                    },
                  ],
                },
              },
            ],
          });

      expect(chunk?.content, 'Two takes.');
      expect(chunk?.imageUrls, [first, second]);
    });

    test('openRouterImageUrls ignores parts without a URL', () {
      expect(
        openRouterImageUrls({
          'images': [
            {'type': 'image_url'},
            {
              'image_url': {'url': ''},
            },
            'not an image',
          ],
        }),
        isEmpty,
      );
    });
  });

  group('streamed image events', () {
    late _MockDio dio;
    late OpenRouterService service;

    setUp(() {
      dio = _MockDio();
      service = OpenRouterService(
        apiKey: 'test-key',
        dio: dio,
        retryDelay: (_) async {},
      );
    });

    /// Answers every stream request with [lines], each one SSE event.
    void stubStream(List<String> lines) {
      when(
        () => dio.post<ResponseBody>(
          any(),
          data: any(named: 'data'),
          options: any(named: 'options'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenAnswer(
        (_) async => Response<ResponseBody>(
          requestOptions: RequestOptions(path: '/chat/completions'),
          statusCode: 200,
          data: ResponseBody(
            Stream<Uint8List>.fromIterable([
              for (final line in lines)
                Uint8List.fromList(utf8.encode('data: $line\n\n')),
            ]),
            200,
            headers: {
              'content-type': ['text/event-stream'],
            },
          ),
        ),
      );
    }

    String imageEvent(String url) => jsonEncode({
      'id': 'gen-image',
      'choices': [
        {
          'delta': {
            'role': 'assistant',
            'images': [
              {
                'type': 'image_url',
                'image_url': {'url': url},
              },
            ],
          },
        },
      ],
    });

    final stopEvent = jsonEncode({
      'id': 'gen-image',
      'choices': [
        {'delta': <String, dynamic>{}, 'finish_reason': 'stop'},
      ],
    });

    test('a 1024 px PNG arrives whole on one event line', () async {
      // Gemini image models stream each image as one ~2.7 million character
      // base64 data URL; the 1 MiB text-stream bound refused it (N15).
      final url = _dataUrl(2800000);
      expect(url.length, greaterThan(openRouterSseMaxLineLength));
      stubStream([imageEvent(url), stopEvent, '[DONE]']);

      final chunks = await service
          .streamMessage(
            modelId: 'google/gemini-2.5-flash-image',
            messages: const [ChatMessage(role: 'user', content: 'lighthouse')],
            supportsImageGeneration: true,
          )
          .toList();

      final images = [for (final chunk in chunks) ...?chunk.imageUrls];
      expect(images, [url]);
      expect(chunks.last.finishReason, 'stop');
      final request =
          verify(
                () => dio.post<ResponseBody>(
                  any(),
                  data: captureAny(named: 'data'),
                  options: any(named: 'options'),
                  cancelToken: any(named: 'cancelToken'),
                ),
              ).captured.single
              as Map<String, dynamic>;
      expect(request['modalities'], unorderedEquals(['image', 'text']));
    });

    test(
      'an oversized event is a typed failure that is never resent',
      () async {
        // A text stream keeps the 1 MiB bound. An event past it is lost after
        // the provider accepted (and billed) the request: neither this client
        // nor the agent model-call runner may treat it as a dropped
        // connection and pay for the same event again.
        stubStream([
          imageEvent(_dataUrl(openRouterSseMaxLineLength + 1)),
          stopEvent,
          '[DONE]',
        ]);

        final failure = await service
            .streamMessage(
              modelId: 'vendor/undeclared-image-model',
              messages: const [
                ChatMessage(role: 'user', content: 'lighthouse'),
              ],
            )
            .drain<void>()
            .then<Object?>((_) => null, onError: (Object error) => error);

        expect(
          failure,
          isA<OpenRouterException>()
              .having((e) => e.code, 'code', ApiErrorCode.responseTooLarge)
              .having(
                (e) => e.errorCode,
                'errorCode',
                AppErrorCode.apiSseProtocolViolation,
              ),
        );
        expect(ModelCallRunner.isConnectionLost(failure!), isFalse);
        verify(
          () => dio.post<ResponseBody>(
            any(),
            data: any(named: 'data'),
            options: any(named: 'options'),
            cancelToken: any(named: 'cancelToken'),
          ),
        ).called(1);
      },
    );
  });

  group('non-streaming generateImage', () {
    test('requests image output and returns the message image', () async {
      final dio = _MockDio();
      final service = OpenRouterService(apiKey: 'test-key', dio: dio);
      final url = _dataUrl(128);
      when(
        () => dio.post<dynamic>(
          any(),
          data: any(named: 'data'),
          options: any(named: 'options'),
        ),
      ).thenAnswer(
        (_) async => Response<dynamic>(
          requestOptions: RequestOptions(path: '/chat/completions'),
          statusCode: 200,
          data: {
            'choices': [
              {
                'message': {
                  'role': 'assistant',
                  'content': 'Done.',
                  'images': [
                    {
                      'type': 'image_url',
                      'image_url': {'url': url},
                    },
                  ],
                },
              },
            ],
          },
        ),
      );

      final image = await service.generateImage(
        modelId: 'google/gemini-3.1-flash-image',
        prompt: 'A lighthouse',
      );

      expect(image.url, url);
      final request =
          verify(
                () => dio.post<dynamic>(
                  any(),
                  data: captureAny(named: 'data'),
                  options: any(named: 'options'),
                ),
              ).captured.single
              as Map<String, dynamic>;
      expect(request['modalities'], unorderedEquals(['image', 'text']));
    });
  });
}
