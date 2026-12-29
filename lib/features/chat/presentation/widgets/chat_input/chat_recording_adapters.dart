// SPDX-License-Identifier: MIT
/// Adapters that connect the chat composer to the neutral voice-recording
/// module: the recorder port and the diagnostics observer.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/async/bounded.dart';
import '../../../../../core/config/interaction_budgets.dart';
import '../../../../../core/errors/exceptions.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../../../services/voice/audio_recorder_providers.dart'
    show
        audioRecorderServiceProvider,
        AudioRecorderNativeState,
        recordingAmplitudeProvider;
import '../../../../../shared/widgets/composer/hold_to_record_control.dart';

/// Adapts [AudioRecorderService] to the neutral composer recorder port.
///
/// Amplitude stays here rather than on the port: it is presentation this
/// composer already publishes through a provider, and the interaction state
/// machine never reads it.
class ChatRecorderPort implements ComposerVoiceRecorderPort<String> {
  ChatRecorderPort(this._ref);

  final WidgetRef _ref;
  // Resolved while mounted by nativeStateChanges; retained for late cleanup.
  late final _recorder = _ref.read(audioRecorderServiceProvider);
  bool disposed = false;

  @override
  Future<bool> hasPermission() {
    return _recorder.hasPermission();
  }

  @override
  Future<bool> start({required VoidCallback onMaxDuration}) {
    return _recorder.startRecording(
      onAmplitude: (amplitude) {
        if (disposed) return;
        _ref.read(recordingAmplitudeProvider.notifier).state = amplitude;
      },
      onMaxDuration: onMaxDuration,
    );
  }

  @override
  Future<String?> stop() {
    return _recorder.stopRecording();
  }

  @override
  Future<void> cancel() {
    return _recorder.cancelRecording();
  }

  @override
  Stream<ComposerRecorderNativeState> get nativeStateChanges {
    return _recorder.nativeStateChanges.map(_mapNativeState);
  }

  static ComposerRecorderNativeState _mapNativeState(
    AudioRecorderNativeState state,
  ) {
    return switch (state) {
      AudioRecorderNativeState.idle => ComposerRecorderNativeState.idle,
      AudioRecorderNativeState.recording =>
        ComposerRecorderNativeState.recording,
      AudioRecorderNativeState.paused => ComposerRecorderNativeState.paused,
    };
  }
}

/// Maps the neutral composer diagnostics back onto this app's structured
/// events; the shared module may not import the logging service itself.
class ChatRecordingObserver implements ComposerRecordingObserver {
  const ChatRecordingObserver();

  @override
  void trace(
    String phase, {
    ComposerRecordingPhase? interactionState,
    bool? hasPermission,
    bool? started,
    bool? hasResult,
  }) {
    AppLogger.instance.event(
      LogEvents.chatRecordingStateTrace,
      fields: {
        'phase': LogValue.token(phase),
        if (interactionState != null)
          'recordingState': LogValue.name(interactionState),
        if (hasPermission != null)
          'hasPermission': LogValue.flag(hasPermission),
        if (started != null) 'started': LogValue.flag(started),
        if (hasResult != null) 'hasAudio': LogValue.flag(hasResult),
      },
    );
  }

  @override
  void startFailed(
    ComposerRecordingPhase phase, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    AppLogger.instance.event(
      LogEvents.chatRecordingStartFailed,
      fields: {'phase': LogValue.name(phase)},
      error: error,
      stackTrace: stackTrace,
    );
  }

  @override
  void stopFailed(
    ComposerRecordingPhase phase, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    AppLogger.instance.event(
      LogEvents.chatRecordingStopFailed,
      fields: {
        if (error != null)
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.recordingStopFailed,
          )
        else ...{
          'reason': LogValue.token('native_stop_failed'),
          'errorCode': LogValue.errorCode(AppErrorCode.recordingStopFailed),
        },
        'phase': LogValue.name(phase),
      },
      error: error,
      stackTrace: stackTrace,
    );
  }

  @override
  void cancelFailed(
    ComposerRecordingPhase phase, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    AppLogger.instance.event(
      LogEvents.chatRecordingCancelFailed,
      fields: {
        if (error != null)
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.recordingStopFailed,
          ),
        'phase': LogValue.name(phase),
      },
      error: error,
      stackTrace: stackTrace,
    );
  }

  @override
  void interrupted({
    required ComposerRecordingPhase phase,
    required ComposerRecorderNativeState nativeState,
  }) {
    AppLogger.instance.event(
      LogEvents.chatRecordingStateDegraded,
      fields: {
        'phase': LogValue.name(phase),
        'nativeState': LogValue.name(nativeState),
      },
    );
  }

  @override
  void hapticFailed(String intensity, Object error, StackTrace stackTrace) {
    AppLogger.instance.event(
      LogEvents.uiActionFailed,
      fields: {
        'action': LogValue.token(switch (intensity) {
          'light' => 'haptic_light',
          'medium' => 'haptic_medium',
          'heavy' => 'haptic_heavy',
          'selection' => 'haptic_selection',
          _ => 'haptic_unknown',
        }),
        'errorCode': LogValue.errorCode(AppErrorCode.hapticFailed),
      },
      error: error,
      stackTrace: stackTrace,
    );
  }

  @override
  void releaseSubscription(Future<void> Function() cancel) {
    runDetachedAction(
      event: LogEvents.chatRecordingSubscriptionCleanupDegraded,
      within: InteractionBudgets.storage,
      action: cancel,
    );
  }
}
