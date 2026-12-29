// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:record/record.dart';
import 'package:unboundchat/services/voice/audio_recorder_service.dart';

import '../../../helpers/voice_wav.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  late Directory tempDir;
  late FakeAudioRecorderClient recorder;
  late AudioRecorderService service;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('audio_recorder_test_');
    recorder = FakeAudioRecorderClient();
    service = AudioRecorderService(
      recorder: recorder,
      temporaryDirectoryProvider: () async => tempDir,
    );
  });

  tearDown(() async {
    service.dispose();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  for (final stop in [true, false]) {
    test('failed native shutdown retains cleanup owner: stop=$stop', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final states = <AudioRecorderNativeState>[];
      final subscription = service.nativeStateChanges.listen(states.add);
      addTearDown(subscription.cancel);
      await service.startRecording();
      final path = service.currentRecordingPath!;
      recorder.failShutdown = true;
      if (stop) {
        expect(await service.stopRecording(), isNull);
      } else {
        await service.cancelRecording();
      }
      expect(service.currentRecordingPath, path);
      await Future<void>.delayed(Duration.zero);
      expect(states, isNot(contains(AudioRecorderNativeState.idle)));
      expect(recorder.recording, isTrue);
      expect(await service.startRecording(), isFalse);
      expect(
        logs,
        contains(
          contains(
            stop
                ? 'event=ui.recording_stop.failed'
                : 'event=ui.recording_cancel.degraded',
          ),
        ),
      );
      recorder.failShutdown = false;
      await service.cancelRecording();
      expect(recorder.recording, isFalse);
      expect(service.currentRecordingPath, isNull);
      expect(await File(path).exists(), isFalse);
    });
  }

  test(
    'disposal retries shutdown and deletes the owned partial file',
    () async {
      await service.startRecording();
      final path = service.currentRecordingPath!;
      recorder.failShutdown = true;
      await service.cancelRecording();
      service.dispose();
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (await File(path).exists() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(recorder.recording, isFalse);
      expect(await File(path).exists(), isFalse);
    },
  );

  for (final take in [
    'silent',
    'short',
    'empty',
    'quiet',
    'click',
    'biased',
    'invalid',
  ]) {
    test('$take recording is discarded before any send', () async {
      recorder.output = voiceWav(
        milliseconds: take == 'short'
            ? 100
            : take == 'empty'
            ? 0
            : 5000,
        amplitude: take == 'silent'
            ? 0
            : take == 'quiet'
            ? 30
            : 6000,
      );
      if (take == 'click') {
        recorder.output = voiceWav(milliseconds: 5000, amplitude: 0);
        recorder.output[44] = 255;
        recorder.output[45] = 127;
      } else if (take == 'biased') {
        for (var i = 44; i < recorder.output.length; i += 2) {
          recorder.output[i] = 0;
          recorder.output[i + 1] = 64;
        }
      } else if (take == 'invalid') {
        recorder.output = [1, 2, 3];
      }
      expect(await service.startRecording(), isTrue);
      final path = service.currentRecordingPath!;
      expect(await service.stopRecording(), isNull);
      expect(service.currentRecordingPath, isNull);
      expect(await File(path).exists(), isFalse);
    });
  }

  test(
    'stopRecording keeps expected native stop from discarding file',
    () async {
      final started = await service.startRecording();

      expect(started, isTrue);
      expect(service.isRecording, isTrue);

      final path = await service.stopRecording();

      expect(path, isNotNull);
      expect(await File(path!).exists(), isTrue);
      expect(await File(path).length(), greaterThan(0));
      expect(service.currentRecordingPath, path);
      expect(recorder.stopCalls, 1);
      expect(recorder.cancelCalls, 0);
    },
  );

  test(
    'unexpected native stop resets state and discards partial file',
    () async {
      final states = <AudioRecorderNativeState>[];
      final sub = service.nativeStateChanges.listen(states.add);
      addTearDown(sub.cancel);

      final started = await service.startRecording();
      final path = service.currentRecordingPath;

      expect(started, isTrue);
      expect(path, isNotNull);
      expect(await File(path!).exists(), isTrue);

      recorder.emitNativeStop();
      // The discard deletes a real file; under a loaded runner that can take
      // longer than a fixed tick, so wait for it (bounded) instead.
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while ((service.isRecording || await File(path).exists()) &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(service.isRecording, isFalse);
      expect(service.currentRecordingPath, isNull);
      expect(await File(path).exists(), isFalse);
      expect(states, contains(AudioRecorderNativeState.idle));
    },
  );

  test('unexpected native pause cancels the native session', () async {
    final started = await service.startRecording();

    expect(started, isTrue);

    recorder.emitNativePause();
    await Future<void>.delayed(const Duration(milliseconds: 10));

    expect(service.isRecording, isFalse);
    expect(recorder.cancelCalls, 1);
  });
}

class FakeAudioRecorderClient implements AudioRecorderClient {
  final _stateController = StreamController<RecordState>.broadcast();
  final _amplitudeController = StreamController<Amplitude>.broadcast();

  List<int> output = voiceWav();
  bool failShutdown = false;
  bool permission = true;
  bool recording = false;
  String? activePath;
  int stopCalls = 0;
  int cancelCalls = 0;

  @override
  Future<bool> hasPermission() async => permission;

  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    activePath = path;
    recording = true;
    await File(path).writeAsBytes([1]);
    _stateController.add(RecordState.record);
  }

  @override
  Future<String?> stop() async {
    stopCalls++;
    if (failShutdown) throw StateError("native_stop_failed");
    final path = activePath;
    if (path != null) {
      await File(path).writeAsBytes(output);
    }
    recording = false;
    _stateController.add(RecordState.stop);
    return path;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
    if (failShutdown) throw StateError("native_cancel_failed");
    recording = false;
    final path = activePath;
    activePath = null;
    if (path != null) {
      final file = File(path);
      if (await file.exists()) {
        await file.delete();
      }
    }
    _stateController.add(RecordState.stop);
  }

  @override
  Future<bool> isRecording() async => recording;

  @override
  Stream<RecordState> onStateChanged() => _stateController.stream;

  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) =>
      _amplitudeController.stream;

  void emitNativeStop() {
    recording = false;
    _stateController.add(RecordState.stop);
  }

  void emitNativePause() {
    _stateController.add(RecordState.pause);
  }

  @override
  Future<void> dispose() async {
    recording = false;
    await _stateController.close();
    await _amplitudeController.close();
  }
}
