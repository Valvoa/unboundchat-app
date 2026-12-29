// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'recorded_audio_speech.dart';

/// Native recording lifecycle exposed by [AudioRecorderService].
enum AudioRecorderNativeState { idle, recording, paused }

/// Thin abstraction around the `record` package to keep recorder state
/// handling testable without platform channels.
abstract interface class AudioRecorderClient {
  Future<bool> hasPermission();
  Future<void> start(RecordConfig config, {required String path});
  Future<String?> stop();
  Future<void> cancel();
  Future<bool> isRecording();
  Stream<RecordState> onStateChanged();
  Stream<Amplitude> onAmplitudeChanged(Duration interval);
  Future<void> dispose();
}

/// Production [AudioRecorderClient] backed by the platform `record` plugin.
class RecordAudioRecorderClient implements AudioRecorderClient {
  final AudioRecorder _recorder;

  RecordAudioRecorderClient([AudioRecorder? recorder])
    : _recorder = recorder ?? AudioRecorder();

  @override
  Future<bool> hasPermission() => _recorder.hasPermission();

  @override
  Future<void> start(RecordConfig config, {required String path}) =>
      _recorder.start(config, path: path);

  @override
  Future<String?> stop() => _recorder.stop();

  @override
  Future<void> cancel() => _recorder.cancel();

  @override
  Future<bool> isRecording() => _recorder.isRecording();

  @override
  Stream<RecordState> onStateChanged() => _recorder.onStateChanged();

  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) =>
      _recorder.onAmplitudeChanged(interval);

  @override
  Future<void> dispose() => _recorder.dispose();
}

/// Service for recording audio using the `record` package.
///
/// Records audio in WAV format at 16kHz mono for maximum compatibility
/// with AI models that support audio input.
class AudioRecorderService {
  final AudioRecorderClient _recorder;
  final Future<Directory> Function() _temporaryDirectoryProvider;
  bool _isRecording = false;
  bool _cleanupPending = false;
  bool _lastRecordingHadNoSpeech = false;
  bool _stopInProgress = false;
  bool _cancelInProgress = false;
  String? _currentRecordingPath;
  DateTime? _recordingStartTime;
  Timer? _maxDurationTimer;
  StreamSubscription<Amplitude>? _amplitudeSubscription;
  StreamSubscription<RecordState>? _nativeStateSubscription;
  final _nativeStateController =
      StreamController<AudioRecorderNativeState>.broadcast();

