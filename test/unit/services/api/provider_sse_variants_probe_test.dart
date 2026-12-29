// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/async/bounded.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/logging/log_events.dart';

// Synthetic fixtures, NOT captured provider traffic. Field contract:
// docs/llms-full.txt "Usage Information"/"Response Format", reasoning deltas,
// and openrouter_response_decoder_test.dart's empty/omitted choices controls.
const _done = 'data: [DONE]\n\n';
String _event(Map<String, Object?> value) => 'data: ${jsonEncode(value)}\n\n';
final _prefix =
    _event({
      'id': 'synthetic-generation',
      'choices': [
        {
          'delta': {'reasoning': '考🤔'},
        },
      ],
    }) +
    _event({
      'choices': [
        {
          'delta': {'content': 'Hi 🌍'},
        },
      ],
    }) +
    _event({
      'choices': [
        {
          'delta': {'content': '!'},
          'finish_reason': 'stop',
        },
      ],
    });
List<Object?> _meaning(List<StreamingChunk> chunks) => [
  for (final c in chunks)
    [
      c.content,
      c.reasoning,
      c.generationId,
      c.finishReason,
      c.usage?.promptTokens,
      c.usage?.completionTokens,
      c.usage?.totalTokens,
      c.usage?.cachedTokens,
      c.usage?.cost,
    ],
];

void main() {
  for (final omitChoices in [false, true]) {
    test(
      'Q26 synthetic final usage omitChoices=$omitChoices at every byte cut',
      () async {
        final bytes = utf8.encode(
          _prefix +
              _event({
                if (!omitChoices) 'choices': <Object?>[],
                'usage': {
                  'prompt_tokens': 12,
                  'completion_tokens': 3,
                  'total_tokens': 15,
                  'prompt_tokens_details': {'cached_tokens': 8},
                  'cost': 0.00125,
                },
              }) +
              _done,
        );
        List<Object?>? baseline;
        // Every possible SINGLE split plus bytewise and unfragmented transport.
        // TCP may coalesce writes; these are HTTP chunk boundaries, not a claim
        // about physical packets or every possible partition of N bytes.
        for (var cut = -1; cut < bytes.length; cut++) {
          final chunks = await _consume(bytes, cut);
          expect(chunks.map((c) => c.content ?? '').join(), 'Hi 🌍!');
          expect(chunks.map((c) => c.reasoning ?? '').join(), '考🤔');
          expect(chunks.map((c) => c.generationId).whereType<String>(), [
            'synthetic-generation',
          ]);
          expect(chunks.map((c) => c.finishReason).whereType<String>(), [
            'stop',
          ]);
          final usage = chunks
              .map((c) => c.usage)
              .whereType<TokenUsage>()
              .single;
          expect(usage.promptTokens, 12);
          expect(usage.completionTokens, 3);
          expect(usage.totalTokens, 15);
          expect(usage.cachedTokens, 8);
          expect(usage.cost, 0.00125);
          baseline ??= _meaning(chunks);
          expect(_meaning(chunks), baseline, reason: 'byte cut $cut');
        }
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }
  test('Q26 absent optional usage stays unknown with bytewise IO', () async {
    final chunks = await _consume(
      utf8.encode(
        _event({
              'id': 'synthetic-generation',
              'choices': [
                {
                  'delta': {'content': 'é'},
                },
              ],
            }) +
            _event({
              'usage': {'prompt_tokens': 2, 'completion_tokens': 1},
            }) +
            _done,
      ),
      -1,
    );
    expect(chunks.first.usage, isNull);
    final usage = chunks.last.usage!;
    expect(usage.totalTokens, 3);
    expect(usage.cachedTokens, isNull);
    expect(usage.cost, isNull);
  });
  test(
    'Q26 provider error ends without invented finish or usage',
    () async {
      final bytes = utf8.encode(
        _event({
              'id': 'synthetic-generation',
              'choices': [
                {
                  'delta': {'content': 'partial'},
                },
              ],
            }) +
            _event({
              'error': {'code': 400, 'message': 'Synthetic invalid request'},
            }) +
            _done,
      );
      for (var cut = -1; cut < bytes.length; cut++) {
        final seen = <StreamingChunk>[];
        await expectLater(
          _consume(bytes, cut, observed: seen),
          throwsA(isA<OpenRouterException>()),
        );
        expect(seen.map((c) => c.content ?? '').join(), 'partial');
        expect(
          seen.every((c) => c.usage == null && c.finishReason == null),
          isTrue,
        );
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

Future<List<StreamingChunk>> _consume(
  List<int> bytes,
  int cut, {
  List<StreamingChunk>? observed,
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final serving = server.first.then((request) async {
    await request.drain<void>();
    request.response.headers.contentType = ContentType('text', 'event-stream');
    request.response.bufferOutput = false;
    final parts = cut == -1
        ? bytes.map((b) => [b])
        : cut == 0
        ? [bytes]
        : [bytes.sublist(0, cut), bytes.sublist(cut)];
    for (final part in parts) {
      request.response.add(part);
      await request.response.flush();
    }
    await request.response.close();
  });
  final dio = Dio()..httpClientAdapter = IOHttpClientAdapter();
  final service = OpenRouterService(apiKey: 'synthetic', dio: dio);
  dio.options.baseUrl = 'http://127.0.0.1:${server.port}';
  dio.interceptors.add(
    InterceptorsWrapper(
      onRequest: (options, handler) {
        if (options.uri.host != '127.0.0.1' ||
            options.uri.port != server.port) {
          handler.reject(
            DioException(requestOptions: options, error: 'nonlocal request'),
          );
        } else {
          handler.next(options);
        }
      },
    ),
  );
  final chunks = observed ?? <StreamingChunk>[];
  try {
    await bounded(
      service
          .streamMessage(
            modelId: 'openai/gpt-4o',
            messages: const [ChatMessage(role: 'user', content: 'synthetic')],
          )
          .forEach(chunks.add),
      within: const Duration(seconds: 5),
      onTimeout: LogEvents.apiProviderFailed,
    );
    return chunks;
  } finally {
    await serving;
    dio.close(force: true);
    await server.close(force: true);
  }
}
