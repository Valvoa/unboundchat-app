// SPDX-License-Identifier: MIT
// Shared hold-to-record gesture and state machine. Recorder ports own capture,
// admission rules and refusal copy; observers own diagnostics. This module
// keeps both Hermes and ordinary chat independent of feature services.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../app_feedback.dart';

/// Phases of the hold-to-record interaction.
///
/// Every entry point is gated on this, so a phase left at `starting` or
/// `stopping` after a throw makes the microphone permanently unresponsive.
enum ComposerRecordingPhase { idle, starting, recording, stopping, cancelling }

/// Recorder state as reported by the platform, independent of the interaction.
enum ComposerRecorderNativeState { idle, recording, paused }

/// The smallest recorder surface the interaction needs.
///
/// Deliberately free of amplitude plumbing: amplitude is presentation the host
/// already owns, and the state machine never reads it.
///
/// [T] is whatever a finished take hands back — a plain temporary file path for
/// a composer that owns files, an already-stored asset handle for one that
/// records straight into an encrypted vault. The state machine never inspects
/// it, so it stays opaque rather than being smuggled through a `String`.
abstract interface class ComposerVoiceRecorderPort<T extends Object> {
  /// Whether the microphone permission is granted.
  Future<bool> hasPermission();

  /// Begin capture; returns false when the recorder refused to start.
  ///
  /// [onMaxDuration] fires when the recorder hits its own hard limit.
  Future<bool> start({required VoidCallback onMaxDuration});

  /// Finish capture and return the resulting take, or null on failure.
  Future<T?> stop();

  /// Discard the in-flight capture.
  Future<void> cancel();

  /// Platform-reported recorder state, used to detect interruptions.
  Stream<ComposerRecorderNativeState> get nativeStateChanges;
}

/// Content-free reasons why a voice take could not begin.
enum ComposerVoiceStartReason {
  mediaBusy('media_busy'),
  sending('sending'),
  draftsPresent('drafts_present'),
  replySelected('reply_selected'),
  disabled('disabled'),
  recorderMissing('recorder_missing'),
  vaultAdmissionClosed('vault_admission_closed'),
  ownerStale('owner_stale'),
  permissionDenied('permission_denied'),
  nativeStartFailed('native_start_failed'),
  cleanupPending('cleanup_pending'),
  userCancelled('user_cancelled');

  const ComposerVoiceStartReason(this.token);
  final String token;
}

/// A start answer that distinguishes refusal from a real interruption.
final class ComposerVoiceStartResult {
  const ComposerVoiceStartResult.started()
    : reason = null,
      error = null,
      stackTrace = null;
  const ComposerVoiceStartResult.refused(
    ComposerVoiceStartReason this.reason, {
    this.error,
    this.stackTrace,
  });
  final ComposerVoiceStartReason? reason;
  final Object? error;
  final StackTrace? stackTrace;
  bool get didStart => reason == null;
}

/// Optional richer admission for surfaces with vault and attachment ownership.
/// The plain recorder port remains compatible with the ordinary chat composer.
abstract interface class ComposerVoiceAdmissionPort {
  ComposerVoiceStartReason? get admissionReason;
  Future<ComposerVoiceStartResult> startWithReason({
    required VoidCallback onMaxDuration,
  });
  void reportRefusal(ComposerVoiceStartReason reason);
  String refusalMessage(ComposerVoiceStartReason reason, AppLocalizations l10n);
}

/// Diagnostics sink for the interaction.
///
/// The module may not import the logging service, so the host maps these back
/// to its own structured events.
abstract interface class ComposerRecordingObserver {
  /// A state-machine trace point. [phase] is the trace label; the remaining
  /// fields are only present where the original call site emitted them.
  void trace(
    String phase, {
    ComposerRecordingPhase? interactionState,
    bool? hasPermission,
    bool? started,
    bool? hasResult,
  });