  AudioRecorderService({
    AudioRecorderClient? recorder,
    Future<Directory> Function()? temporaryDirectoryProvider,
  }) : _recorder = recorder ?? RecordAudioRecorderClient(),
       _temporaryDirectoryProvider =
           temporaryDirectoryProvider ?? getTemporaryDirectory {
    _nativeStateSubscription = _recorder.onStateChanged().listen(
      _handleNativeStateChanged,
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          LogEvents.uiRecordingStateStreamDegraded,
          error: error,
          localErrorDetail: true,
        );
      },
    );
  }

  /// Maximum recording duration (60 seconds)
  static const maxDuration = Duration(seconds: 60);

  /// Whether currently recording
  bool get isRecording => _isRecording;

  /// True only when the last completed take was empty, silent or too short.
  bool get lastRecordingHadNoSpeech => _lastRecordingHadNoSpeech;

  /// Native recorder lifecycle changes from the platform recorder.
  Stream<AudioRecorderNativeState> get nativeStateChanges =>
      _nativeStateController.stream;

  /// Current recording duration
  Duration get recordingDuration {
    if (_recordingStartTime == null) return Duration.zero;
    return DateTime.now().difference(_recordingStartTime!);
  }

  /// Path to the current recording file (only valid after recording stops)
  String? get currentRecordingPath => _currentRecordingPath;

  /// Check if recording is available on this device
  Future<bool> hasPermission() async {
    return await _recorder.hasPermission();
  }

  Future<bool> isNativeRecording() async {
    return await _recorder.isRecording();
  }

  void _handleNativeStateChanged(RecordState state) {
    switch (state) {
      case RecordState.record:
        _isRecording = true;
        _emitNativeState(AudioRecorderNativeState.recording);
        break;
      case RecordState.pause:
        _handleNativeInterruption(AudioRecorderNativeState.paused);
        break;
      case RecordState.stop:
        _handleNativeInterruption(AudioRecorderNativeState.idle);
        break;
    }
  }

  void _handleNativeInterruption(AudioRecorderNativeState nextState) {
    final wasRecording = _isRecording;
    _isRecording = false;
    _recordingStartTime = null;
    _cancelActiveTimersAndStreams();
    _emitNativeState(nextState);

    if (wasRecording && !_stopInProgress && !_cancelInProgress) {
      AppLogger.instance.event(
        LogEvents.uiRecordingInterruptionDegraded,
        fields: {'nextState': LogValue.name(nextState)},
      );
      final path = _currentRecordingPath;
      _cancelInProgress = true;
      unawaited(
        _discardInterruptedRecording(path)
            .whenComplete(() {
              _cancelInProgress = false;
            })
            .catchError((Object error, StackTrace stackTrace) {
              AppLogger.instance.event(
                LogEvents.uiRecordingDiscardDegraded,
                error: error,
                stackTrace: stackTrace,
              );
            }),
      );
    }
  }

  void _emitNativeState(AudioRecorderNativeState state) {
    if (!_nativeStateController.isClosed) {
      _nativeStateController.add(state);
    }
  }

  void _cancelActiveTimersAndStreams() {
    _maxDurationTimer?.cancel();
    _maxDurationTimer = null;
    final amplitudeSubscription = _amplitudeSubscription;
    _amplitudeSubscription = null;
    if (amplitudeSubscription != null) {
      runDetachedAction(
        event: LogEvents.uiRecordingResourceCleanupDegraded,
        within: InteractionBudgets.storage,
        action: amplitudeSubscription.cancel,
      );
    }
  }

  Future<void> _deleteIfExists(String path) async {
    final file = File(path);
    if (await file.exists()) {
      await file.delete();
    }
  }

  Future<void> _discardInterruptedRecording(String? path) async {
    try {
      if (await _recorder.isRecording()) {
        await _recorder.cancel();
      }
      if (path != null) {
        await _deleteIfExists(path);
      }
      _cleanupPending = false;
      _currentRecordingPath = null;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.uiRecordingDiscardDegraded,
        fields: {
          ...failureReasonFields(
            e,
            fallbackCode: AppErrorCode.recordingStopFailed,
          ),
          'phase': LogValue.token('interrupted'),
        },
        error: e,
        localErrorDetail: true,
      );
    }
  }

  /// Start recording audio
  ///
  /// Returns true if recording started successfully.
  /// [onAmplitude] callback receives amplitude values for waveform visualization.
  /// [onMaxDuration] callback is called when max duration is reached.
  Future<bool> startRecording({
    void Function(double amplitude)? onAmplitude,
    VoidCallback? onMaxDuration,
  }) async {
    if (_isRecording || _cleanupPending || _cancelInProgress) {
      AppLogger.instance.event(
        LogEvents.uiRecordingStartTrace,
        fields: {'phase': LogValue.token('already_recording')},
      );
      return false;
    }

    _lastRecordingHadNoSpeech = false;
    // Check permission
    final hasPermission = await _recorder.hasPermission();
    if (!hasPermission) {
      AppLogger.instance.event(
        LogEvents.uiRecordingStartBlocked,
        fields: {'phase': LogValue.token('permission_denied')},
      );
      return false;
    }

    try {
      // Create temp file for recording
      final tempDir = await _temporaryDirectoryProvider();
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      _currentRecordingPath = '${tempDir.path}/voice_$timestamp.wav';

      // Configure recording for WAV format at 16kHz mono
      // This format has the best compatibility across AI providers
      const config = RecordConfig(
        encoder: AudioEncoder.wav,
        sampleRate: 16000,
        numChannels: 1,
        bitRate: 256000,
      );

      _cleanupPending = true;
      await _recorder.start(config, path: _currentRecordingPath!);

      _isRecording = true;
      _recordingStartTime = DateTime.now();
      _emitNativeState(AudioRecorderNativeState.recording);

      // Set up amplitude monitoring for waveform visualization
      if (onAmplitude != null) {
        _amplitudeSubscription = _recorder
            .onAmplitudeChanged(const Duration(milliseconds: 100))
            .listen((amp) {
              // Normalize amplitude to 0.0 - 1.0 range
              // amp.current is in dB, typically -60 to 0
              final normalized = ((amp.current + 60) / 60).clamp(0.0, 1.0);
              onAmplitude(normalized);
            });
      }

      // Set up max duration timer
      _maxDurationTimer = Timer(maxDuration, () {
        AppLogger.instance.event(
          LogEvents.uiRecordingObserved,
          fields: {
            'phase': LogValue.token('max_duration'),
            'elapsedMs': LogValue.elapsed(maxDuration),
          },
        );
        onMaxDuration?.call();
      });

      AppLogger.instance.event(LogEvents.uiRecordingStarted);
      return true;
    } catch (e, stack) {
      AppLogger.instance.event(
        LogEvents.uiRecordingStartFailed,
        error: e,
        stackTrace: stack,
        localErrorDetail: true,
      );
      if (_cleanupPending) await cancelRecording();
      return false;
    }
  }

  /// Stop recording and return the path to the recorded file
  ///
  /// Returns null if capture failed or has no usable speech energy.
  /// [lastRecordingHadNoSpeech] distinguishes silence from recorder faults.
  Future<String?> stopRecording() async {
    if (!_isRecording) {
      AppLogger.instance.event(
        LogEvents.uiRecordingStopTrace,
        fields: {'phase': LogValue.token('not_recording')},
      );
      return null;
    }

    try {
      _stopInProgress = true;
      // Cancel timers and subscriptions
      _cancelActiveTimersAndStreams();

      final path = await _recorder.stop();
      _cleanupPending = false;
      _isRecording = false;
      _recordingStartTime = null;

      // Verify the file exists and has content
      if (path != null) {
        final file = File(path);
        if (await file.exists()) {
          final size = await file.length();
          AppLogger.instance.event(
            LogEvents.uiRecordingStopOk,
            fields: {'audioBytes': LogValue.count(size)},
          );
          if (recordedWavHasSpeech(await file.readAsBytes())) {
            _currentRecordingPath = path;
            return path;
          }
          _lastRecordingHadNoSpeech = true;
          await _deleteIfExists(path);
        }
      }

      AppLogger.instance.event(
        LogEvents.uiRecordingStopDegraded,
        fields: {'phase': LogValue.token('invalid_or_empty')},
      );
      final discardedPath = _currentRecordingPath;
      if (discardedPath != null) await _deleteIfExists(discardedPath);
      _currentRecordingPath = null;
      return null;
    } catch (e, stack) {
      AppLogger.instance.event(
        LogEvents.uiRecordingStopFailed,
        fields: failureReasonFields(
          e,
          fallbackCode: AppErrorCode.recordingStopFailed,
        ),
        error: e,
        stackTrace: stack,
        localErrorDetail: true,
      );
      await cancelRecording();
      return null;
    } finally {
      _stopInProgress = false;
      if (!_cleanupPending) {
        _emitNativeState(AudioRecorderNativeState.idle);
      }
    }
  }

  /// Cancel recording without saving
  Future<void> cancelRecording() async {
    final hasRecording = _isRecording || _currentRecordingPath != null;
    if (!hasRecording) return;

    try {
      _cancelInProgress = true;
      _cancelActiveTimersAndStreams();

      if (await _recorder.isRecording()) {
        await _recorder.cancel();
      }

      _isRecording = false;
      _recordingStartTime = null;

      // Delete the partial recording file
      if (_currentRecordingPath != null) {
        await _deleteIfExists(_currentRecordingPath!);
      }

      _cleanupPending = false;
      _currentRecordingPath = null;
      AppLogger.instance.event(
        LogEvents.uiRecordingCancelObserved,
        fields: {'phase': LogValue.token('cancelled')},
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.uiRecordingCancelDegraded,
        fields: failureReasonFields(
          e,
          fallbackCode: AppErrorCode.recordingStopFailed,
        ),
        error: e,
        localErrorDetail: true,
      );
    } finally {
      _cancelInProgress = false;
      if (!_cleanupPending) {
        _emitNativeState(AudioRecorderNativeState.idle);
      }
    }
  }

  /// Clean up resources
  void dispose() {
    _maxDurationTimer?.cancel();
    final amplitudeSubscription = _amplitudeSubscription;
    if (amplitudeSubscription != null) {
      runDetachedAction(
        event: LogEvents.uiRecordingResourceCleanupDegraded,
        within: InteractionBudgets.storage,
        action: amplitudeSubscription.cancel,
      );
    }
    final nativeStateSubscription = _nativeStateSubscription;
    if (nativeStateSubscription != null) {
      runDetachedAction(
        event: LogEvents.uiRecordingResourceCleanupDegraded,
        within: InteractionBudgets.storage,
        action: nativeStateSubscription.cancel,
      );
    }
    runDetachedAction(
      event: LogEvents.uiRecordingResourceCleanupDegraded,
      within: InteractionBudgets.storage,
      action: _nativeStateController.close,
    );
    runDetachedAction(
      event: LogEvents.uiRecordingResourceCleanupDegraded,
      within: InteractionBudgets.storage,
      action: () async {
        // Disposal is the final shutdown attempt when cancellation failed.
        if (_cleanupPending) await cancelRecording();
        await _recorder.dispose();
        if (_cleanupPending) {
          _isRecording = false;
          final path = _currentRecordingPath;
          if (path != null) await _deleteIfExists(path);
          _cleanupPending = false;
          _currentRecordingPath = null;
        }
      },
    );
  }
}
