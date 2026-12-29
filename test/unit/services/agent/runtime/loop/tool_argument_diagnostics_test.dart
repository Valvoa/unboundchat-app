// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/tools/tool_models.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

const _inventedName = 'patient_alice_tool';

Iterable<String> _localRejections(List<String> lines) => lines.where(
  (line) => line.contains('event=${LogEvents.agentToolArgumentsDegraded.id}'),
);

Iterable<Map<String, dynamic>> _queuedRejections(AnalyticsService sink) => sink
    .pendingLogsForTesting
    .where((row) => row['event'] == LogEvents.agentToolArgumentsDegraded.id)
    .map((row) => row['fields'] as Map<String, dynamic>);

Future<TurnStopReason?> _send(
  ResearchEvaluationHarness harness,
  int chat,
) async {
  await harness.facade.send(
    RuntimeSendRequest(
      conversationId: chat,
      isNewConversation: false,
      text: 'Controlled invalid call.',
      model: evaluationModel,
      identity: harness.db.localDataIdentity,
    ),
  );
  final result = await harness.facade
      .watchTurn(chat)
      .firstWhere((state) => !state.active && state.lastStopReason != null)
      .timeout(const Duration(seconds: 5));
  return result.lastStopReason;
}

class _TimedOutSandbox extends Fake implements AgentCodeRpcSandbox {
  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) async => CodeRunResult.timedOut(request.timeoutMs);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AnalyticsService sink;
  late List<String> logs;
  setUp(() async {
    logs = [];
    final previous = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = previous);

    SharedPreferences.setMockInitialValues({
      AnalyticsService.enabledPreferenceKey: true,
      'analytics_enabled_explicit': true,
    });
    sink = AnalyticsService(
      emitRemotely: true,
      authBootstrap: () async => null,
    );
    addTearDown(sink.dispose);
    await sink.initialize();
    final logger = AppLogger.instance;
    logger.installRemoteSink(sink);
    addTearDown(logger.clearRemoteSink);
  });

  group('wire argument rejections', () {
    void expectRejection(
      String name,
      Object arguments, {
      required Object Function(Map<String, dynamic>) decode,
      required Matcher failure,
      required String label,
      required String code,
      required String root,
      required int rawLength,
    }) {
      final call = <String, dynamic>{
        'id': 'bad-call',
        'type': 'function',
        'function': {'name': name, 'arguments': arguments},
      };
      expect(() => decode(call), throwsA(failure));
      final rejections = _queuedRejections(sink);
      expect(rejections, hasLength(1));
      final fields = rejections.single;
      expect(fields['tool'], label);
      expect(fields['errorCode'], code);
      expect(fields['rootType'], root);
      expect(fields['rawLength'], '$rawLength');
      expect(fields.values.join(' '), isNot(contains('secret')));
      if (name == _inventedName) {
        final local = _localRejections(logs);
        expect(local, hasLength(1));
        expect(local.single, isNot(contains(_inventedName)));
        expect(local.single, contains('tool=unknown_tool'));
      }
    }

    List<Map<String, dynamic>> decodeCompleted(Map<String, dynamic> call) =>
        requireCompletedFunctionToolCalls([call]);

    const labels = {
      'tasks': 'tasks',
      'todo': 'todo_list',
      'TASKS': 'unknown_tool',
      'TODO': 'unknown_tool',
      _inventedName: 'unknown_tool',
      'mcp__srv__tool': 'unknown_tool',
      'model': 'unknown_tool',
      ' tasks ': 'unknown_tool',
    };
    for (final MapEntry(key: name, value: label) in labels.entries) {
      test('legacy malformed JSON labels "$name" as $label', () {
        expectRejection(
          name,
          '{broken',
          decode: ToolCall.fromJson,
          failure: isA<FormatException>(),
          label: label,
          code: 'invalid_json',
          root: 'malformed',
          rawLength: 7,
        );
      });
      test('streamed malformed JSON labels "$name" as $label', () {
        expectRejection(
          name,
          '{broken',
          decode: decodeCompleted,
          failure: isA<InvalidCompletedFunctionToolCalls>(),
          label: label,
          code: 'invalid_json',
          root: 'malformed',
          rawLength: 7,
        );
      });
      test('streamed invalid encoding labels "$name" as $label', () {
        expectRejection(
          name,
          const ['secret'],
          decode: decodeCompleted,
          failure: isA<InvalidCompletedFunctionToolCalls>(),
          label: label,
          code: 'invalid_argument_encoding',
          root: 'array',
          rawLength: 10,
        );
      });
      test('streamed non-object JSON array root labels "$name" as $label', () {
        expectRejection(
          name,
          '[]',
          decode: decodeCompleted,
          failure: isA<InvalidCompletedFunctionToolCalls>(),
          label: label,
          code: 'invalid_arguments',
          root: 'array',
          rawLength: 2,
        );
      });
      test('streamed non-object JSON string root labels "$name" as $label', () {
        expectRejection(
          name,
          '"secret"',
          decode: decodeCompleted,
          failure: isA<InvalidCompletedFunctionToolCalls>(),
          label: label,
          code: 'invalid_arguments',
          root: 'string',
          rawLength: 8,
        );
      });
    }
    test('legacy invalid JSON root labels tasks', () {
      expectRejection(
        'tasks',
        '"secret"',
        decode: ToolCall.fromJson,
        failure: isA<TypeError>(),
        label: 'tasks',
        code: 'invalid_arguments',
        root: 'string',
        rawLength: 8,
      );
      final local = _localRejections(logs);
      expect(local, hasLength(1));
      expect(local.single, isNot(contains('secret')));
    });
  });
  final cases = <(String, String, String, String)>[
    (
      'delegate_task',
      '{"tasks":"secret"}',
      'tasks.string',
      'invalid_arguments',
    ),
    (
      'delegate_task',
      '{"tasks":["secret"]}',
      'tasks.item.string',
      'invalid_arguments',
    ),
    (
      'delegate_task',
      '{"tasks":[{"task":"secret"}]}',
      'tasks.item.task.string',
      'tool_result_error',
    ),
    (
      'tasks',
      '{"operations":["secret"]}',
      'operations.item.string',
      'invalid_arguments',
    ),
    (
      'tasks',
      '{  "patient_alice_hiv_positive": "secret"  }',
      'other.string',
      'invalid_arguments',
    ),
    ('tasks', '"secret"', 'rootType=string', 'invalid_arguments'),
    ('tasks', '{broken', 'rootType=malformed', 'invalid_json'),
    (
      'todo_list',
      '{"todos":[{"id":17,"content":"secret"}]}',
      'todos.item.id.number',
      'tool_argument_decode_failed',
    ),
    ('execute_code', '{"code":"console.log(1)"}', 'timeout', 'none'),
  ];
  for (final entry in cases) {
    test(
      entry.$4 == 'none'
          ? 'timeout is unknown and emits no rejection'
          : 'rejected ${entry.$1} ${entry.$3} emits one shape event',
      () async {
        var calls = 0;
        final h = await ResearchEvaluationHarness.create(
          root: await Directory('build').createTemp('argument-rejection-'),
          runId: 'argument-rejection',
          codeSandbox: entry.$4 == 'none' ? _TimedOutSandbox() : null,
          reasoner: (_) async => {
            'content': calls++ == 0 ? '' : 'Done',
            'complete': calls > 1,
            'tool_calls': [
              if (calls == 1)
                {
                  'id': 'bad-call',
                  'name': entry.$1,
                  'arguments_json': entry.$2,
                },
            ],
            'usage': {
              'input_tokens': 1,
              'output_tokens': 1,
              'cached_input_tokens': 0,
            },
          },
        );
        addTearDown(h.close);
        final chat = await h.createChat();
        expect(
          await _send(h, chat),
          TurnStopReason.completed,
          reason: logs.join('\n'),
        );
        final events = _localRejections(logs);
        if (entry.$4 == 'none') {
          expect(events, isEmpty);
          return;
        }
        expect(events, hasLength(1));
        if (entry.$3.startsWith('rootType=')) {
          final queued = _queuedRejections(sink);
          expect(queued, hasLength(1));
          expect(queued.single['tool'], entry.$1);
        } else {
          expect(events.single, contains('tool=${entry.$1}'));
        }
        expect(events.single, contains(entry.$3));
        expect(events.single, contains('errorCode=${entry.$4}'));
        expect(events.single, contains('rawLength=${entry.$2.length}'));
        expect(events.single, isNot(contains('secret')));
        expect(events.single, isNot(contains('patient_alice_hiv_positive')));
        if (entry.$3 == 'tasks.item.task.string') {
          expect(
            events.single,
            contains('missingRequired=root.tasks.item.goal'),
          );
        }
      },
    );
  }

  test(
    'malformed JSON for a registered non-built-in logs unknown_tool',
    () async {
      const name = 'fixture_task_lookup';
      const schema = <String, Object?>{
        'type': 'function',
        'function': {
          'name': name,
          'description': 'Synthetic task lookup',
          'parameters': {'type': 'object', 'properties': <String, Object?>{}},
        },
      };
      RuntimeToolSpec? activeSpec;
      var calls = 0;
      final h = await ResearchEvaluationHarness.create(
        runId: 'registered-argument-rejection',
        beforeReasonerRequest: (_, turn) async {
          if (calls != 0) return;
          final surface = turn!.scope.surface;
          final tasks = surface.resolve('tasks')!;
          // Register on the active fixture surface before the provider decodes.
          surface.tools.add(
            RuntimeToolSpec(
              name: name,
              functionSchema: schema,
              binding: tasks.binding,
              parallelClass: tasks.parallelClass,
              effectClass: tasks.effectClass,
              kernelNames: tasks.kernelNames,
              familyId: tasks.familyId,
            ),
          );
          activeSpec = surface.resolve(name);
        },
        reasoner: (_) async {
          final malformed = calls++ == 0;
          return {
            'content': malformed ? '' : 'Done',
            'complete': !malformed,
            'tool_calls': [
              if (malformed)
                {'id': 'bad-call', 'name': name, 'arguments_json': '{broken'},
            ],
          };
        },
      );
      addTearDown(h.close);
      final chat = await h.createChat();
      expect(await _send(h, chat), TurnStopReason.completed);

      expect(activeSpec?.name, name);
      final queued = _queuedRejections(sink);
      expect(queued, hasLength(1));
      expect(queued.single['tool'], 'unknown_tool');
      expect(queued.single['errorCode'], 'invalid_json');
      final local = _localRejections(logs);
      expect(local, hasLength(1));
      expect(local.single, contains('tool=unknown_tool'));
      expect(local.single, isNot(contains(name)));
    },
  );
}
