// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../api/openrouter/model_retry_scope.dart';
import '../../../api/streaming_chunk.dart';
import '../../../logging/log_events.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_fields.dart';
import '../research/turn_work_budget.dart';

/// A timeout with unknown upstream outcome, rather than a provider rejection.
class ModelStalledException extends TimeoutException {
  ModelStalledException() : super('Model made no useful progress in time.');
}

/// One paid attempt, with useful-progress and absolute deadlines.
///
/// Transport heartbeats and usage alone cannot extend the progress deadline.
/// Subscription is scoped so nested provider retries cannot multiply attempts.
Stream<StreamingChunk> modelAttemptStream(
  Stream<StreamingChunk> Function() source, {
  required CancelToken cancelToken,
  required Future<void> cancelled,
  void Function()? onProgress,
  void Function(int)? onReasoningTokens,
  TurnWorkBudget? workBudget,
  bool joinCancellation = false,
}) {
  late StreamController<StreamingChunk> output;
  StreamSubscription<StreamingChunk>? subscription;
  Timer? idle;
  Timer? total;
  StreamSubscription<bool>? waits;
  final sourceFinished = Completer<void>();
  final started = workBudget?.active ?? Duration.zero;
  var lastProgress = started;
  var ended = false;

  void stopTimers() {
    idle?.cancel();
    total?.cancel();
  }

  void expire() {
    if (ended) return;
    ended = true;
    stopTimers();
    // Abort transport before delivering the timeout. Do not wait indefinitely
    // for a provider generator that refuses to finish its cancellation.
    cancelToken.cancel('model_stalled');
    output.addError(ModelStalledException());
    unawaited(output.close());
  }

  void armTimers() {
    stopTimers();
    if (ended || workBudget?.waitingForUser == true) return;
    final active = workBudget?.active ?? Duration.zero;
    final idleLeft = const Duration(seconds: 90) - (active - lastProgress);
    final totalLeft = const Duration(minutes: 5) - (active - started);
    idle = Timer(idleLeft.isNegative ? Duration.zero : idleLeft, expire);
    total = Timer(totalLeft.isNegative ? Duration.zero : totalLeft, expire);
  }

  void progress() {
    if (ended) return;
    lastProgress = workBudget?.active ?? Duration.zero;
    if (workBudget != null) {
      armTimers();
      return;
    }
    idle?.cancel();
    idle = Timer(const Duration(seconds: 90), expire);
  }

  void usefulProgress() {
    onProgress?.call();
    progress();
  }

  output = StreamController<StreamingChunk>(
    onListen: () {
      progress();
      if (workBudget == null) total = Timer(const Duration(minutes: 5), expire);
      waits = workBudget?.userWaitChanges.listen((_) => armTimers());
      cancelled.then((_) async {
        if (ended) return;
        ended = true;
        stopTimers();
        cancelToken.cancel();
        if (joinCancellation) {
          // Stop fences output at once, but retains the dispatched provider's
          // owner while transport finishes. A broken provider gets a bounded
          // cleanup window; it cannot keep Stop or account cutover hung.
          await boundedOr<void>(
            sourceFinished.future,
            fallback: null,
            within: const Duration(seconds: 5),
            onFailure: LogEvents.apiProviderDegraded,
          );
        }
        output.addError(const ModelAttemptCancelled());
        unawaited(output.close());
      });
      try {
        subscription = ModelRetryScope.run(
          () => source().listen(
            (chunk) {
              if (ended) return;
              if ((chunk.content?.isNotEmpty ?? false) ||
                  (chunk.reasoning?.isNotEmpty ?? false) ||
                  (chunk.toolCallStarted?.isNotEmpty ?? false) ||
                  (chunk.toolCalls?.isNotEmpty ?? false)) {
                usefulProgress();
              }
              output.add(chunk);
            },
            onError: (Object error, StackTrace stack) {
              AppLogger.instance.event(
                error is TimeoutException
                    ? LogEvents.agentRuntimeObservationTimedOut
                    : LogEvents.agentRuntimeObservationDegraded,
                fields: asyncFailureFields(
                  error,
                  source: 'model_attempt_stream',
                  operation: 'model_attempt_stream',
                  category: 'agent',
                ),
              );

              if (!ended) output.addError(error, stack);
            },
            onDone: () {
              if (!sourceFinished.isCompleted) sourceFinished.complete();
              if (ended) return;
              ended = true;
              stopTimers();
              unawaited(output.close());
            },
          ),
          toolDelta: usefulProgress,
          reasoningTokens: onReasoningTokens,
        );
      } catch (error, stack) {
        ended = true;
        stopTimers();
        // A synchronous setup failure has no provider-owned error record.
        // Forward it as well, so the runner settles and traces this attempt.
        AppLogger.instance.event(
          LogEvents.apiProviderFailed,
          fields: {
            ...failureReasonFields(
              error,
              fallbackCode: AppErrorCode.providerApiError,
            ),
            'operation': LogValue.token('model_stream_start'),
          },
        );
        output.addError(error, stack);
        unawaited(output.close());
      }
    },
    onCancel: () {
      ended = true;
      stopTimers();
      unawaited(waits?.cancel());
      final active = subscription;
      if (active != null) {
        unawaited(
          boundedOr<void>(
            active.cancel(),
            fallback: null,
            within: const Duration(seconds: 5),
            onFailure: LogEvents.apiProviderDegraded,
            fields: const {},
          ),
        );
      }
    },
  );
  return output.stream;
}

/// Internal cancellation signal; the runner retains its public failure kind.
class ModelAttemptCancelled implements Exception {
  const ModelAttemptCancelled();
}
