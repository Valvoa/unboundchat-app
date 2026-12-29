// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/domain/model_routing_settings.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';

class _CaptureAdapter implements HttpClientAdapter {
  final requests = <Map<String, dynamic>>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final body =
        (options.data is String
                ? jsonDecode(options.data as String)
                : options.data)
            as Map<String, dynamic>;
    requests.add(body);
    if (body['stream'] == true) {
      return ResponseBody.fromString(
        'data: {"choices":[{"delta":{"content":"ok"},"finish_reason":null}]}\n\n'
        'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\n'
        'data: [DONE]\n\n',
        200,
        headers: {
          Headers.contentTypeHeader: ['text/event-stream'],
        },
      );
    }
    return ResponseBody.fromString(
      jsonEncode({
        'choices': [
          {
            'message': {'content': '{"ok":true}'},
          },
        ],
      }),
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
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'chat, tool streams, JSON helpers and speech get default routing',
    () async {
      final adapter = _CaptureAdapter();
      final service = OpenRouterService(
        apiKey: 'fixture-key',
        dio: Dio()..httpClientAdapter = adapter,
      );
      await service.sendMessage(
        modelId: 'moonshotai/kimi-k3',
        messages: const [ChatMessage(role: 'user', content: 'fixture')],
        zdrEnabled: true,
      );
      await service
          .streamMessage(
            modelId: 'moonshotai/kimi-k3',
            messages: const [ChatMessage(role: 'user', content: 'fixture')],
            tools: [
              {
                'type': 'function',
                'function': {'name': 'fixture_tool'},
              },
            ],
            zdrEnabled: true,
          )
          .toList();
      await service.sendJsonMessage(
        model: 'google/fixture-proprietary',
        systemPrompt: 'fixture',
        userMessage: 'fixture',
      );
      await service.generateSpeech(
        text: 'fixture',
        modelId: 'openai/fixture-audio',
      );
      expect(adapter.requests, hasLength(4));
      for (final request in adapter.requests) {
        expect(request['model'], endsWith(':exacto'));
        expect((request['provider'] as Map?)?['quantizations'], isNull);
      }
      expect((adapter.requests.first['provider'] as Map)['zdr'], true);
      expect(
        (adapter.requests.first['provider'] as Map)['data_collection'],
        'deny',
      );
      expect(adapter.requests[1]['tools'], hasLength(1));
      expect(adapter.requests[2]['response_format'], {'type': 'json_object'});
      expect(adapter.requests[3]['modalities'], ['text', 'audio']);
    },
  );

  test(
    'saved choice is awaited and each subsequent request reads changes',
    () async {
      final adapter = _CaptureAdapter();
      final held = Completer<ModelRoutingSettings>();
      var settings = held.future;
      final service = OpenRouterService(
        apiKey: 'fixture-key',
        dio: Dio()..httpClientAdapter = adapter,
        routingSettingsSource: () => settings,
      );
      Future<String> send() => service.sendMessage(
        modelId: 'moonshotai/kimi-k3',
        messages: const [ChatMessage(role: 'user', content: 'fixture')],
      );
      final pending = send();
      await Future<void>.delayed(Duration.zero);
      expect(adapter.requests, isEmpty);
      held.complete(
        const ModelRoutingSettings(
          exactoEnabled: false,
          nonQuantizedOnly: false,
        ),
      );
      await pending;
      expect(adapter.requests.single['model'], 'moonshotai/kimi-k3');
      expect(adapter.requests.single.containsKey('provider'), false);
      settings = Future.value(
        const ModelRoutingSettings(nonQuantizedOnly: true),
      );
      await send();
      expect(adapter.requests.last['model'], 'moonshotai/kimi-k3:exacto');
      expect(
        (adapter.requests.last['provider'] as Map)['quantizations'],
        ModelRoutingSettings.preferredPrecisions,
      );
    },
  );

  test('unavailable saved preferences prevent dispatch', () async {
    final adapter = _CaptureAdapter();
    final service = OpenRouterService(
      apiKey: 'fixture-key',
      dio: Dio()..httpClientAdapter = adapter,
      routingSettingsSource: () async =>
          throw StateError('fixture load failure'),
    );
    await expectLater(
      service.sendMessage(
        modelId: 'moonshotai/kimi-k3',
        messages: const [ChatMessage(role: 'user', content: 'fixture')],
      ),
      throwsA(isA<OpenRouterException>()),
    );
    expect(adapter.requests, isEmpty);
  });

  test('catalog variants and opt-outs preserve explicit user choices', () {
    const defaults = ModelRoutingSettings(nonQuantizedOnly: true);
    expect(
      defaults.applyTo({'model': 'fixture/model:free'})['model'],
      'fixture/model:free:exacto',
    );
    expect(
      defaults.applyTo({'model': 'fixture/model:exacto:nitro'})['model'],
      'fixture/model:nitro:exacto',
    );
    expect(defaults.applyTo({'model': 'fixture/model:free'}, proxy: true), {
      'model': 'fixture/model:free',
      'provider': {
        'sort': 'exacto',
        'quantizations': ModelRoutingSettings.preferredPrecisions,
      },
    });
    expect(
      const ModelRoutingSettings(
        exactoEnabled: false,
      ).applyTo({'model': 'fixture/model:exacto'})['model'],
      'fixture/model:exacto',
    );
    expect(
      const ModelRoutingSettings(
        nonQuantizedOnly: false,
      ).applyTo({'model': 'fixture/model'})['provider'],
      isNull,
    );
  });
}
