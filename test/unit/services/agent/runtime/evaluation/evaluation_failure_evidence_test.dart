// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import '../../../../../helpers/controlled_deadline_clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import '../../../../../helpers/research_evaluation/evaluation_failure_evidence.dart';
import '../../../../../helpers/research_evaluation/evaluation_reasoner.dart';
import '../../../../../helpers/research_evaluation/evaluation_task.dart';
import '../../../../../helpers/research_evaluation/research_evaluation_harness.dart';

class _WriteThenHoldReasoner extends AtomicEvaluationReasoner {
  _WriteThenHoldReasoner(super.directory);
  final pending = Completer<Map<String, Object?>>();
  final waitingAfterWrite = Completer<void>();
  int calls = 0;

  @override
  Future<Map<String, Object?>> call(Map<String, Object?> request) async {
    calls++;
    if (calls > 1) {
      waitingAfterWrite.complete();
      return pending.future;
    }
    return {
      'content': '',
      'complete': false,
      'tool_calls': [
        {
          'name': 'write_file',
          'arguments_json': jsonEncode({
            'path': '/chat/report.md',
            'content': 'actual saved tool output before deadline',
          }),
        },
      ],
      'usage': {
        'input_tokens': 10,
        'output_tokens': 5,
        'cached_input_tokens': 0,
      },
    };
  }
}

void main() {
  test(
    'whole-run deadline archives actual tool write before teardown',
    () async {
      final directory = await Directory.systemTemp.createTemp('failed-run-');
      final transport = _WriteThenHoldReasoner(directory);
      addTearDown(() async {
        if (!transport.pending.isCompleted) {
          transport.pending.complete({
            'content': 'retired controlled transport',
            'complete': true,
            'tool_calls': [],
          });
        }
        await directory.delete(recursive: true);
      });
      final task = EvaluationTask.fromJson({
        'version': 1,
        'id': 'failed-run-artifact-retention',
        'question': 'Controlled deadline qualification.',
        'budgets': {'seconds': 30, 'model_calls': 2},
        'oracles': {
          'artifacts': [
            {'path': '/chat/report.md'},
          ],
        },
      });
      final deadlineClock = ControlledDeadlineClock();
      late Duration remainingBudget;
      final observed = expectLater(
        runEvaluationTask(
          task: task,
          transport: transport,
          deadlineTimer: (remaining, fire) {
            remainingBudget = remaining;
            return deadlineClock.timer(remaining, fire);
          },
        ),
        throwsA(
          isA<TimeoutException>().having(
            (e) => e.message,
            'whole-run deadline',
            'evaluation_task_deadline',
          ),
        ),
      );
      // Expire only after the real write and the next model request. A loaded
      // CPU cannot turn this into a test of a timeout during database setup.
      await transport.waitingAfterWrite.future.timeout(
        const Duration(seconds: 60),
      );
      deadlineClock.elapse(remainingBudget);
      await observed;
      expect(transport.calls, 2);
      final terminal =
          jsonDecode(
                await File('${directory.path}/terminal.json').readAsString(),
              )
              as Map;
      final payload = terminal['payload'] as Map;
      expect(payload['status'], 'runner_failed');
      expect((payload['runtime_settlement'] as Map)['status'], 'stop_applied');
      final partial = payload['partial_evidence'] as Map;
      expect(partial['whole_original_question_completed'], false);
      expect(partial['model_requests'], 2);
      expect(partial['completed_model_calls'], 1);
      final bytes = utf8.encode('actual saved tool output before deadline');
      expect(
        await File('${directory.path}/partial-artifact-0.bin').readAsBytes(),
        bytes,
      );
      final artifact = (partial['artifacts'] as List).single as Map;
      expect(artifact['status'], 'captured');
      expect(artifact['sha256'], sha256.convert(bytes).toString());
    },
  );

  test(
    'failed workflow retains exact saved bytes without qualifying completion',
    () async {
      final output = await Directory.systemTemp.createTemp('failed-evidence-');
      final harness = await ResearchEvaluationHarness.create(
        runId: 'failure-evidence',
        reasoner: (_) async => throw StateError('no_model_inference'),
      );
      addTearDown(() async {
        await harness.close();
        await output.delete(recursive: true);
      });
      final chat = await harness.createChat();
      final bytes = Uint8List.fromList(
        utf8.encode('saved before a bounded failure'),
      );
      await harness.files.writeBytes(
        WorkspaceScopeBinding(conversationId: chat),
        WorkspacePath.parse('/chat/report.md'),
        bytes,
        actor: WorkspaceActor.user,
        mimeType: 'text/markdown',
      );
      final result = await retainEvaluationFailureEvidence(
        harness: harness,
        chat: chat,
        artifacts: [
          {'path': '/chat/report.md'},
          {'path': '/chat/absent.md'},
          {'path': '/project/protected.md'},
        ],
        output: output,
      );
      expect(result['whole_original_question_completed'], isFalse);
      final artifacts = result['artifacts'] as List;
      expect(artifacts[0]['sha256'], sha256.convert(bytes).toString());
      expect(artifacts[1]['status'], 'absent');
      expect(artifacts[2]['status'], 'invalid_scope');
      expect(
        await File('${output.path}/partial-artifact-0.bin').readAsBytes(),
        bytes,
      );
      final again = await retainEvaluationFailureEvidence(
        harness: harness,
        chat: chat,
        artifacts: [
          {'path': '/chat/report.md'},
        ],
        output: output,
      );
      expect((again['artifacts'] as List).single['status'], 'output_exists');
      expect(harness.model.requests, isEmpty);
    },
  );
}
