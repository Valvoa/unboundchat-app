// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/provider/model_attempt_stream.dart';
import 'package:unboundchat/services/api/openrouter/model_retry_scope.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_response_decoder.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/research/turn_work_budget.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';
import '../../../../../helpers/service_failure_logs.dart';

class _ClockScope extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  @override
  final token = AgentRunCancellationToken(runId: 1, syncId: 'clock');
  @override
  AgentRunTrace get trace => const NoopAgentRunTrace();
  @override
  TurnKind get kind => TurnKind.live;
  @override
  UnifiedModel get model => const UnifiedModel(
    id: 'test',
    name: 'Test',
    provider: ApiProviderType.openRouter,
  );
  @override
  ToolSurface get surface => ToolSurface.empty;
}

void main() {
  test('provider stream errors are logged before forwarding', () async {
    final failureLogs = captureServiceFailureLogs();
    final error = StateError('private-failure-content');
    await expectLater(
      modelAttemptStream(
        () => Stream<StreamingChunk>.error(error),
        cancelToken: CancelToken(),
        cancelled: Completer<void>().future,
      ).drain<void>(),
      throwsA(same(error)),
    );
    expectServiceFailureLog(
      failureLogs,
      event: 'agent.runtime_observation.degraded',
      source: 'model_attempt_stream',
    );
  });

  testWidgets('five minute attempt cap pauses without resetting on user wait', (
    tester,
  ) async {
    final budget = TurnWorkBudget.begin(
      _ClockScope(),
      TurnPolicy.live,
      now: tester.binding.clock.now,
    );
    final source = StreamController<StreamingChunk>();
    final errors = <Object>[];
    var done = false;
    modelAttemptStream(
      () => source.stream,
      cancelToken: CancelToken(),
      cancelled: Completer<void>().future,
      workBudget: budget,
    ).listen((_) {}, onError: errors.add, onDone: () => done = true);
    await tester.pump(const Duration(minutes: 1));
    source.add(const StreamingChunk(reasoning: 'Working'));
    await tester.pump();
    budget.userWait('approval');
    await tester.pump(const Duration(hours: 24));
    expect(done, isFalse);
    budget.userWait(null);
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(minutes: 1));
      source.add(const StreamingChunk(reasoning: 'Working'));
      await tester.pump();
    }
    await tester.pump(const Duration(seconds: 59));
    expect(done, isFalse);
    await tester.pump(const Duration(seconds: 1));
    expect(done, isTrue);
    expect(errors.single, isA<ModelStalledException>());
    unawaited(source.close());
    budget.end(TurnStopReason.cancelled);
    await tester.pump();
  });

  for (final failLate in [false, true]) {
    testWidgets('joined Stop fences late provider output; error=$failLate', (
      tester,
    ) async {
      final cancelled = Completer<void>();
      final source = StreamController<StreamingChunk>();
      final token = CancelToken();
      final chunks = <StreamingChunk>[];
      final errors = <Object>[];
      var done = false;
      modelAttemptStream(
        () => source.stream,
        cancelToken: token,
        cancelled: cancelled.future,
        joinCancellation: true,
      ).listen(chunks.add, onError: errors.add, onDone: () => done = true);
      await tester.pump();
      cancelled.complete();
      await tester.pump();
      expect(token.isCancelled, isTrue);
      expect(done, isFalse);
      source.add(const StreamingChunk(content: 'Late unproven answer'));
      if (failLate) source.addError(StateError('Late provider error'));
      unawaited(source.close());
      await tester.pump();
      expect(done, isTrue);
      expect(chunks, isEmpty);
      expect(errors.single, isA<ModelAttemptCancelled>());
    });
  }

  testWidgets('joined Stop is bounded for a provider that never closes', (
    tester,
  ) async {
    final cancelled = Completer<void>();
    final source = StreamController<StreamingChunk>();
    final errors = <Object>[];
    var done = false;
    modelAttemptStream(
      () => source.stream,
      cancelToken: CancelToken(),
      cancelled: cancelled.future,
      joinCancellation: true,
    ).listen((_) {}, onError: errors.add, onDone: () => done = true);
    cancelled.complete();
    await tester.pump();
    expect(done, isFalse);
    await tester.pump(const Duration(seconds: 5));
    expect(done, isTrue);
    expect(errors.single, isA<ModelAttemptCancelled>());
    unawaited(source.close());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets(
    'argument deltas keep a tool-only stream alive without dispatching tools',
    (tester) async {
      final cancel = CancelToken();
      final decoder = OpenRouterResponseDecoder();
      final chunks = <StreamingChunk>[];
      final errors = <Object>[];
      Timer? sender;
      var delivered = 0;
      final stream = modelAttemptStream(
        () {
          expect(ModelRetryScope.callerOwnsRetries, isTrue);
          final source = StreamController<StreamingChunk>();
          source.onCancel = () => sender?.cancel();
          sender = Timer.periodic(const Duration(seconds: 70), (_) {
            final chunk = decoder.decode({
              'choices': [
                {
                  'delta': {
                    'tool_calls': [
                      {
                        'index': 0,
                        'function': {'arguments': delivered++ == 0 ? '{' : ' '},
                      },
                    ],
                  },
                },
              ],
            });
            if (chunk != null) source.add(chunk);
          });
          return source.stream;
        },
        cancelToken: cancel,
        cancelled: Completer<void>().future,
      );
      final subscription = stream.listen(chunks.add, onError: errors.add);
      await tester.pump(const Duration(seconds: 299));
      await tester.pump();
      expect(delivered, 4);
      expect(cancel.isCancelled, isFalse);
      expect(errors, isEmpty);
      expect(chunks.where((c) => c.hasToolCalls), isEmpty);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(cancel.isCancelled, isTrue);
      expect(errors.single, isA<ModelStalledException>());
      unawaited(subscription.cancel());
      await tester.pump();
      expect(sender!.isActive, isFalse);
    },
  );

  test(
    'provider usage retains reasoning tokens beside the shared chunk',
    () async {
      int? reasoning;
      final decoder = OpenRouterResponseDecoder();
      await modelAttemptStream(
        () async* {
          yield decoder.decode({
            'usage': {
              'prompt_tokens': 20,
              'completion_tokens': 8,
              'completion_tokens_details': {'reasoning_tokens': 6},
            },
          })!;
        },
        cancelToken: CancelToken(),
        cancelled: Completer<void>().future,
        onReasoningTokens: (count) => reasoning = count,
      ).drain<void>();
      expect(reasoning, 6);
    },
  );

  test('synchronous provider setup errors reach the stream owner', () async {
    final logs = captureServiceFailureLogs();
    await expectLater(
      modelAttemptStream(
        () => throw StateError('private-failure-content'),
        cancelToken: CancelToken(),
        cancelled: Completer<void>().future,
      ).drain<void>(),
      throwsStateError,
    );
    final failure = logs.singleWhere(
      (line) => line.contains('event=api.provider.failed'),
    );
    expect(failure, contains('reason=invalid_state'));
    expect(failure, contains('errorCode=operation_invalid_state'));
    expect(failure, isNot(contains('private-failure-content')));
  });

  testWidgets('cancellation ends a silent source at once', (tester) async {
    final cancelled = Completer<void>();
    final token = CancelToken();
    var done = false;
    final errors = <Object>[];
    modelAttemptStream(
      () => StreamController<StreamingChunk>().stream,
      cancelToken: token,
      cancelled: cancelled.future,
    ).listen((_) {}, onError: errors.add, onDone: () => done = true);
    await tester.pump();
    cancelled.complete();
    await tester.pump();
    expect(done, isTrue);
    expect(errors.single, isA<ModelAttemptCancelled>());
    expect(token.isCancelled, isTrue);
  });
}
