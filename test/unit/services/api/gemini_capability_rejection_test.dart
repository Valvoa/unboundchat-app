// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/models/domain/model_capability.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/models/capability_error_classifier.dart';

/// Answers every request with [status] and [body].
final class _FixedAdapter implements HttpClientAdapter {
  _FixedAdapter(this.status, this.body);

  final int status;
  final String body;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody(
    Stream<Uint8List>.value(Uint8List.fromList(utf8.encode(body))),
    status,
    headers: {
      Headers.contentTypeHeader: ['application/json'],
    },
  );

  @override
  void close({bool force = false}) {}
}

const _audioRefusal = {
  'error': {
    'code': 400,
    'message': 'Audio input is not supported for this model.',
    'status': 'INVALID_ARGUMENT',
  },
};

const _withAudio = [
  GeminiChatMessage(
    role: 'user',
    content: 'transcribe this',
    files: [
      GeminiFileAttachment(
        base64Data: 'AAAA',
        mimeType: 'audio/ogg',
        fileName: 'note.ogg',
      ),
    ],
  ),
];

const _textOnly = [GeminiChatMessage(role: 'user', content: 'hello')];

void main() {
  late CapabilityRejectionReporter reporter;
  late List<CapabilityRejection> rejections;

  setUp(() {
    reporter = CapabilityRejectionReporter();
    rejections = [];
    final subscription = reporter.rejections.listen(rejections.add);
    addTearDown(() async {
      await subscription.cancel();
      await reporter.close();
    });
  });

  Future<void> send(
    int status,
    String body,
    List<GeminiChatMessage> messages,
  ) async {
    final dio = Dio()..httpClientAdapter = _FixedAdapter(status, body);
    addTearDown(() => dio.close(force: true));
    final service = GeminiService(
      apiKey: 'k',
      dio: dio,
      capabilityRejections: reporter,
    );
    await expectLater(
      service
          .streamMessage(modelId: 'gemini-3.8-flash', messages: messages)
          .drain<void>(),
      throwsA(isA<GeminiException>()),
    );
    await pumpEventQueue();
  }

  test(
    'an HTTP refusal of a carried input is reported for the model',
    () async {
      await send(400, jsonEncode(_audioRefusal), _withAudio);

      expect(rejections, hasLength(1));
      expect(rejections.single.modelKey, 'google:gemini-3.8-flash');
      expect(rejections.single.capability, ModelCapability.audio);
    },
  );

  test('an error streamed inside a 200 response is reported too', () async {
    await send(200, 'data: ${jsonEncode(_audioRefusal)}\n\n', _withAudio);

    expect(rejections, hasLength(1));
    expect(rejections.single.modelKey, 'google:gemini-3.8-flash');
    expect(rejections.single.capability, ModelCapability.audio);
  });

  test('an input the request did not carry is never blamed', () async {
    await send(400, jsonEncode(_audioRefusal), _textOnly);

    expect(rejections, isEmpty);
  });
}
