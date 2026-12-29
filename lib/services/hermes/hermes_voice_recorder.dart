// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';
import 'dart:io';

import 'package:record/record.dart';

import '../../features/hermes/hermes_media.dart';
import '../security/app_lock_service.dart';
import '../voice/audio_recorder_service.dart';
import 'hermes_media_picker.dart';

/// Serializes start, stop and cancel around the existing mono WAV recorder.
final class HermesVoiceRecorder implements HermesVoiceRecorderPort {
  HermesVoiceRecorder({
    required this.vault,
    required this.picker,
    required this.platformInteractions,
    AudioRecorderClient Function()? createClient,
  }) : _createClient = createClient ?? RecordAudioRecorderClient.new;

  final HermesMediaVaultPort vault;
  final HermesMediaPicker picker;
  final TrustedPlatformInteractionRunner platformInteractions;
  final AudioRecorderClient Function() _createClient;
  Completer<bool>? _choice;
  _OwnedRecorderClient? _quarantinedClient;
  Future<void>? _quarantinedWork;

  /// Broadcast so a composer can attach and detach around a single take; the
  /// recorder itself never depends on a listener being there.
  final _amplitude = StreamController<double>.broadcast();

  @override
  Stream<double> get amplitudeChanges => _amplitude.stream;

  @override
  Future<bool> hasPermission() async {
    // The take's own client is owned by the vault's temporary-file scope, so a
    // pre-flight probe gets a throwaway one and releases it before answering.
    final client = _createClient();
    try {
      return await platformInteractions.runTrustedPlatformInteraction(
        client.hasPermission,
      );
    } finally {
      await client.dispose();
    }
  }

  @override
  void stop() {
    final choice = _choice;
    if (choice != null && !choice.isCompleted) choice.complete(true);
  }

  @override
  void cancel() {
    final choice = _choice;
    if (choice != null && !choice.isCompleted) choice.complete(false);
  }

  @override
  Future<void> record({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required void Function(HermesVoiceState) onState,
    required Future<void> Function(HermesStoredMedia) use,
    void Function()? onMaxDuration,
  }) async {
    if (_choice != null) throw StateError('A recording is already owned');
    final choice = Completer<bool>();
    _choice = choice;
    onState(HermesVoiceState.starting);
    final cleanupFailed = Completer<void>();
    try {
      final quarantined = _quarantinedClient;
      if (quarantined != null) {
        // A failed dispose is not proof of release. Reuse that owner until a
        // successful release also lets its original vault scope settle.
        await quarantined.dispose();
        await _quarantinedWork;
        _quarantinedClient = null;
        _quarantinedWork = null;
      }
      final work = vault.withTemporaryFile<void>(
        extension: 'wav',
        onCancel: () {
          cancel();
          onCancel();
        },
        action: (path) async {
          if (choice.isCompleted || !isCurrent()) return;
          late final _OwnedRecorderClient client;
          client = _OwnedRecorderClient(
            _createClient(),
            path,
            platformInteractions,
            canStart: () => !choice.isCompleted && isCurrent(),
            onReleaseFailed: () {
              _quarantinedClient = client;
              if (!cleanupFailed.isCompleted) cleanupFailed.complete();
            },
          );
          final recorder = AudioRecorderService(
            recorder: client,
            temporaryDirectoryProvider: () async => File(path).parent,
          );
          var stopping = false;
          final states = recorder.nativeStateChanges.listen((state) {
            if (!stopping && state != AudioRecorderNativeState.recording) {
              onState(HermesVoiceState.interrupted);
              cancel();
            }
          });
          try {
            final started = await recorder.startRecording(
              onAmplitude: (amplitude) {
                if (!_amplitude.isClosed) _amplitude.add(amplitude);
              },
              onMaxDuration: () {
                stop();
                onMaxDuration?.call();
              },
            );
            if (!started) {
              onState(
                client.permissionGranted
                    ? HermesVoiceState.interrupted
                    : HermesVoiceState.permissionDenied,
              );
              return;
            }
            if (!isCurrent()) cancel();
            // A stop can arrive while start is joining native work. The host
            // still needs the recording acknowledgement to join the result.
            if (!choice.isCompleted || await choice.future) {
              onState(HermesVoiceState.recording);
            }
            final keep = await choice.future;
            stopping = true;
            if (!keep || !isCurrent()) {
              await recorder.cancelRecording();
              return;
            }
            final recorded = await recorder.stopRecording();
            if (recorded == null || !isCurrent()) {
              onState(
                recorded == null && recorder.lastRecordingHadNoSpeech
                    ? HermesVoiceState.noSpeech
                    : HermesVoiceState.interrupted,
              );
              return;
            }
            onState(HermesVoiceState.importing);
            await picker.importAndUse(
              path: recorded,
              name: 'voice.wav',
              mimeType: 'audio/wav',
              kind: HermesMediaKind.voice,
              isCurrent: isCurrent,
              onCancel: () {
                cancel();
                onCancel();
              },
              use: use,
            );
          } finally {
            stopping = true;
            try {
              await states.cancel();
            } finally {
              try {
                recorder.dispose();
              } finally {
                // Subscription cleanup errors cannot skip native release.
                // Its true settlement is what lets the vault delete the WAV.
                await client.released;
              }
            }
          }
        },
      );
      // Observe errors even after the take has surfaced a cleanup failure.
      // The vault owner remains held until native release is confirmed.
      final settled = work.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          if (!cleanupFailed.isCompleted) {
            Error.throwWithStackTrace(error, stack);
          }
          AppLogger.instance.event(
            LogEvents.syncHermesSessionDegraded,
            fields: asyncFailureFields(
              error,
              source: 'hermes_voice_recorder',
              operation: 'quarantined_take',
              category: 'sync',
            ),
          );
        },
      );
      await Future.any<void>([
        settled,
        cleanupFailed.future.then<void>((_) {
          _quarantinedWork = settled;
          throw StateError('Native voice release is unconfirmed');
        }),
      ]);
    } finally {
      if (identical(_choice, choice)) _choice = null;
      onState(HermesVoiceState.idle);
    }
  }
}

