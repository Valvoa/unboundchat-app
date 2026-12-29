// SPDX-License-Identifier: MIT
part of 'chat_streaming_service.dart';

/// Registers startup before readonly policy/service waits can suspend it.
/// Native writes, paid dispatch and terminal cleanup are always truly joined.
final class _ChatStreamingStartupOwner {
  _ChatStreamingStartupOwner({
    required this.identity,
    required this.barrier,
    required this.generation,
    required bool Function() current,
  }) : _current = current;

  final LocalDataIdentity identity;
  final LocalDataWorkAdmissionBarrier barrier;
  final int generation;
  final bool Function() _current;
  final Completer<void> _cancelled = Completer<void>();
  final Completer<void> _done = Completer<void>();
  StreamingSession? session;
  GenerationAdmissionReservation? reservation;
  void Function()? removeCloseHook;
  Future<void>? cancellation;
  bool _admissionFailureReported = false;

  Future<void> get completed => _done.future;
  Future<void> get cancellationSignal => _cancelled.future;
  bool get isCurrent {
    if (_cancelled.isCompleted || !_current()) return false;
    try {
      barrier.requireGeneration(identity, generation);
      return true;
    } on LocalDataWorkAdmissionException catch (error, stackTrace) {
      if (!_admissionFailureReported) {
        _admissionFailureReported = true;
        AppLogger.instance.event(
          LogEvents.chatApiRequestCancelled,
          fields: {'reason': LogValue.token('startup_context_changed')},
          error: error,
          stackTrace: stackTrace,
        );
      }
      return false;
    }
  }

  void requireCurrent() {
    if (!isCurrent) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.contextChanged,
      );
    }
  }

  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
    session?.isCancelled = true;
    session?.cancelProviderRequest();
  }

  /// Only callers with no native write or dispatch may use this early exit.
  Future<T> readOnly<T>(Future<T> Function() read) async {
    requireCurrent();
    final result = await Future.any<T>([
      Future<T>.sync(read),
      _cancelled.future.then<T>((_) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.contextChanged,
        );
      }),
    ]);
    requireCurrent();
    return result;
  }

  void finish() {
    if (!_done.isCompleted) _done.complete();
  }
}
