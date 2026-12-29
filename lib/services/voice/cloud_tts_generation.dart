// SPDX-License-Identifier: MIT
part of 'cloud_tts_service.dart';

/// One read-aloud request. Cancellation and progress belong to this request,
/// so a stale message widget cannot cancel or overwrite a replacement.
final class CloudTtsGeneration {
  CloudTtsGeneration._(this._owner, this._previous);

  final CloudTtsService _owner;
  CloudTtsGeneration? _previous;
  Future<void>? _predecessorJoin;
  Future<void>? _settlement;
  final CancelToken _cancelToken = CancelToken();
  final Completer<void> _done = Completer<void>();
  int? _graph;
  bool _started = false;
  bool _settled = false;
  double _progress = 0;

  bool get isCurrent => _owner._isCurrent(this);
  bool get isCancelled => _cancelToken.isCancelled;
  bool get isGenerating => _started && !_settled && !isCancelled;
  double get progressPercent => isGenerating ? _progress : 0;
  Future<void> get completed => _done.future;

  /// Cancels only this generation. Already dispatched provider work remains
  /// joined until it settles, including its paid-generation metadata.
  void cancel() {
    if (!isCancelled) _cancelToken.cancel('speech_cancelled');
    _owner._cancelOwnedLocalSpeech(this);
    if (!_started) {
      unawaited(
        _settle().catchError((Object error, StackTrace stack) {
          AppLogger.instance.event(
            LogEvents.uiCloudSpeechGenerateFailed,
            error: error,
            stackTrace: stack,
          );
        }),
      );
    }
  }

  /// Drop only a predecessor whose actual completion was successfully joined.
  Future<void> _joinPrevious() => _predecessorJoin ??= () async {
    await _previous?.completed;
    _previous = null;
  }();

  Future<void> _settle() => _settlement ??= () async {
    // A cancelled, never-started intermediary still owns its predecessor.
    // Completing it early would let the next request overtake that effect.
    await _joinPrevious();
    _settled = true;
    _progress = 0;
    if (!_done.isCompleted) _done.complete();
  }();
}

final class _CloudTtsCancelled implements Exception {
  const _CloudTtsCancelled();
}
