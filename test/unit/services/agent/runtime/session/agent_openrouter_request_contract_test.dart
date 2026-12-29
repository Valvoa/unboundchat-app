// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/prompt_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/session/session_wire_serializer.dart';
import 'package:unboundchat/services/agent/runtime/tools/runtime_tool_families.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_registry_impl.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/services/agent/runtime/tool_schemas/hermes_tool_schemas.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_request_builder.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _NoMedia implements SessionMediaResolver {
  @override
  Future<ImageAttachment?> image(SessionImagePart part) async => null;
}

class _Files extends Fake implements WorkspaceFileStore {}

class _RunFiles extends Fake implements AgentWorkspaceRepository {}

SessionMessage _row(
  int seq,
  SessionRole role, {
  String text = '',
  List<SessionToolCall> calls = const [],
  String? callId,
  Map<String, Object?>? replay,
}) => SessionMessage(
  id: seq,
  sessionId: 1,
  seq: seq,
  role: role,
  kind: SessionMessageKind.normal,
  content: [SessionTextPart(text)],
  toolCalls: calls,
  toolCallId: callId,
  providerReplay: replay,
  toolName: role == SessionRole.tool ? 'read_file' : null,
  active: true,
  createdAt: DateTime.utc(2026),
);

const _call = SessionToolCall(
  id: 'reused',
  name: 'read_file',
  argumentsJson: '{"path":"/chat/example.txt"}',
);

// 46 rows including the system prompt: 22 assistant, 21 user, two tool.
List<SessionMessage> _longHistory() {
  final rows = <SessionMessage>[];
  void add(SessionRole role, String text) =>
      rows.add(_row(rows.length + 1, role, text: text));
  for (var i = 0; i < 20; i++) {
    add(SessionRole.user, 'question $i');
    if (i == 5 || i == 12) {
      rows.add(_row(rows.length + 1, SessionRole.assistant, calls: [_call]));
      rows.add(
        _row(
          rows.length + 1,
          SessionRole.tool,
          text: 'result $i',
          callId: _call.id,
        ),
      );
    } else {
      add(SessionRole.assistant, 'answer $i');
    }
  }
  // Persisted failed sends are empty assistant rows, not actual answers.
  add(SessionRole.assistant, '');
  add(SessionRole.assistant, '  ');
  add(SessionRole.user, 'next');
  return rows;
}

void _schema(Object? value, String path) {
  expect(value, isA<Map>(), reason: path);
  final node = value as Map;
  for (final keyword in ['anyOf', 'oneOf', 'allOf']) {
    if (node[keyword] case final List alternatives) {
      expect(alternatives, isNotEmpty, reason: path);
      for (final alternative in alternatives) {
        _schema(alternative, '$path.$keyword');
      }
    }
  }
  if (node['type'] == 'object') {
    final properties = node['properties'] as Map? ?? {};
    final required = node['required'] as List? ?? [];
    expect(properties.keys, containsAll(required), reason: path);
    expect(required.toSet(), hasLength(required.length), reason: path);
    for (final entry in properties.entries) {
      _schema(entry.value, '$path.${entry.key}');
    }
  }
  if (node['type'] == 'array') {
    _schema(node['items'], '$path.items');
  }
}

// Every Anthropic upstream rejects an input_schema with oneOf, allOf or anyOf
// at the top level, failing the whole request (every Claude agent turn from
// 1.5.170). Combinators may appear only inside properties.
void _anthropicTopLevel(Object? parameters, String path) {
  expect(
    (parameters as Map).keys.toSet().difference(const {
      'type',
      'properties',
      'required',
      'additionalProperties',
      'description',
    }),
    isEmpty,
    reason: path,
  );
}

