// SPDX-License-Identifier: MIT
import 'package:test/test.dart';

import '_harness/scorecard.dart';

void main() {
  BenchScoreRow row({
    bool machinePass = true,
    List<String> failures = const [],
    String verdict = 'pass',
    double? costUsd = 0.01,
  }) => BenchScoreRow(
    id: 'fake-task',
    family: 'files',
    machinePass: machinePass,
    machineFailures: failures,
    notes: const [],
    judgeScoreAvg: verdict == 'fail' ? 1 : 5,
    verdict: verdict,
    promptTokens: 0,
    completionTokens: 0,
    costUsd: costUsd,
    wallMs: 0,
    iterations: 0,
  );

  test('machine-check failure fails its task and keeps its row', () {
    final scorecard = BenchScorecard();
    expect(
      () => scorecard.recordOutcome(
        row(machinePass: false, failures: ['Missing artifact.']),
      ),
      throwsA(
        isA<TestFailure>().having(
          (failure) => failure.message,
          'message',
          contains('Missing artifact.'),
        ),
      ),
    );
    expect(scorecard.rows, hasLength(1));
  });

  test('cost ceiling overrun fails its task', () {
    final scorecard = BenchScorecard();
    expect(
      () => scorecard.recordOutcome(
        row(
          machinePass: false,
          failures: ['Cost \$0.600000 exceeded ceiling \$0.50.'],
          costUsd: 0.60,
        ),
      ),
      throwsA(
        isA<TestFailure>().having(
          (failure) => failure.message,
          'message',
          contains('exceeded ceiling'),
        ),
      ),
    );
    expect(scorecard.rows.single.costUsd, 0.60);
  });

  test('judge failure is recorded without failing the task', () {
    final scorecard = BenchScorecard();
    scorecard.recordOutcome(row(verdict: 'fail'));
    expect(scorecard.rows.single.verdict, 'fail');
  });

  test('harness exception fails its task after recording the row', () {
    final scorecard = BenchScorecard();
    expect(
      () => scorecard.recordOutcome(
        row(
          machinePass: false,
          failures: ['Harness/run error: StateError'],
          verdict: 'not_run',
        ),
      ),
      throwsA(
        isA<TestFailure>().having(
          (failure) => failure.message,
          'message',
          contains('Harness/run error: StateError'),
        ),
      ),
    );
    expect(scorecard.rows.single.machinePass, isFalse);
    expect(scorecard.rows.single.verdict, 'not_run');
  });
}
