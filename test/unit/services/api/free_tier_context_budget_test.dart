// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/openrouter/model_retry_scope.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../byoc/provider_fixtures.dart';

ResponseBody answer() => ResponseBody.fromString(
  'data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}\n\n'
  'data: [DONE]\n\n',
  200,
  headers: {
    Headers.contentTypeHeader: ['text/event-stream'],
  },
);

ResponseBody refusal(String detail) => reply({
  'error': 'Invalid chat messages',
  'code': 'free_tier_bad_request',
  'reason': 'messages_invalid',
  'reason_detail': detail,
}, status: 400);

void main() {
  final logs = <String>[];
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    AppConfig.debugApplePureByokOverride = false;
    logs.clear();
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() {
    BackendBuildProfile.debugSelectedOverride = null;
    AppConfig.debugApplePureByokOverride = null;
    AppLogger.instance.clearSessionSink();
  });

  OpenRouterService service(FixtureAdapter adapter, {bool free = true}) {
    final dio = Dio()..httpClientAdapter = adapter;
    addTearDown(() => dio.close(force: true));
    return free
        ? OpenRouterService.freeTier(deviceId: 'synthetic-device', dio: dio)
        : OpenRouterService(apiKey: 'synthetic-key', dio: dio);
  }

  test('long free chat sends whole newest turns and keeps working', () async {
    final adapter = FixtureAdapter((request) {
      final rows = (request.data['messages'] as List).cast<Map>();
      final conversation = rows
          .where((row) => row['role'] != 'system')
          .toList();
      if (jsonEncode({'messages': conversation}).length > 8000 ||
          rows.length > 32) {
        return refusal('conversation_size');
      }
      return answer();
    });
    final client = service(adapter);
    final history = <ChatMessage>[
      ChatMessage(role: 'system', content: 's' * 20000),
      for (var i = 0; i < 40; i++) ...[
        ChatMessage(role: 'user', content: 'PRIVATE_$i${'u' * 700}'),
        ChatMessage(role: 'assistant', content: 'a' * 700),
      ],
      const ChatMessage(role: 'user', content: 'latest'),
    ];
    for (var turn = 0; turn < 2; turn++) {
      expect(
        (await client
                .streamMessage(modelId: 'test', messages: history)
                .toList())
            .map((chunk) => chunk.content)
            .join(),
        'ok',
      );
      history.addAll(const [
        ChatMessage(role: 'assistant', content: 'ok'),
        ChatMessage(role: 'user', content: 'next'),
      ]);
    }
    expect(adapter.requests, hasLength(2));
    final rows = (adapter.requests.first.data['messages'] as List).cast<Map>();
    expect(rows.any((row) => row['content'] == 's' * 20000), isTrue);
    expect(rows.last['content'], 'latest');
    expect(rows.where((row) => row['role'] != 'system').first['role'], 'user');
    expect(history, hasLength(86));
    expect(logs.join(), contains('trimmedMessages='));
    expect(logs.join(), contains('trimmedCharacters='));
    expect(logs.join(), isNot(contains('PRIVATE_')));
  });

  test('single oversized message is a context limit before dispatch', () async {
    final adapter = FixtureAdapter((_) => answer());
    await expectLater(
      service(adapter)
          .streamMessage(
            modelId: 'test',
            messages: [
              ChatMessage(role: 'user', content: 'PRIVATE_${'x' * 8001}'),
            ],
          )
          .drain<void>(),
      throwsA(
        isA<OpenRouterException>().having(
          (error) => error.code,
          'context error',
          ApiErrorCode.contextLength,
        ),
      ),
    );
    expect(adapter.requests, isEmpty);
    expect(logs.join(), contains('errorCode=provider_context_length_exceeded'));
    expect(logs.join(), isNot(contains('PRIVATE_')));
  });

  test('escaped text and tool schemas share the wire budget', () async {
    final adapter = FixtureAdapter((request) {
      final rows = (request.data['messages'] as List).cast<Map>();
      expect(
        jsonEncode({
          'messages': rows.where((row) => row['role'] != 'system').toList(),
          'tools': request.data['tools'],
        }).length,
        lessThanOrEqualTo(8000),
      );
      return answer();
    });
    final latest = '"\n' * 1000;
    await service(adapter)
        .streamMessage(
          modelId: 'test',
          messages: [
            ChatMessage(role: 'user', content: 'x' * 3500),
            ChatMessage(role: 'assistant', content: 'a' * 1000),
            ChatMessage(role: 'user', content: latest),
          ],
          tools: [
            {
              'type': 'function',
              'function': {
                'name': 'calculate',
                'description': 'calculator',
                'parameters': {'type': 'object', 'description': 'd' * 1000},
              },
            },
          ],
        )
        .drain<void>();
    final rows = (adapter.requests.single.data['messages'] as List).cast<Map>();
    expect(rows.where((row) => row['role'] != 'system').toList(), [
      {'role': 'user', 'content': latest},
    ]);
    expect(logs.join(), contains('trimmedMessages=2 trimmedCharacters=4500'));
  });

  test('message count alone drops complete oldest exchanges', () async {
    final adapter = FixtureAdapter((_) => answer());
    await service(adapter)
        .streamMessage(
          modelId: 'test',
          messages: [
            for (var i = 0; i < 20; i++) ...[
              ChatMessage(role: 'user', content: 'q$i'),
              ChatMessage(role: 'assistant', content: 'a$i'),
            ],
            const ChatMessage(role: 'user', content: 'latest'),
          ],
        )
        .drain<void>();
    final rows = (adapter.requests.single.data['messages'] as List).cast<Map>();
    expect(rows, hasLength(32));
    expect(rows[1]['content'], 'q5');
  });

  test('trimming never leaves an orphaned tool result', () async {
    final adapter = FixtureAdapter((_) => answer());
    const call = {
      'id': 'call',
      'type': 'function',
      'function': {'name': 'calculate', 'arguments': '{}'},
    };
    await service(adapter)
        .streamMessage(
          modelId: 'test',
          messages: [
            const ChatMessage(role: 'user', content: 'old'),
            const ChatMessage(
              role: 'assistant',
              content: '',
              toolCalls: [call],
            ),
            ChatMessage(role: 'tool', content: 'x' * 7900, toolCallId: 'call'),
            const ChatMessage(role: 'user', content: 'latest'),
            const ChatMessage(
              role: 'assistant',
              content: '',
              toolCalls: [call],
            ),
            const ChatMessage(
              role: 'tool',
              content: 'result',
              toolCallId: 'call',
            ),
          ],
        )
        .drain<void>();
    final rows = (adapter.requests.single.data['messages'] as List).cast<Map>();
    expect(rows.map((row) => row['role']), [
      'system',
      'user',
      'assistant',
      'tool',
    ]);
    expect(rows[1]['content'], 'latest');
    expect(rows.last['tool_call_id'], 'call');
  });

  test('attachment payloads do not consume the text budget', () async {
    final adapter = FixtureAdapter((_) => answer());
    final image = 'i' * 10000;
    final audio = 'a' * 10000;
    await service(adapter)
        .streamMessage(
          modelId: 'test',
          messages: [
            const ChatMessage(role: 'user', content: 'earlier'),
            ChatMessage(
              role: 'user',
              content: 'latest',
              images: [
                ImageAttachment(base64Data: image, mimeType: 'image/png'),
              ],
              audioFiles: [AudioAttachment(base64Data: audio, format: 'wav')],
            ),
          ],
        )
        .drain<void>();
    final rows = (adapter.requests.single.data['messages'] as List).cast<Map>();
    expect(rows, hasLength(3));
    final parts = (rows.last['content'] as List).cast<Map>();
    expect(parts[1]['image_url']['url'], endsWith(image));
    expect(parts[2]['input_audio']['data'], audio);
    expect(logs.join(), isNot(contains('trimmedMessages=')));
  });

  test('system prompts stay intact for proxy legacy normalization', () async {
    final adapter = FixtureAdapter((_) => answer());
    final system = 's' * 25000;
    await service(adapter)
        .streamMessage(
          modelId: 'test',
          messages: [
            ChatMessage(role: 'system', content: system),
            const ChatMessage(role: 'user', content: 'latest'),
          ],
        )
        .drain<void>();
    final rows = (adapter.requests.single.data['messages'] as List).cast<Map>();
    expect(rows.any((row) => row['content'] == system), isTrue);
    expect(logs.join(), isNot(contains('trimmedMessages=')));
  });

  for (final repeated in [false, true]) {
    test(
      'conversation_size trims and retries once, repeated=$repeated',
      () async {
        var calls = 0;
        final adapter = FixtureAdapter(
          (_) => ++calls == 1 || repeated
              ? refusal('conversation_size')
              : answer(),
        );
        final result = ModelRetryScope.run(
          () => service(adapter)
              .streamMessage(
                modelId: 'test',
                messages: const [
                  ChatMessage(role: 'user', content: 'old'),
                  ChatMessage(role: 'assistant', content: 'answer'),
                  ChatMessage(role: 'user', content: 'latest'),
                ],
              )
              .drain<void>(),
          toolDelta: () {},
        );
        if (repeated) {
          await expectLater(
            result,
            throwsA(
              isA<OpenRouterException>().having(
                (error) => error.code,
                'context error',
                ApiErrorCode.contextLength,
              ),
            ),
          );
        } else {
          await result;
        }
        expect(adapter.requests, hasLength(2));
        final rows = (adapter.requests.last.data['messages'] as List)
            .cast<Map>();
        expect(rows.where((row) => row['role'] != 'system').toList(), [
          {'role': 'user', 'content': 'latest'},
        ]);
        expect(logs.join(), contains('phase=context_retry'));
      },
    );
  }

  test('other validation failures do not trim or retry', () async {
    final adapter = FixtureAdapter((_) => refusal('role'));
    await expectLater(
      service(adapter)
          .streamMessage(
            modelId: 'test',
            messages: const [ChatMessage(role: 'user', content: 'latest')],
          )
          .drain<void>(),
      throwsA(
        isA<OpenRouterException>().having(
          (e) => e.code,
          'code',
          ApiErrorCode.freeTierBadRequest,
        ),
      ),
    );
    expect(adapter.requests, hasLength(1));
  });

  test('BYOK retains all history even beyond free-tier limits', () async {
    final adapter = FixtureAdapter((_) => answer());
    final history = [
      for (var i = 0; i < 40; i++)
        ChatMessage(role: 'user', content: 'x' * 1000),
    ];
    await service(
      adapter,
      free: false,
    ).streamMessage(modelId: 'test', messages: history).drain<void>();
    final rows = (adapter.requests.single.data['messages'] as List).cast<Map>();
    expect(rows.where((row) => row['role'] != 'system'), hasLength(40));
    expect(logs.join(), isNot(contains('trimmedMessages=')));
  });
}
