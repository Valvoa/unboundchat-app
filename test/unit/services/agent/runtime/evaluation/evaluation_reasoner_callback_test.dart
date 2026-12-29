// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';

import '../../../../../helpers/research_evaluation/evaluation_reasoner.dart';

void main() {
  test('callback settlement joins the cancelled request loser', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final cancellation = CancelToken();
    final model = EvaluationModelService(
      runId: 'controlled-callback-retirement',
      reasoner: (_) async {
        entered.complete();
        await release.future;
        return {
          'content': 'Controlled late callback.',
          'complete': true,
          'tool_calls': [],
          'usage': {
            'input_tokens': 7,
            'output_tokens': 2,
            'cached_input_tokens': 0,
          },
        };
      },
    );
    final request = expectLater(
      model
          .streamMessage(
            modelId: 'controlled',
            messages: [],
            cancelToken: cancellation,
          )
          .drain<void>(),
      throwsA(isA<AgentRunCancelledException>()),
    );
    try {
      await entered.future;
      cancellation.cancel();
      await request;
      var settled = false;
      final joining = model.settleReasonerCallbacks().then(
        (_) => settled = true,
      );
      // Yield once to run an incorrectly empty join. Readiness is controlled by
      // release, so this assertion does not depend on a wall-clock delay.
      await Future<void>.delayed(Duration.zero);
      expect(settled, false);
      expect(model.usageReceipts, isEmpty);
      release.complete();
      await joining;
      expect(settled, true);
      expect(model.usageReceipts, isEmpty);
    } finally {
      if (!release.isCompleted) release.complete();
      await request;
      await model.settleReasonerCallbacks();
    }
  });
}
