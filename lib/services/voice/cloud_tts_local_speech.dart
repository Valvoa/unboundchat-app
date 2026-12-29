// SPDX-License-Identifier: MIT
part of 'cloud_tts_service.dart';

final class _CloudLocalSpeech {
  _CloudLocalSpeech(this.owner, this.service);

  final CloudTtsGeneration owner;
  final TextToSpeechService service;
  final Completer<void> done = Completer<void>();
  void Function()? removeCloseHook;
  Timer? poll;
  Future<void>? stopping;

  void settle() {
    poll?.cancel();
    removeCloseHook?.call();
    if (!done.isCompleted) done.complete();
  }
}

extension on CloudTtsService {
  Future<void> _queueLocal(Future<void> Function() effect) {
    final work = _localTail.then((_) => effect());
    // The returned future preserves the caller's error. The tail observes it
    // and keeps subsequent owned cleanup serialized.
    _localTail = work.catchError((Object error, StackTrace stack) {
      AppLogger.instance.event(
        LogEvents.uiDeviceSpeechDegraded,
        fields: {'phase': LogValue.token('owned_effect')},
        error: error,
        stackTrace: stack,
      );
    });
    return work;
  }

  Future<void> _startOwnedLocalSpeech(
    String text,
    CloudTtsGeneration owner,
  ) async {
    if (text.isEmpty || !owner.isCurrent) return;
    final previous = _localSpeech;
    if (previous != null) await _stopLocal(previous);
    if (!owner.isCurrent) return;
    final local = _CloudLocalSpeech(
      owner,
      _ref.read(textToSpeechServiceProvider),
    );
    final lease = _admission.acquire(_identity);
    try {
      _admission.requireGeneration(_identity, owner._graph!);
      local.removeCloseHook = _admission.addCloseHook(() {
        owner.cancel();
        return _stopLocal(local);
      });
      _localSpeech = local;
    } finally {
      lease.release();
    }
    try {
      await _queueLocal(() async {
        if (!owner.isCurrent) return;
        await local.service.speak(text);
        // Cancellation during native initialization can still finish starting
        // speech. Its queued stop joins that start before any replacement.
        if (!owner.isCurrent) return;
        local.poll = Timer.periodic(const Duration(milliseconds: 250), (_) {
          if (!local.service.isSpeaking) {
            local.settle();
            if (identical(_localSpeech, local)) _localSpeech = null;
          }
        });
      });
      if (!owner.isCurrent) await _stopLocal(local);
    } on Object {
      await _stopLocal(local);
      rethrow;
    }
  }

  Future<void> _stopLocal(_CloudLocalSpeech local) => local.stopping ??=
      _queueLocal(() async {
        // A replacement start is queued after this exact old owner's stop.
        await local.service.stop();
        local.settle();
        if (identical(_localSpeech, local)) _localSpeech = null;
      }).catchError((Object error, StackTrace stack) {
        local.stopping = null;
        Error.throwWithStackTrace(error, stack);
      });

  Future<void> _stopOwnedLocalSpeech(CloudTtsGeneration owner) {
    final local = _localSpeech;
    return identical(local?.owner, owner)
        ? _stopLocal(local!)
        : Future<void>.value();
  }

  void _cancelOwnedLocalSpeech(CloudTtsGeneration owner) {
    final local = _localSpeech;
    if (!identical(local?.owner, owner)) return;
    unawaited(
      _stopLocal(local!).catchError((Object error, StackTrace stack) {
        AppLogger.instance.event(
          LogEvents.uiDeviceSpeechDegraded,
          fields: {'phase': LogValue.token('owned_stop')},
          error: error,
          stackTrace: stack,
        );
        // A failed stop stays registered with the admission barrier; closure
        // cannot report success while native ownership is unresolved.
      }),
    );
  }
}
