// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/runtime/code/code_rpc_bridge.dart';
import 'package:unboundchat/services/agent/runtime/code/execute_code_tool.dart';
import 'package:unboundchat/services/agent/runtime/contracts/model_call.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/file_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/web/web_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_registry_impl.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';

import '../../../../../helpers/research_evaluation/evaluation_common_tool_profile.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';

ToolSurfaceRequest _request({
  TurnKind kind = TurnKind.live,
  bool privateChat = false,
  FrozenToolSurfaceManifest? parent,
  Set<String>? whitelist,
}) => ToolSurfaceRequest(
  kind: kind,
  conversationId: 1,
  projectId: null,
  model: const UnifiedModel(
    id: 'controlled',
    name: 'Controlled',
    provider: ApiProviderType.chatGpt,
  ),
  modelProfile: const ModelCapabilityProfile(
    supportsTools: true,
    supportsServerWebSearch: false,
    supportsVision: false,
    replayKind: ProviderReplayKind.none,
    contextLength: 8000,
    cacheRoute: PromptCacheRoute.none,
  ),
  privateChat: privateChat,
  memoryEnabled: false,
  userProfileEnabled: false,
  grantedSshTargets: const [],
  mcpServers: const [],
  connectorAccountsLinked: false,
  platform: TargetPlatform.linux,
  parentManifest: parent,
  dispatchWhitelist: whitelist,
);
RuntimeToolRegistry _registry({bool codeAvailable = true}) =>
    RuntimeToolRegistry(
      schemas: const HermesToolSchemaCatalog(),
      families: [
        FileToolFamily(),
        const WebRuntimeToolFamily(),
        CodeRuntimeToolFamily(codeAvailable),
      ],
    );
final _profile = EvaluationCommonToolProfile.fromQualification({
  'tool_availability_profile': EvaluationCommonToolProfile.protocol,
})!;

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  _Turn(this.surface);
  @override
  final ToolSurface surface;
  @override
  final token = AgentRunCancellationToken(runId: 1, syncId: 'controlled');
}

class _Dispatcher extends Fake implements RuntimeToolDispatcher {
  final names = <String>[];
  @override
  Future<ToolExecutionOutcome> dispatch(
    RuntimeTurnScope turn, {
    required String toolCallId,
    required String toolName,
    required Map<String, Object?> arguments,
  }) async {
    names.add(toolName);
    return const ToolExecutionOutcome(
      content: '{"content":"controlled"}',
      outcome: SessionToolOutcome.ok,
      effect: SessionEffect.none,
    );
  }
}

class _Sandbox extends Fake implements AgentCodeRpcSandbox {
  final replies = <String, Map<String, Object?>>{};
  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) async {
    for (final name in [
      'skill_view',
      'terminal',
      'tool_search',
      'tool_describe',
      'tool_call',
      'mcp__x',
      'todo',
      'execute_code',
      'read_file',
      'write_file',
      'patch',
      'search_files',
      'web_extract',
      'web_search',
    ]) {
      replies[name] = await handler(name, {'path': '/chat/controlled.txt'});
    }
    return const CodeRunResult(
      ok: true,
      result: null,
      console: [],
      outputFiles: [],
      elapsedMs: 1,
      timedOut: false,
      stdout: 'controlled',
    );
  }
}

