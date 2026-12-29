// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/openrouter/audio_speech.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';

final class _SpeechAdapter implements HttpClientAdapter {
  _SpeechAdapter(this.stream);
  final Stream<Uint8List> stream;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody(
    stream,
    200,
    headers: {
      Headers.contentTypeHeader: ['text/event-stream'],
    },
  );
  @override
  void close({bool force = false}) {}
}

String _event(Map<String, Object?> data) => 'data: ${jsonEncode(data)}\n\n';
Stream<Uint8List> _stream(String payload) =>
    Stream.value(Uint8List.fromList(utf8.encode(payload)));
final _evidence = _event({
  'id': 'gen-known',
  'usage': {
    'prompt_tokens': 3,
    'completion_tokens': 2,
    'total_tokens': 5,
    'cost': 0.012,
  },
});
final _audio = _event({
  'choices': [
    {
      'delta': {
        'audio': {'data': 'AQI='},
      },
    },
  ],
});

void main() {
  for (final failure in ['provider_error', 'malformed', 'truncated']) {
    test(
      'speech retains observed bill on $failure and refuses partial WAV',
      () async {
        final ending = switch (failure) {
          'provider_error' => _event({
            'error': {'message': 'private provider echo'},
          }),
          'malformed' => 'data: {private malformed payload\n\n',
          _ => '',
        };
        final dio = Dio()
          ..httpClientAdapter = _SpeechAdapter(
            _stream(_evidence + _audio + ending),
          );
        final observed = <({String? id, TokenUsage? usage})>[];
        final wav = await requestSpeech(
          dio: dio,
          text: 'private speech',
          modelId: 'fixture',
          onGeneration: (id, usage) => observed.add((id: id, usage: usage)),
        );
        expect(wav, isNull);
        expect(observed, isNotEmpty);
        expect(observed.last.id, 'gen-known');
        expect(observed.last.usage!.cost, 0.012);
        expect(observed.last.usage!.totalTokens, 5);
      },
    );
  }

  test(
    'speech cost is captured before cancellation and late bytes cannot play',
    () async {
      final token = CancelToken();
      final dio = Dio()
        ..httpClientAdapter = _SpeechAdapter(
          _stream('$_evidence${_audio}data: [DONE]\n\n'),
        );
      final observed = <String?>[];
      final wav = await requestSpeech(
        dio: dio,
        text: 'private speech',
        modelId: 'fixture',
        cancelToken: token,
        onGeneration: (id, usage) {
          observed.add(id);
          if (id != null) token.cancel('fixture_stop');
        },
      );
      expect(wav, isNull);
      expect(observed.last, 'gen-known');
    },
  );

  test(
    'completed audio produces exact PCM WAV and keeps its billing metadata',
    () async {
      final dio = Dio()
        ..httpClientAdapter = _SpeechAdapter(
          _stream('$_evidence${_audio}data: [DONE]\n\n'),
        );
      TokenUsage? bill;
      final wav = await requestSpeech(
        dio: dio,
        text: 'speech',
        modelId: 'fixture',
        onGeneration: (_, usage) => bill = usage ?? bill,
      );
      expect(wav, hasLength(46));
      expect(wav!.sublist(44), [1, 2]);
      expect(bill!.cost, 0.012);
    },
  );
}