  void startFailed(
    ComposerRecordingPhase phase, {
    Object? error,
    StackTrace? stackTrace,
  });

  void stopFailed(
    ComposerRecordingPhase phase, {
    Object? error,
    StackTrace? stackTrace,
  });

  void cancelFailed(
    ComposerRecordingPhase phase, {
    Object? error,
    StackTrace? stackTrace,
  });

  /// The platform ended the capture while the user was still holding.
  void interrupted({
    required ComposerRecordingPhase phase,
    required ComposerRecorderNativeState nativeState,
  });

  /// A haptic call failed; [intensity] names the requested strength.
  void hapticFailed(String intensity, Object error, StackTrace stackTrace);

  /// Dispose-time cancellation of the native-state subscription. The host runs
  /// it detached under its own budget, because a dispose may not await.
  void releaseSubscription(Future<void> Function() cancel);
}

/// Everything a composer needs to render the hold-to-record interaction.
class ComposerRecordingHandle {
  const ComposerRecordingHandle({
    required this.isRecording,
    this.isHolding = false,
    required this.elapsed,
    required this.slideOffset,
    required this.cancelArmed,
    required this.onLongPressStart,
    required this.onLongPressMoveUpdate,
    required this.onLongPressEnd,
    required this.onLongPressCancel,
    required this.onHorizontalDragUpdate,
    required this.onHorizontalDragEnd,
  });

  final bool isRecording;

  /// Keep release/cancel bound while start is still awaiting permission.
  final bool isHolding;
  final Duration elapsed;
  final double slideOffset;
  final bool cancelArmed;

  final void Function(LongPressStartDetails) onLongPressStart;
  final void Function(LongPressMoveUpdateDetails) onLongPressMoveUpdate;
  final VoidCallback onLongPressEnd;
  final VoidCallback onLongPressCancel;
  final GestureDragUpdateCallback onHorizontalDragUpdate;
  final GestureDragEndCallback onHorizontalDragEnd;
}

/// Owns the hold-to-record gesture, its timers and its recorder state machine,
/// and hands the resulting state to [builder] so the host keeps full control of
/// its own layout.
class HoldToRecordControl<T extends Object> extends StatefulWidget {
  const HoldToRecordControl({
    super.key,
    required this.port,
    required this.observer,
    required this.onCompleted,
    required this.builder,
  });

  final ComposerVoiceRecorderPort<T> port;
  final ComposerRecordingObserver observer;

  /// Called after a released (not cancelled) hold. The take is null when the
  /// recorder produced nothing; the host owns that user-visible outcome.
  final void Function(T? recording) onCompleted;

  final Widget Function(BuildContext context, ComposerRecordingHandle recording)
  builder;

  @override
  State<HoldToRecordControl<T>> createState() => _HoldToRecordControlState<T>();
}