void main() {
  test(
    'task qualification validates opt-in and preserves question/oracles',
    () {
      final task = <String, Object?>{
        'version': 1,
        'id': 'controlled-common',
        'question': 'Unchanged controlled question',
        'oracles': {
          'required_tools': ['read_file'],
        },
        'qualification': {
          'tool_availability_profile': EvaluationCommonToolProfile.protocol,
        },
      };
      final admitted = EvaluationTask.fromJson(task);
      expect(admitted.question, task['question']);
      expect(admitted.oracles, task['oracles']);
      expect(
        admitted.qualification['tool_availability_profile'],
        EvaluationCommonToolProfile.protocol,
      );
      final bad = <String, Object?>{
        ...task,
        'qualification': {'tool_availability_profile': 'foreign'},
      };
      expect(() => EvaluationTask.fromJson(bad), throwsFormatException);
      expect(
        EvaluationTask.fromJson({
          ...task,
          'qualification': <String, Object?>{},
        }).qualification,
        isEmpty,
      );
    },
  );
  test('explicit opt-in only, malformed and unknown profile refused', () {
    expect(EvaluationCommonToolProfile.fromQualification({}), isNull);
    expect(
      () => EvaluationCommonToolProfile.fromQualification({
        'common_tool_profile': 'common_seven_tool_availability_v1',
      }),
      throwsFormatException,
    );
    for (final value in [
      null,
      false,
      1,
      {},
      'other',
      'common_seven_tool_availability_v1',
    ]) {
      expect(
        () => EvaluationCommonToolProfile.fromQualification({
          'tool_availability_profile': value,
        }),
        throwsFormatException,
      );
    }
  });
  test(
    'real native registry projected before wire, scope and v1 manifest',
    () async {
      final base = _registry();
      final original = await base.build(_request());
      final registry = _profile.wrap(base);
      final surface = await registry.build(_request());
      expect(surface.modelVisibleToolNames, EvaluationCommonToolProfile.names);
      expect(surface.toManifest().version, 1);
      expect(surface.serverTools, isEmpty);
      expect(surface.aliases, isEmpty);
      expect(surface.mcpNameMap, isEmpty);
      expect(surface.kernelScope, {
        'v2_execute_code',
        'v2_patch',
        'v2_project_patch',
        'v2_read_file',
        'v2_project_read_file',
        'v2_search_files',
        'v2_project_search_files',
        'v2_web_extract_url',
        'v2_web_search',
        'v2_write_file',
        'v2_project_write_file',
      });
      for (final name in [
        'file_manage',
        'pdf_read',
        'tool_call',
        'terminal',
        'todo',
        'mcp__x',
      ]) {
        expect(surface.resolve(name), isNull);
        expect(surface.dispatchAllowed(name), isFalse);
        expect(registry.adapter(name), isNull);
      }
      expect(original.resolve('file_manage'), isNotNull);
      expect(
        jsonEncode((await base.build(_request())).toManifest().toJson()),
        jsonEncode(original.toManifest().toJson()),
      );
    },
  );
  test(
    'missing native parent tool refuses before any reasoner or dispatch',
    () async {
      final registry = _profile.wrap(_registry(codeAvailable: false));
      await expectLater(registry.build(_request()), throwsFormatException);
      expect(
        () =>
            EvaluationCommonToolProfile.requireParentSurface(ToolSurface.empty),
        throwsFormatException,
      );
      final actual = await _profile.wrap(_registry()).build(_request());
      final foreign = ToolSurface(
        tools: actual.tools,
        serverTools: const [],
        aliases: const {'foreign': 'read_file'},
      );
      expect(
        () => EvaluationCommonToolProfile.requireParentSurface(foreign),
        throwsFormatException,
      );
    },
  );
  test('private child and review whitelist stay constrained', () async {
    final registry = _profile.wrap(_registry());
    final root = await registry.build(_request());
    final child = await registry.build(
      _request(
        kind: TurnKind.child,
        privateChat: true,
        parent: root.toManifest(),
        whitelist: {'read_file'},
      ),
    );
    expect(child.modelVisibleToolNames, {'read_file'});
    expect(child.kernelScope, {'v2_read_file', 'v2_project_read_file'});
    expect(child.dispatchAllowed('write_file'), isFalse);
    final review = await registry.build(
      _request(
        kind: TurnKind.review,
        parent: root.toManifest(),
        whitelist: {'read_file'},
      ),
    );
    expect(review.modelVisibleToolNames, {'read_file'});
  });
  test(
    'child request foreign whitelist refuses rather than quietly filtering',
    () async {
      final registry = _profile.wrap(_registry());
      final root = await registry.build(_request());
      await expectLater(
        registry.build(
          _request(
            kind: TurnKind.child,
            parent: root.toManifest(),
            whitelist: {'read_file', 'terminal'},
          ),
        ),
        throwsFormatException,
      );
    },
  );
  test(
    'restore v1 exact selected schema and refusal of foreign manifest doors',
    () async {
      final registry = _profile.wrap(_registry());
      final surface = await registry.build(_request());
      final manifest = surface.toManifest();
      final restored = registry.restore(
        FrozenToolSurfaceManifest.fromJson(manifest.toJson()),
      );
      expect(
        jsonEncode(restored.toManifest().toJson()),
        jsonEncode(manifest.toJson()),
      );
      for (final mutate in <void Function(Map<String, Object?>)>[
        (m) => m['aliases'] = {'read': 'read_file'},
        (m) => m['mcpNameMap'] = {
          'hidden': {'schema': 'x'},
        },
        (m) => m['serverTools'] = [
          {'type': 'openrouter:web_search'},
        ],
        (m) => m['dispatchWhitelist'] = ['terminal'],
        (m) => ((m['tools'] as List).first as Map)['name'] = 'terminal',
        (m) => ((m['tools'] as List).first as Map)['bindingId'] =
            'direct:v2_tasks',
        (m) =>
            ((m['tools'] as List).first as Map)['kernelNames'] = ['v2_tasks'],
      ]) {
        final json = (jsonDecode(jsonEncode(manifest.toJson())) as Map)
            .cast<String, Object?>();
        mutate(json);
        expect(
          () => registry.restore(FrozenToolSurfaceManifest.fromJson(json)),
          throwsFormatException,
        );
      }
      expect(
        () => registry.restore(manifest, dispatchWhitelist: {'pdf_read'}),
        throwsFormatException,
      );
    },
  );
  test(
    'actual code RPC bridge rejects all out-of-profile doors before dispatcher',
    () async {
      final surface = await _profile.wrap(_registry()).build(_request());
      final sandbox = _Sandbox();
      final dispatcher = _Dispatcher();
      final bridge = CodeRpcBridgeImpl(
        sandbox,
        dispatcher,
        loadStdlib: () async => 'controlled',
      );
      await bridge.run(
        turn: _Turn(surface),
        executeCodeCallId: 'controlled-code',
        code: 'controlled',
      );
      expect(dispatcher.names, [
        'read_file',
        'write_file',
        'patch',
        'search_files',
        'web_extract',
        'web_search',
      ]);
      for (final entry in sandbox.replies.entries) {
        if (EvaluationCommonToolProfile.names.contains(entry.key) &&
            entry.key != 'execute_code') {
          expect(entry.value['content'], 'controlled');
        } else {
          expect(entry.value['error'], contains('Tool unavailable'));
        }
      }
    },
  );
}