// Independent wire invariants from docs/llms-full.txt's Chat Completions
// tool-calling steps 1–3; also checks stricter upstream identity constraints.
void _validRequest(Map<String, dynamic> request) {
  final definitions = request['tools'] as List;
  expect(definitions, hasLength(50));
  final names = <String>{};
  for (final definition in definitions) {
    expect(definition['type'], 'function');
    final function = definition['function'] as Map;
    expect(names.add(function['name'] as String), isTrue);
    expect(
      RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(function['name'] as String),
      isTrue,
    );
    expect((function['parameters'] as Map)['type'], 'object');
    _anthropicTopLevel(function['parameters'], function['name'] as String);
    _schema(function['parameters'], function['name'] as String);
  }
  final seen = <String>{};
  final pending = <String>{};
  for (final message in request['messages'] as List) {
    if (message['role'] == 'tool') {
      expect(
        pending.remove(message['tool_call_id']),
        isTrue,
        reason: 'Tool result must match the immediately preceding cohort',
      );
      continue;
    }
    expect(pending, isEmpty, reason: 'All calls need results before next row');
    final calls = message['tool_calls'] as List? ?? [];
    if (calls.isNotEmpty) {
      expect(message['role'], 'assistant');
      for (final call in calls) {
        final id = call['id'] as String;
        expect(
          seen.add(id),
          isTrue,
          reason: 'Repeated upstream tool_call id $id',
        );
        expect(pending.add(id), isTrue);
        expect(call['type'], 'function');
        expect(jsonDecode(call['function']['arguments'] as String), isA<Map>());
      }
    } else if (message['role'] == 'assistant') {
      final content = message['content'];
      final text = content is String
          ? content
          : (content as List).map((p) => p['text'] ?? '').join();
      expect(text.trim(), isNotEmpty);
    }
  }
  expect(pending, isEmpty);
  expect(() => jsonEncode(request), returnsNormally);
}