class _HoldToRecordControlState<T extends Object>
    extends State<HoldToRecordControl<T>> {
  // Recording state
  bool _isRecording = false;
  int _recordingSeconds = 0;
  Timer? _recordingTimer;
  double _slideOffset = 0.0;
  bool _isCancelling = false;
  Offset? _longPressStartPosition; // Track finger position for drag-to-cancel
  ComposerRecordingPhase _recordingPhase = ComposerRecordingPhase.idle;
  bool _releasePendingDuringStart = false;
  bool _cancelPendingDuringStart = false;
  StreamSubscription<ComposerRecorderNativeState>? _recorderStateSubscription;
  ComposerVoiceRecorderPort<T>? _recordingOwner;
  int _startSerial = 0;
  Completer<ComposerVoiceStartReason>? _startCancellation;

  // Slide-to-cancel threshold
  static const double _cancelThreshold = -80.0;

  @override
  void initState() {
    super.initState();
    _recorderStateSubscription = widget.port.nativeStateChanges.listen(
      _onNativeRecordingStateChanged,
    );
  }

  @override
  void dispose() {
    _recordingTimer?.cancel();
    final cancellation = _startCancellation;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete(ComposerVoiceStartReason.ownerStale);
    }
    final owner = _recordingOwner;
    if (_recordingPhase == ComposerRecordingPhase.recording && owner != null) {
      _recordingPhase = ComposerRecordingPhase.cancelling;
      unawaited(_cancelRemovedOwner(owner));
    }
    // A pending start retains its owner and joins cancellation after it settles.
    final recorderStateSubscription = _recorderStateSubscription;
    if (recorderStateSubscription != null) {
      widget.observer.releaseSubscription(recorderStateSubscription.cancel);
    }
    super.dispose();
  }

  Future<void> _cancelRemovedOwner(ComposerVoiceRecorderPort<T> owner) async {
    final observer = widget.observer;
    observer.trace('dispose_cancel_started');
    try {
      await owner.cancel();
      observer.trace('dispose_cancel_returned');
      // log-hygiene: ignore the host observer emits the structured cancellation failure
    } catch (error, stackTrace) {
      observer.cancelFailed(
        ComposerRecordingPhase.cancelling,
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  void _runHaptic(Future<void> Function() action, String intensity) {
    unawaited(
      _handleHaptic(action, intensity).catchError((
        Object error,
        StackTrace stackTrace,
      ) {
        widget.observer.hapticFailed(intensity, error, stackTrace);
      }),
    );
  }

  Future<void> _handleHaptic(
    Future<void> Function() action,
    String intensity,
  ) async {
    try {
      await action();
      // log-hygiene: ignore the observer is this module's only logging seam; the host emits the structured event
    } catch (error, stackTrace) {
      widget.observer.hapticFailed(intensity, error, stackTrace);
    }
  }

  void _onNativeRecordingStateChanged(ComposerRecorderNativeState state) {
    if (!mounted || state == ComposerRecorderNativeState.recording) return;

    final canBeInterrupted =
        _recordingPhase == ComposerRecordingPhase.starting ||
        _recordingPhase == ComposerRecordingPhase.recording;
    if (!canBeInterrupted) return;

    widget.observer.interrupted(phase: _recordingPhase, nativeState: state);
    _recordingPhase = ComposerRecordingPhase.idle;
    _releasePendingDuringStart = false;
    _cancelPendingDuringStart = false;
    _resetRecordingUi();
    AppFeedback.warning(
      context,
      AppLocalizations.of(context)!.voiceRecordingInterrupted,
    );
  }

  void _cancelRecordingTimer() {
    _recordingTimer?.cancel();
    _recordingTimer = null;
  }

  void _resetRecordingUi() {
    _cancelRecordingTimer();
    if (!mounted) return;
    setState(() {
      _isRecording = false;
      _recordingSeconds = 0;
      _slideOffset = 0.0;
      _isCancelling = false;
      _longPressStartPosition = null;
    });
  }

  /// Return the recorder interaction state machine to a usable state.
  ///
  /// A flag clear is not sufficient: [_recordingPhase] gates every entry point,
  /// so a phase left at `starting` or `stopping` after a throw makes the
  /// microphone permanently unresponsive for the life of the process.
  void _resetRecordingStateMachine() {
    _recordingOwner = null;
    _recordingPhase = ComposerRecordingPhase.idle;
    _releasePendingDuringStart = false;
    _cancelPendingDuringStart = false;
    _resetRecordingUi();
  }

  void _startRecordingTimer() {
    _cancelRecordingTimer();
    _recordingTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted || _recordingPhase != ComposerRecordingPhase.recording) {
        timer.cancel();
        return;
      }

      setState(() {
        _recordingSeconds++;
        // Auto-stop at 60 seconds
        if (_recordingSeconds >= 60) {
          widget.observer.trace('ui_limit_reached');
          _stopRecording();
        }
      });
    });
  }

  /// Start recording audio (called on long press)
  Future<void> _startRecording(LongPressStartDetails details) async {
    widget.observer.trace('start_called');
    if (_recordingPhase != ComposerRecordingPhase.idle) {
      widget.observer.trace('start_ignored', interactionState: _recordingPhase);
      return;
    }

    final admission = widget.port is ComposerVoiceAdmissionPort
        ? widget.port as ComposerVoiceAdmissionPort
        : null;
    final refusal = admission?.admissionReason;
    if (refusal != null) {
      _showRefusal(admission!, refusal);
      return;
    }
    final serial = ++_startSerial;
    final cancellation = Completer<ComposerVoiceStartReason>();
    _startCancellation = cancellation;
    _recordingOwner = widget.port;
    _recordingPhase = ComposerRecordingPhase.starting;
    _releasePendingDuringStart = false;
    _cancelPendingDuringStart = false;
    // Capture start position for slide-to-cancel gesture
    _longPressStartPosition = details.globalPosition;

    try {
      final recorder = _recordingOwner!;

      // Check permission
      final hasPermission = await recorder.hasPermission();
      widget.observer.trace('permission_checked', hasPermission: hasPermission);
      if (!mounted || (admission != null && serial != _startSerial)) {
        admission?.reportRefusal(
          cancellation.isCompleted
              ? await cancellation.future
              : ComposerVoiceStartReason.ownerStale,
        );
        return;
      }
      if (!hasPermission) {
        admission?.reportRefusal(ComposerVoiceStartReason.permissionDenied);
        _resetRecordingStateMachine();
        if (mounted) {
          AppFeedback.warning(
            context,
            AppLocalizations.of(context)!.microphonePermissionDenied,
          );
        }
        return;
      }

      // Haptic feedback
      _runHaptic(HapticFeedback.mediumImpact, 'medium');

      void onMaxDuration() {
        widget.observer.trace('max_duration_reached');
        _stopRecording();
      }

      final result = admission == null
          ? null
          : await admission.startWithReason(onMaxDuration: onMaxDuration);
      final started =
          result?.didStart ??
          await recorder.start(onMaxDuration: onMaxDuration);
      widget.observer.trace('start_returned', started: started);
      if (!mounted) {
        if (!started && result?.reason != null) {
          _reportStartResult(admission!, result!);
        }
        if (started) {
          await _cancelRemovedOwner(recorder);
        }
        _resetRecordingStateMachine();
        return;
      }

      if (admission != null && serial != _startSerial) {
        if (!started) _reportStartResult(admission, result!);
        return;
      }

      if (!started) {
        _resetRecordingStateMachine();
        if (admission != null && result?.reason != null) {
          _reportStartResult(admission, result!);
          _showRefusal(admission, result.reason!, report: false);
        } else {
          widget.observer.startFailed(ComposerRecordingPhase.starting);
          AppFeedback.warning(
            context,
            AppLocalizations.of(context)!.voiceRecordingInterrupted,
          );
        }
        return;
      }

      if (_cancelPendingDuringStart) {
        _recordingPhase = ComposerRecordingPhase.cancelling;
        await recorder.cancel();
        _resetRecordingStateMachine();
        return;
      }

      _recordingPhase = ComposerRecordingPhase.recording;
      setState(() {
        _isRecording = true;
        _recordingSeconds = 0;
        _slideOffset = 0.0;
        _isCancelling = false;
      });

      _startRecordingTimer();

      if (_releasePendingDuringStart) {
        _releasePendingDuringStart = false;
        await _stopRecording();
      }
    } catch (error, stackTrace) {
      final failedPhase = serial != _startSerial
          ? ComposerRecordingPhase.starting
          : _recordingPhase;
      widget.observer.startFailed(
        failedPhase,
        error: error,
        stackTrace: stackTrace,
      );
      // An old start must never reset a newer hold after a user cancel.
      if (admission != null && (!mounted || serial != _startSerial)) return;
      _resetRecordingStateMachine();
      if (admission != null) {
        _showRefusal(
          admission,
          ComposerVoiceStartReason.nativeStartFailed,
          report: false,
        );
      } else if (mounted) {
        AppFeedback.warning(
          context,
          AppLocalizations.of(context)!.voiceRecordingInterrupted,
        );
      }
    }
  }

  void _reportStartResult(
    ComposerVoiceAdmissionPort admission,
    ComposerVoiceStartResult result,
  ) {
    if (result.error != null ||
        result.reason == ComposerVoiceStartReason.nativeStartFailed) {
      widget.observer.startFailed(
        ComposerRecordingPhase.starting,
        error: result.error,
        stackTrace: result.stackTrace,
      );
    } else {
      admission.reportRefusal(result.reason!);
    }
  }

  void _showRefusal(
    ComposerVoiceAdmissionPort admission,
    ComposerVoiceStartReason reason, {
    bool report = true,
  }) {
    if (report) admission.reportRefusal(reason);
    if (!mounted) return;
    AppFeedback.warning(
      context,
      admission.refusalMessage(reason, AppLocalizations.of(context)!),
      placement: ToastPlacement.aboveComposer,
    );
  }

  /// Stop recording and hand the result back (called on release)
  Future<void> _stopRecording() async {
    if (!mounted) return;
    widget.observer.trace('stop_called', interactionState: _recordingPhase);
    if (_recordingPhase == ComposerRecordingPhase.starting) {
      _releasePendingDuringStart = true;
      widget.observer.trace('stop_deferred');
      return;
    }

    if (_recordingPhase != ComposerRecordingPhase.recording) {
      widget.observer.trace('stop_ignored');
      return;
    }

    _recordingPhase = _isCancelling
        ? ComposerRecordingPhase.cancelling
        : ComposerRecordingPhase.stopping;

    try {
      // CRITICAL: Set _isRecording to false IMMEDIATELY to prevent race condition
      // where multiple gesture handlers could call this method before the async
      // operations complete. This must happen before any await.
      setState(() {
        _isRecording = false;
      });

      _cancelRecordingTimer();

      final recorder = _recordingOwner ?? widget.port;

      // If user slid to cancel, discard the recording
      if (_isCancelling) {
        widget.observer.trace('cancel_started');
        await recorder.cancel();
        _runHaptic(HapticFeedback.lightImpact, 'light');
        _resetRecordingStateMachine();
        return;
      }

      // Stop recording and collect the finished take
      final recording = await recorder.stop();
      widget.observer.trace('stop_returned', hasResult: recording != null);

      _resetRecordingStateMachine();
      if (!mounted) return;

      // Haptic feedback
      _runHaptic(HapticFeedback.mediumImpact, 'medium');

      // The host decides what a (possibly absent) recording means.
      widget.onCompleted(recording);
    } catch (error, stackTrace) {
      final failedPhase = _recordingPhase;
      _resetRecordingStateMachine();
      if (failedPhase == ComposerRecordingPhase.cancelling) {
        widget.observer.cancelFailed(
          failedPhase,
          error: error,
          stackTrace: stackTrace,
        );
      } else {
        widget.observer.stopFailed(
          failedPhase,
          error: error,
          stackTrace: stackTrace,
        );
      }
      if (mounted) {
        AppFeedback.warning(
          context,
          AppLocalizations.of(context)!.voiceRecordingInterrupted,
        );
      }
    }
  }

  /// Cancel recording (called when sliding past threshold)
  Future<void> _cancelRecording() async {
    if (!mounted) return;
    if (_recordingPhase == ComposerRecordingPhase.starting) {
      _cancelPendingDuringStart = true;
      if (widget.port is ComposerVoiceAdmissionPort) {
        final admission = widget.port as ComposerVoiceAdmissionPort;
        final cancellation = _startCancellation;
        if (cancellation != null && !cancellation.isCompleted) {
          cancellation.complete(
            admission.admissionReason == ComposerVoiceStartReason.ownerStale
                ? ComposerVoiceStartReason.ownerStale
                : ComposerVoiceStartReason.userCancelled,
          );
        }
        ++_startSerial;
        try {
          await widget.port.cancel();
        } catch (error, stackTrace) {
          widget.observer.cancelFailed(
            ComposerRecordingPhase.starting,
            error: error,
            stackTrace: stackTrace,
          );
          if (mounted) {
            AppFeedback.warning(
              context,
              AppLocalizations.of(context)!.voiceRecordingInterrupted,
            );
          }
        } finally {
          _resetRecordingStateMachine();
        }
      }
      return;
    }

    if (_recordingPhase != ComposerRecordingPhase.recording && !_isRecording) {
      return;
    }

    _recordingPhase = ComposerRecordingPhase.cancelling;
    _cancelRecordingTimer();

    try {
      final recorder = _recordingOwner ?? widget.port;
      await recorder.cancel();

      _runHaptic(HapticFeedback.lightImpact, 'light');

      _resetRecordingStateMachine();
    } catch (error, stackTrace) {
      final failedPhase = _recordingPhase;
      _resetRecordingStateMachine();
      widget.observer.cancelFailed(
        failedPhase,
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        AppFeedback.warning(
          context,
          AppLocalizations.of(context)!.voiceRecordingInterrupted,
        );
      }
    }
  }

  /// Handle horizontal drag during recording (for slide-to-cancel)
  void _onHorizontalDragUpdate(DragUpdateDetails details) {
    if (_recordingPhase != ComposerRecordingPhase.recording) return;

    setState(() {
      _slideOffset = (_slideOffset + details.delta.dx).clamp(-120.0, 0.0);
      _isCancelling = _slideOffset < _cancelThreshold;
    });

    // Haptic feedback when crossing threshold
    if (_isCancelling && _slideOffset > _cancelThreshold - 5) {
      HapticFeedback.selectionClick();
    }
  }

  /// Handle drag end
  void _onHorizontalDragEnd(DragEndDetails details) {
    if (_isCancelling) {
      _cancelRecording();
    } else {
      _stopRecording();
    }
  }

  /// Handle long press move (drag while holding mic button for slide-to-cancel)
  /// This is needed because the user's finger stays on the mic button during
  /// recording, not on the overlay - so the overlay's GestureDetector never
  /// receives drag events.
  void _onLongPressMoveUpdate(LongPressMoveUpdateDetails details) {
    if (_recordingPhase != ComposerRecordingPhase.recording ||
        _longPressStartPosition == null) {
      return;
    }

    // Calculate horizontal offset from start position
    final dx = details.globalPosition.dx - _longPressStartPosition!.dx;

    setState(() {
      _slideOffset = dx.clamp(-120.0, 0.0);
      final wasCancelling = _isCancelling;
      _isCancelling = _slideOffset < _cancelThreshold;

      // Haptic feedback when crossing threshold
      if (_isCancelling && !wasCancelling) {
        HapticFeedback.selectionClick();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return widget.builder(
      context,
      ComposerRecordingHandle(
        isRecording: _isRecording,
        isHolding:
            _recordingPhase == ComposerRecordingPhase.starting ||
            _recordingPhase == ComposerRecordingPhase.recording,
        elapsed: Duration(seconds: _recordingSeconds),
        slideOffset: _slideOffset,
        cancelArmed: _isCancelling,
        onLongPressStart: _startRecording,
        onLongPressMoveUpdate: _onLongPressMoveUpdate,
        onLongPressEnd: _stopRecording,
        onLongPressCancel: _cancelRecording,
        onHorizontalDragUpdate: _onHorizontalDragUpdate,
        onHorizontalDragEnd: _onHorizontalDragEnd,
      ),
    );
  }
}