/// Removes native error details before the shared recorder's existing logging.
final class _OwnedRecorderClient implements AudioRecorderClient {
  _OwnedRecorderClient(
    this.delegate,
    this.path,
    this.platform, {
    required this.canStart,
    required this.onReleaseFailed,
  });
  final AudioRecorderClient delegate;
  final String path;
  final TrustedPlatformInteractionRunner platform;
  final bool Function() canStart;
  final void Function() onReleaseFailed;
  final _released = Completer<void>();
  bool permissionGranted = false;
  bool _closing = false;
  final Set<Future<void>> _operations = {};
  Future<void>? _disposing;
  Future<void> get released => _released.future;

  Future<T> _safe<T>(Future<T> Function() operation) async {
    if (_closing) throw StateError('Voice recorder is closing');
    final pending = Future<T>.sync(operation);
    late Future<void> settled;
    settled = pending
        .then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.syncHermesSessionTimedOut
                  : LogEvents.syncHermesSessionDegraded,
              fields: asyncFailureFields(
                error,
                source: 'hermes_voice_recorder',
                operation: 'safe',
                category: 'sync',
              ),
            );

            // _safe reports the same failure below without native path details.
          },
        )
        .whenComplete(() => _operations.remove(settled));
    _operations.add(settled);
    try {
      return await pending;
    } catch (error) {
      throw StateError('Native voice operation failed');
    }
  }

  @override
  Future<bool> hasPermission() async => permissionGranted = await _safe(
    () => platform.runTrustedPlatformInteraction(delegate.hasPermission),
  );
  @override
  Future<void> start(RecordConfig config, {required String path}) => _safe(() {
    // Permission and temp-directory work both await. Recheck ownership at
    // the last boundary before native capture, not just before permission.
    if (!canStart()) throw StateError('Voice owner is no longer current');
    return delegate.start(config, path: this.path);
  });
  @override
  Future<String?> stop() => _safe(() async {
    final result = await delegate.stop();
    if (result != null && result != path) {
      throw StateError('Unexpected voice output');
    }
    return result;
  });
  @override
  Future<void> cancel() => _safe(delegate.cancel);
  @override
  Future<bool> isRecording() => _safe(delegate.isRecording);
  @override
  Stream<RecordState> onStateChanged() =>
      delegate.onStateChanged().handleError((Object error) {
        throw StateError('Native voice state failed');
      });
  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) =>
      delegate.onAmplitudeChanged(interval).handleError((Object error) {
        throw StateError('Native voice amplitude failed');
      });
  @override
  Future<void> dispose() => _disposing ??= _dispose();
  Future<void> _dispose() async {
    _closing = true;
    while (_operations.isNotEmpty) {
      await Future.wait(_operations.toList());
    }
    try {
      await delegate.dispose();
      _released.complete();
      AppLogger.instance.event(
        LogEvents.uiRecordingObserved,
        fields: {'operation': LogValue.token('native_release_confirmed')},
      );
    } catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.syncHermesSessionTimedOut
            : LogEvents.syncHermesSessionDegraded,
        fields: asyncFailureFields(
          error,
          source: 'hermes_voice_recorder',
          operation: 'native_release',
          category: 'sync',
        ),
      );
      // Keep released pending: unwinding its vault scope could delete a WAV
      // still held by native code. A later take retries this exact owner.
      _disposing = null;
      onReleaseFailed();
      throw StateError('Native voice release is unconfirmed');
    }
  }
}