void main() {
  final serializer = SessionWireSerializer(media: _NoMedia());
  final tools = [
    for (final name in hermesToolNames)
      Map<String, dynamic>.from(
        const HermesToolSchemaCatalog().functionSchema(name),
      ),
    // The shipped surface has 49 tools; include one external tool to match 50.
    {
      'type': 'function',
      'function': {
        'name': 'external_lookup',
        'parameters': {'type': 'object', 'properties': {}},
      },
    },
  ];
  test('reused IDs preserve outcomes and avoid future saved IDs', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final rows = <SessionMessage>[];
    for (final id in ['reused', 'reused', 'history_call_0', 'reused']) {
      rows.add(
        _row(
          rows.length + 1,
          SessionRole.assistant,
          calls: [
            SessionToolCall(id: id, name: 'read_file', argumentsJson: '{}'),
          ],
          replay: const {
            'provider': 'openRouter',
            'modelId': 'openai/gpt-4o',
            'reasoning_details': [
              {'type': 'reasoning.encrypted', 'data': 'synthetic-replay'},
            ],
          },
        ),
      );
      rows.add(
        _row(
          rows.length + 1,
          SessionRole.tool,
          text: 'result ${rows.length}',
          callId: id,
        ),
      );
    }
    final snapshot = jsonEncode(
      rows.map((row) => row.toolCalls.map((c) => c.id).toList()).toList(),
    );
    final messages = await serializer.toChatMessages(
      systemPrompt: 'system',
      active: rows,
      model: const UnifiedModel(
        id: 'openai/gpt-4o',
        name: 'test',
        provider: ApiProviderType.openRouter,
      ),
      attachmentsAsText: false,
      supportsTools: true,
    );
    final calls = messages
        .expand((m) => m.toolCalls ?? <Map<String, dynamic>>[])
        .toList();
    final results = messages.where((m) => m.role == 'tool').toList();
    final assistants = messages.where((m) => m.role == 'assistant').toList();
    expect(assistants[0].providerReplay, isNotNull);
    expect(assistants[1].providerReplay, isNull);
    expect(assistants[2].providerReplay, isNotNull);
    expect(assistants[3].providerReplay, isNull);
    expect(calls.map((c) => c['id']), [
      'reused',
      'history_call_1',
      'history_call_0',
      'history_call_2',
    ]);
    expect(results.map((m) => m.toolCallId), calls.map((c) => c['id']));
    expect(results.map((m) => m.content), [
      'result 1',
      'result 3',
      'result 5',
      'result 7',
    ]);
    expect(
      jsonEncode(
        rows.map((row) => row.toolCalls.map((c) => c.id).toList()).toList(),
      ),
      snapshot,
    );
    expect(
      logs.where(
        (line) => line.contains('event=agent.runtime_serialization.degraded'),
      ),
      hasLength(2),
    );
  });
  for (final modelId in [
    'openai/gpt-4o',
    'anthropic/claude-sonnet-4',
    'google/gemini-2.5-pro',
  ]) {
    test(
      'a long history and every history cut are valid for $modelId',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final rows = _longHistory();
        expect(rows.length + 1, 46);
        expect(
          rows.where((r) => r.role == SessionRole.assistant),
          hasLength(22),
        );
        expect(rows.where((r) => r.role == SessionRole.user), hasLength(21));
        expect(rows.where((r) => r.role == SessionRole.tool), hasLength(2));
        for (var start = 0; start < rows.length; start++) {
          for (final end in [rows.length, 12, 13, 27, 28]) {
            if (start >= end) continue;
            final messages = await serializer.toChatMessages(
              systemPrompt: 'agent instructions',
              active: rows.sublist(start, end),
              model: UnifiedModel(
                id: modelId,
                name: modelId,
                provider: ApiProviderType.openRouter,
              ),
              attachmentsAsText: false,
              supportsTools: true,
            );
            if (start == 0 && end == rows.length) {
              expect(
                messages.where((m) => m.role == 'tool').map((m) => m.content),
                ['result 5', 'result 12'],
              );
            }
            for (final cache in [
              null,
              const PromptCacheDirectives(),
              if (modelId.startsWith('anthropic/') ||
                  modelId.startsWith('google/'))
                const PromptCacheDirectives(
                  explicitBreakpoints: true,
                  systemStableChars: 6,
                  trailingMessageBreakpoints: 2,
                  ttl: PromptCacheTtl.oneHour,
                ),
            ]) {
              _validRequest(
                buildStreamRequest(
                  modelId: modelId,
                  messages: messages,
                  tools: tools,
                  promptCache: cache,
                ),
              );
            }
          }
        }
        expect(
          logs.join(),
          contains('event=agent.runtime_serialization.degraded'),
        );
        expect(logs.join(), isNot(contains('/chat/example.txt')));
      },
    );
  }

  test(
    'every shipped tool on every platform is an Anthropic input_schema',
    () async {
      final registry = RuntimeToolRegistry(
        schemas: const HermesToolSchemaCatalog(),
        families: buildRuntimeToolFamilies(
          files: () => _Files(),
          runFiles: _RunFiles(),
          connectorDefinitions: const [],
          listMcpTools: (_) async => const [],
          codeAvailable: true,
          imageAvailable: () => true,
          speechAvailable: () => true,
        ),
      );
      const model = UnifiedModel(
        id: 'anthropic/claude-haiku-5.5',
        name: 'Claude Haiku 5.5',
        provider: ApiProviderType.openRouter,
        supportsVision: true,
      );
      final messages = await serializer.toChatMessages(
        systemPrompt: 'agent instructions',
        active: [_row(1, SessionRole.user, text: 'Hi')],
        model: model,
        attachmentsAsText: false,
        supportsTools: true,
      );
      final checked = <String>{};
      for (final platform in TargetPlatform.values) {
        // Server search replaces the web_search function; cover both shapes.
        for (final serverSearch in [true, false]) {
          final surface = await registry.build(
            ToolSurfaceRequest(
              kind: TurnKind.live,
              conversationId: 1,
              projectId: null,
              model: model,
              modelProfile: ModelCapabilityProfile(
                supportsTools: true,
                supportsServerWebSearch: serverSearch,
                supportsVision: true,
                replayKind: ProviderReplayKind.openRouterReasoningDetails,
                contextLength: 200000,
                cacheRoute: PromptCacheRoute.anthropicExplicit,
              ),
              privateChat: false,
              memoryEnabled: true,
              userProfileEnabled: true,
              grantedSshTargets: const [SshTargetSummary('pc', 'PC')],
              mcpServers: const [],
              connectorAccountsLinked: false,
              platform: platform,
            ),
          );
          final request = buildStreamRequest(
            modelId: model.id,
            messages: messages,
            tools: [
              for (final schema in surface.functionSchemas)
                Map<String, dynamic>.from(schema),
            ],
            serverTools: surface.serverTools,
            promptCache: const PromptCacheDirectives(
              explicitBreakpoints: true,
              systemStableChars: 6,
              trailingMessageBreakpoints: 2,
              ttl: PromptCacheTtl.oneHour,
            ),
          );
          final functions = [
            for (final tool in request['tools'] as List)
              if (tool['type'] == 'function') tool['function'] as Map,
          ];
          expect(functions, hasLength(surface.functionSchemas.length));
          for (final function in functions) {
            final name = function['name'] as String;
            checked.add(name);
            _anthropicTopLevel(function['parameters'], '$platform $name');
            _schema(function['parameters'], '$platform $name');
          }
        }
      }
      expect(
        checked,
        containsAll([
          'web_search',
          'web_extract',
          'vision_analyze',
          'execute_code',
          'image_generate',
          'text_to_speech',
          'ssh_download',
          'browser_navigate',
        ]),
      );
    },
  );
}
