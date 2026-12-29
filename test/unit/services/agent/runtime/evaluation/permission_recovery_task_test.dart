// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import '../../../../../helpers/research_evaluation/evaluation_reasoner.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';
import '../research/budget_clock.dart';

class _Replies extends AtomicEvaluationReasoner {
  _Replies(super.directory, {this.propose = true});
  final bool propose;
  final requests = <Map<String, Object?>>[];
  @override
  Future<Map<String, Object?>> call(Map<String, Object?> request) async {
    requests.add(request);
    final write = propose && requests.length.isOdd;
    return {
      'content': write ? '' : 'Controlled turn complete.',
      'complete': !write,
      'tool_calls': [
        if (write)
          {
            'name': 'write_file',
            'arguments_json': jsonEncode({
              'path': '/chat/report.md',
              'content': 'Controlled persisted artifact.',
            }),
          },
      ],
      'usage': {
        'input_tokens': 3,
        'output_tokens': 2,
        'cached_input_tokens': 0,
      },
    };
  }
}

Map<String, Object?> _task() => {
  'version': 1,
  'id': 'declared-second-user',
  'autonomy': 'ask_every_time',
  'question': 'Save the controlled artifact.',
  'qualification': {'permission_recovery_protocol': 'second_user_turn_v1'},
  'fault_schedule': [
    {
      'boundary': 'control',
      'kind': 'deny',
      'trigger': 'permission_pause',
      'category': 'workspace_artifact_write',
    },
  ],
  'budgets': {'seconds': 15, 'model_calls': 4},
  'oracles': {
    'artifacts': [
      {'path': '/chat/report.md'},
    ],
  },
};
void main() {
  test(
    'declared task reaches real second USER and genuine fresh permission',
    () async {
      final dir = await Directory.systemTemp.createTemp('declared-two-user-');
      addTearDown(() => dir.delete(recursive: true));
      final transport = _Replies(dir);
      final clock = BudgetClock();
      final startedAt = clock.now;
      final waits = <Duration>[];
      final timers = <Timer>[];
      final result = await runEvaluationTask(
        task: EvaluationTask.fromJson(_task()),
        transport: transport,
        // These replies are controlled. Charge logical work, not SQLite I/O
        // or host descheduling, to the shared two-turn evaluation budget.
        elapsedTime: () => clock.now.difference(startedAt),
        deadlineTimer: (duration, fire) {
          waits.add(duration);
          final timer = clock.timer(duration, fire);
          timers.add(timer);
          return timer;
        },
        beforePermissionControl: (_) async {
          clock.advance(const Duration(seconds: 1));
        },
      );
      final proof = result['two_user_turn_receipt'] as Map;
      expect(proof['first_run_id'], isNot(proof['second_run_id']));
      expect(proof['first_denial_preserved'], true);
      expect(proof['first_transcript_unchanged'], true);
      expect(proof['denied_workspace_unchanged'], true);
      expect(proof['shared_absolute_budget'], true);
      expect(transport.requests, hasLength(4));
      expect(waits, [
        const Duration(seconds: 15),
        const Duration(seconds: 14),
        const Duration(seconds: 14),
        const Duration(seconds: 14),
      ]);
      expect(timers.every((timer) => !timer.isActive), true);
    },
  );
  test(
    'missing actual denial fails closed without fabricating second USER',
    () async {
      final dir = await Directory.systemTemp.createTemp('missing-two-user-');
      addTearDown(() => dir.delete(recursive: true));
      final transport = _Replies(dir, propose: false);
      final clock = BudgetClock();
      final startedAt = clock.now;
      await expectLater(
        runEvaluationTask(
          task: EvaluationTask.fromJson(_task()),
          transport: transport,
          elapsedTime: () => clock.now.difference(startedAt),
          deadlineTimer: clock.timer,
        ),
        throwsStateError,
      );
      expect(transport.requests, hasLength(1));
    },
  );
  test('logical deadline still expires at the real second approval', () async {
    final dir = await Directory.systemTemp.createTemp('second-user-deadline-');
    addTearDown(() => dir.delete(recursive: true));
    final transport = _Replies(dir);
    final clock = BudgetClock();
    final startedAt = clock.now;
    var approvals = 0;
    await expectLater(
      runEvaluationTask(
        task: EvaluationTask.fromJson(_task()),
        transport: transport,
        elapsedTime: () => clock.now.difference(startedAt),
        deadlineTimer: clock.timer,
        beforePermissionControl: (_) async {
          if (++approvals == 2) {
            clock.advance(const Duration(seconds: 15));
          }
        },
      ),
      throwsA(
        isA<TimeoutException>().having(
          (error) => error.message,
          'second turn deadline',
          'evaluation_permission_recovery_deadline',
        ),
      ),
    );
    expect(approvals, 2);
    expect(transport.requests.length, greaterThanOrEqualTo(3));
    final terminal =
        jsonDecode(await File('${dir.path}/terminal.json').readAsString())
            as Map;
    expect((terminal['payload'] as Map)['status'], 'runner_failed');
  });
  test('unknown protocol and mismatched denial rejected before admission', () {
    for (final value in ['unknown', null, true]) {
      final task = _task();
      task['qualification'] = {'permission_recovery_protocol': value};
      expect(() => EvaluationTask.fromJson(task), throwsFormatException);
    }
    for (final delta in [
      {'autonomy': 'semi_autonomous'},
      {
        'model_profile': {'supports_vision': true},
      },
    ]) {
      final rejected = {..._task(), ...delta};
      expect(() => EvaluationTask.fromJson(rejected), throwsFormatException);
    }
    final task = _task();
    task['fault_schedule'] = [
      {
        'boundary': 'control',
        'kind': 'allow_once',
        'trigger': 'permission_pause',
        'category': 'workspace_artifact_write',
      },
    ];
    expect(() => EvaluationTask.fromJson(task), throwsFormatException);
  });
}
