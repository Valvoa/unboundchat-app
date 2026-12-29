// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/domain/model_routing_settings.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/prompt/prompt_assembler.dart';
import 'package:unboundchat/services/analytics/supabase_config.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_request_builder.dart';

void main() {
  test('desktop plain first send matches the offline proxy fixture', () async {
    const texts = HermesPromptTextsAdapter();
    const model = UnifiedModel(
      id: 'aion-labs/aion-3.5-mini',
      name: 'Aion 3.5 Mini',
      provider: ApiProviderType.openRouter,
    );
    final prompt = const PromptAssembler(texts).build(
      PromptBuildInputs(
        model: model,
        toolNames: const {},
        identity: texts.defaultIdentity(),
        skillsIndex: const {},
        env: const RuntimeEnvironmentFacts(
          platform: 'linux',
          osVersion: 'Ubuntu 24.04.5 LTS',
          appVersion: '1.5.194+579',
          locale: 'ru',
          timeZoneName: 'Europe/Zagreb',
          sshTargetLabels: [],
          permissionModeName: 'semi_autonomous',
          mounts: ['/chat', '/home'],
        ),
        now: DateTime.utc(2026, 10, 29, 14, 50),
      ),
    );
    final body = const ModelRoutingSettings().applyTo(
      buildStreamRequest(
        modelId: model.id,
        messages: [
          ChatMessage(role: 'system', content: prompt.joined),
          const ChatMessage(role: 'user', content: 'Hello'),
        ],
        promptCache: PromptCacheDirectives.none,
      ),
      proxy: true,
    );
    final fixture = File('test/fixtures/free_tier_desktop_request.json');
    if (Platform.environment['UPDATE_FREE_TIER_FIXTURE'] == '1') {
      fixture.writeAsStringSync(
        '${const JsonEncoder.withIndent('  ').convert(body)}\n',
      );
    }
    expect(body, jsonDecode(fixture.readAsStringSync()));
    expect(body, isNot(contains('tools')));
    final adapter = _CaptureAdapter();
    final service = OpenRouterService.freeTier(
      deviceId: '11111111-1111-4111-8111-111111111111',
      admissionToken: 'a' * 43,
      dio: Dio()..httpClientAdapter = adapter,
      routingSettingsSource: () async => const ModelRoutingSettings(),
    );
    final reply = await service
        .streamMessage(
          modelId: model.id,
          messages: [
            ChatMessage(role: 'system', content: prompt.joined),
            const ChatMessage(role: 'user', content: 'Hello'),
          ],
          promptCache: PromptCacheDirectives.none,
        )
        .toList();
    expect(reply.map((chunk) => chunk.content).join(), 'answer');
    expect(adapter.body, body);
    expect(
      adapter.headers['X-Device-Id'],
      '11111111-1111-4111-8111-111111111111',
    );
    expect(adapter.headers['X-Free-Tier-Admission'], 'a' * 43);
    expect(adapter.headers['Content-Type'], 'application/json');
    // Production ships the publishable key: apikey only, never as a Bearer
    // (supabase_public_key.dart). Released legacy builds keep their own shape.
    final publicKey = SupabaseConfig.supabaseAnonKey;
    expect(publicKey, startsWith('sb_publishable_'));
    expect(adapter.headers['apikey'], publicKey);
    expect(adapter.headers.containsKey('Authorization'), isFalse);
  });
}

class _CaptureAdapter implements HttpClientAdapter {
  Object? body;
  Map<String, dynamic> headers = {};

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    body = options.data is String
        ? jsonDecode(options.data as String)
        : options.data;
    headers = options.headers;
    return ResponseBody.fromString(
      'data: {"choices":[{"delta":{"content":"answer"},"finish_reason":"stop"}]}\n\n'
      'data: [DONE]\n\n',
      200,
      headers: {
        'content-type': ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
