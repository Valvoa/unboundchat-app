// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/openai_service.dart';

/// Serves a fixed `/v1/models` listing.
final class _ModelListAdapter implements HttpClientAdapter {
  _ModelListAdapter(this.ids);

  final List<String> ids;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final body = jsonEncode({
      'object': 'list',
      'data': [
        for (final id in ids)
          {'id': id, 'object': 'model', 'owned_by': 'openai'},
      ],
    });
    return ResponseBody.fromString(
      body,
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  test('the direct OpenAI catalog lists o-series and GPT chat models '
      'but no non-chat models', () async {
    const chat = [
      'gpt-4o',
      'gpt-4o-mini',
      'gpt-4.1',
      'gpt-5',
      'chatgpt-4o-latest',
      'gpt-4o-audio-preview',
      'o1',
      'o1-mini',
      'o3',
      'o3-mini',
      'o4-mini',
      'o4-mini-2025-04-16',
      'o5',
    ];
    const nonChat = [
      'text-embedding-3-small',
      'whisper-1',
      'tts-1',
      'dall-e-3',
      'gpt-image-1',
      'omni-moderation-latest',
      'babbage-002',
      'gpt-4o-realtime-preview',
      'gpt-4o-mini-tts',
      'gpt-4o-transcribe',
      'gpt-3.5-turbo-instruct',
      'gpt-4-0613',
      'o1-pro',
      'o3-deep-research',
    ];
    final service = OpenAIService(
      apiKey: 'test-key',
      dio: Dio()..httpClientAdapter = _ModelListAdapter([...chat, ...nonChat]),
    );

    final listed = (await service.getModels()).map((model) => model.id);

    expect(listed.toSet(), chat.toSet());
  });
}
