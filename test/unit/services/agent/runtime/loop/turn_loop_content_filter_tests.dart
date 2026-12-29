// SPDX-License-Identifier: MIT
part of 'turn_loop_test.dart';

void contentFilterTests() {
  test('content filter partial write failure is diagnosed', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final rig = _Rig([
      const StreamingChunk(
        content: 'Private filtered fragment',
        finishReason: 'content_filter',
      ),
    ]);
    rig.store.failAssistantTextAppend = true;
    final outcome = await rig.start().outcome;
    expect(outcome.reason, TurnStopReason.persistenceFailed);
    expect(outcome.errorCode, AppErrorCode.agentSessionPersistFailed);
    expect(outcome.finalText, isNull);
    expect(outcome.partialText, 'Private filtered fragment');
    expect(logs.join(), contains('event=agent.runtime_session_write.failed'));
    expect(logs.join(), contains('errorCode=agent_session_persist_failed'));
    expect(logs.join(), isNot(contains('private transcript write sentinel')));
    expect(logs.join(), isNot(contains('Private filtered fragment')));
  });

  for (final text in ['', 'Private filtered fragment']) {
    for (final mode in [
      'normal',
      'tools',
      'grace',
      'research',
      'budget',
      'interrupted',
    ]) {
      test('content filter blocks $mode with ${text.length} chars', () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        const usage = TokenUsage(
          promptTokens: 17,
          completionTokens: 3,
          totalTokens: 20,
        );
        final chunk = StreamingChunk(
          content: text,
          finishReason: 'content_filter',
          usage: usage,
          toolCalls: mode == 'tools'
              ? [
                  {
                    'id': 'filtered-tool',
                    'function': {'name': 'read_file', 'arguments': '{}'},
                  },
                ]
              : null,
        );
        final rig = _Rig(
          [
            mode == 'interrupted'
                ? _Partial(chunk, error: TimeoutException('transport sentinel'))
                : chunk,
            const StreamingChunk(content: 'Must not retry'),
          ],
          specs: [readSpec],
        );
        final policy = TurnPolicy(
          maxIterations: mode == 'grace' || mode == 'research' ? 0 : 5,
          activeWorkBudget: mode == 'budget'
              ? Duration.zero
              : const Duration(minutes: 10),
        );
        final handle = mode == 'research'
            ? _startResearch(rig, policy: policy)
            : rig.start(policy: policy, fallback: fallbackModel);
        final events = <TurnEvent>[];
        final subscription = handle.events.listen(events.add);
        final outcome = await handle.outcome;
        await subscription.cancel();
        expect(outcome.reason, TurnStopReason.contentPolicy);
        expect(outcome.errorCode, AppErrorCode.providerContentPolicyViolation);
        expect(outcome.finalText, isNull);
        expect(outcome.partialText, text.isEmpty ? isNull : text);
        expect(rig.service.calls, 1);
        expect(rig.gateway.invocations, 0);
        expect(rig.gateway.modelFailures.single, isA<ModelCallFailure>());
        expect(rig.gateway.recordedUsage.single, same(usage));
        expect(events.whereType<RetryScheduled>(), isEmpty);
        expect(events.whereType<FallbackActivated>(), isEmpty);
        final assistants = rig.store.rows.where(
          (row) => row.role == SessionRole.assistant,
        );
        if (text.isEmpty) {
          expect(assistants, isEmpty);
        } else {
          expect(assistants.single.text, text);
          expect(assistants.single.display.outcome, SessionToolOutcome.denied);
        }
        expect(logs.join(), contains('event=agent.orchestrator_run.degraded'));
        expect(
          logs.join(),
          contains('errorCode=provider_content_policy_violation'),
        );
        expect(logs.join(), isNot(contains('Private filtered fragment')));
      });
    }
  }
}
