// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'audio_recorder_service.dart';
import 'recorded_audio_speech.dart';

export 'audio_recorder_service.dart' show AudioRecorderNativeState;

/// Provider for the audio recorder service
final audioRecorderServiceProvider = Provider<AudioRecorderService>((ref) {
  final service = AudioRecorderService();
  ref.onDispose(() => service.dispose());
  return service;
});

/// Recording state for the UI
enum RecordingState { idle, recording, processing }

/// Provider to track the current recording state
final recordingStateProvider =
    NotifierProvider<RecordingStateNotifier, RecordingState>(
      RecordingStateNotifier.new,
    );

/// Current recording phase presented by the voice UI.
class RecordingStateNotifier extends Notifier<RecordingState> {
  @override
  RecordingState build() {
    return RecordingState.idle;
  }

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  RecordingState get state => super.state;

  @override
  set state(RecordingState value) => super.state = value;

  @override
  bool updateShouldNotify(RecordingState previous, RecordingState next) =>
      !identical(previous, next);
}

/// Provider to track the current recording duration in seconds
final recordingDurationProvider =
    NotifierProvider<RecordingDurationNotifier, int>(
      RecordingDurationNotifier.new,
    );

/// Elapsed recording duration in seconds.
class RecordingDurationNotifier extends Notifier<int> {
  @override
  int build() => 0;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  int get state => super.state;

  @override
  set state(int value) => super.state = value;

  @override
  bool updateShouldNotify(int previous, int next) => !identical(previous, next);
}

/// Transcription state for UI feedback during voice message processing
enum TranscriptionState {
  /// No transcription in progress
  idle,

  /// Actively transcribing audio
  transcribing,

  /// Transcription completed successfully
  completed,

  /// Transcription failed
  failed,
}

/// Provider to track transcription state per conversation.
/// Using a family provider ensures each conversation has independent state,
/// so transcribing in one chat doesn't block input in other chats.
final transcriptionStateProvider =
    NotifierProvider.family<
      TranscriptionStateNotifier,
      TranscriptionState,
      int?
    >(TranscriptionStateNotifier.new);

/// Independent transcription status for one conversation.
class TranscriptionStateNotifier extends Notifier<TranscriptionState> {
  TranscriptionStateNotifier(int? _);

  @override
  TranscriptionState build() {
    return TranscriptionState.idle;
  }

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  TranscriptionState get state => super.state;

  @override
  set state(TranscriptionState value) => super.state = value;

  @override
  bool updateShouldNotify(
    TranscriptionState previous,
    TranscriptionState next,
  ) => !identical(previous, next);
}

/// Provider to track the current amplitude for waveform visualization
final recordingAmplitudeProvider =
    NotifierProvider<RecordingAmplitudeNotifier, double>(
      RecordingAmplitudeNotifier.new,
    );

/// Current audio amplitude presented by the waveform.
class RecordingAmplitudeNotifier extends Notifier<double> {
  @override
  double build() => 0.0;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  double get state => super.state;

  @override
  set state(double value) => super.state = value;

  @override
  bool updateShouldNotify(double previous, double next) =>
      !identical(previous, next);
}

/// Provider to check if microphone permission is available
final microphonePermissionProvider = FutureProvider<bool>((ref) async {
  final service = ref.watch(audioRecorderServiceProvider);
  return await service.hasPermission();
});

/// Shared preflight for recorded voice and its transcription result.
final audioSpeechValidatorProvider = Provider<bool Function(Uint8List, String)>(
  (ref) => recordedAudioHasSpeech,
);
