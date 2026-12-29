// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:record/record.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/services/hermes/hermes_media_picker.dart';
import 'package:unboundchat/services/hermes/hermes_voice_recorder.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/voice/audio_recorder_service.dart';

import '../../../helpers/voice_wav.dart';
import '../../../helpers/service_failure_logs.dart';
import 'package:unboundchat/services/logging/log_events.dart';

final class _Platform implements TrustedPlatformInteractionRunner {
  int permissions = 0;
  @override
  Future<T> runTrustedPlatformInteraction<T>(Future<T> Function() action) {
    permissions++;
    return action();
  }
}

final class _Vault implements HermesMediaVaultPort {
  _Vault(this.root);
  final Directory root;
  int held = 0;
  int count = 0;
  int imports = 0;
  HermesMediaStoreIntent? imported;
  void Function()? cancel;
  @override
  Future<T> withTemporaryFile<T>({
    HermesMediaAssetVersion? version,
    required String extension,
    required void Function() onCancel,
    required Future<T> Function(String path) action,
  }) async {
    held++;
    cancel = onCancel;
    final file = File('${root.path}/${count++}.$extension');
    try {
      return await action(file.path);
    } finally {
      if (await file.exists()) await file.delete();
      held--;
    }
  }

  @override
  Future<HermesMediaWriteOperation> beginStore(
    HermesMediaStoreIntent intent,
  ) async {
    imports++;
    imported = intent;
    throw const FormatException('Synthetic stop after recorder output');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected import');
}

final class _Native implements AudioRecorderClient {
  List<int> output = voiceWav();
  bool granted = true;
  Completer<void>? startBarrier;
  Completer<bool>? permissionBarrier;
  final permissionEntered = Completer<void>();
  final entered = Completer<void>();
  final disposed = Completer<void>();
  final release = Completer<void>();
  final events = StreamController<RecordState>.broadcast();
  final amplitudes = StreamController<Amplitude>.broadcast();
  bool recording = false;
  RecordConfig? config;
  String? path;
  int cancellations = 0;
  int disposalFailures = 0;
  int disposalCalls = 0;
  @override
  Future<bool> hasPermission() async {
    if (!permissionEntered.isCompleted) permissionEntered.complete();
    return permissionBarrier == null ? granted : permissionBarrier!.future;
  }

  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    this.config = config;
    this.path = path;
    entered.complete();
    await startBarrier?.future;
    await File(path).writeAsBytes(output, flush: true);
    recording = true;
  }

  @override
  Future<void> cancel() async {
    cancellations++;
    recording = false;
  }

  @override
  Future<bool> isRecording() async => recording;
  @override
  Future<String?> stop() async {
    recording = false;
    return path;
  }

  @override
  Stream<RecordState> onStateChanged() => events.stream;
  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) => amplitudes.stream;
  @override
  Future<void> dispose() async {
    disposalCalls++;
    if (!disposed.isCompleted) disposed.complete();
    await release.future;
    if (disposalFailures > 0) {
      disposalFailures--;
      throw StateError('private-failure-content');
    }
    await events.close();
    await amplitudes.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late _Vault vault;
  late _Native native;
  late _Platform platform;
  late HermesVoiceRecorder recorder;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('hermes-voice-synthetic-');
    vault = _Vault(root);
    native = _Native();
    platform = _Platform();
    recorder = HermesVoiceRecorder(
      vault: vault,
      picker: HermesMediaPicker(
        files: FilePickerService(),
        vault: vault,
        platformInteractions: platform,
      ),
      platformInteractions: platform,
      createClient: () => native,
    );
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  test(
    'failed native release surfaces, quarantines WAV and recovers before next take',
    () async {
      final logs = captureServiceFailureLogs();
      native.disposalFailures = 2;
      native.release.complete();
      final states = <HermesVoiceState>[];
      Future<void> take() => recorder.record(
        isCurrent: () => true,
        onCancel: () {},
        onState: (state) {
          states.add(state);
          if (state == HermesVoiceState.recording) recorder.cancel();
        },
        use: (_) async => fail('Cancelled take imported'),
      );
      await expectLater(
        take().timeout(const Duration(seconds: 1)),
        throwsStateError,
      );
      expect(states.last, HermesVoiceState.idle);
      expect(vault.held, 1);
      final retained = native.path!;
      expect(await File(retained).exists(), isTrue);
      expectServiceFailureLog(
        logs,
        event: LogEvents.syncHermesSessionDegraded.id,
        source: 'hermes_voice_recorder',
      );
      // A second refused cleanup must not create another native capture or WAV.
      await expectLater(take(), throwsStateError);
      expect(vault.count, 1);
      expect(vault.held, 1);
      expect(await File(retained).exists(), isTrue);
      final previous = native;
      native = _Native()..release.complete();
      await take();
      expect(previous.disposalCalls, 3);
      expect(vault.held, 0);
      expect(await File(retained).exists(), isFalse);
    },
  );

  for (final take in ['silent', 'short']) {
    test('$take voice never imports or sends to Hermes', () async {
      native.output = voiceWav(
        milliseconds: take == 'short' ? 100 : 5000,
        amplitude: take == 'silent' ? 0 : 6000,
      );
      native.release.complete();
      var sends = 0;
      await recorder.record(
        isCurrent: () => true,
        onCancel: () {},
        onState: (state) {
          if (state == HermesVoiceState.recording) recorder.stop();
        },
        use: (_) async {
          sends++;
        },
      );
      expect(sends, 0);
      expect(vault.imported, isNull);
      expect(vault.held, 0);
      expect(await File(native.path!).exists(), isFalse);
    });
  }

  test(
    'cancel during start joins start and actual disposal before deleting WAV',
    () async {
      native.startBarrier = Completer<void>();
      final states = <HermesVoiceState>[];
      final work = recorder.record(
        isCurrent: () => true,
        onCancel: () {},
        onState: states.add,
        use: (_) async => fail('Cancelled recording imported'),
      );
      await native.entered.future;
      recorder.cancel();
      expect(vault.held, 1);
      native.startBarrier!.complete();
      await native.disposed.future;
      expect(
        await File(native.path!).exists(),
        isTrue,
        reason: 'Native dispose is still unsettled',
      );
      expect(vault.held, 1);
      native.release.complete();
      await work;
      expect(vault.held, 0);
      expect(await File(native.path!).exists(), isFalse);
      expect(native.config!.sampleRate, 16000);
      expect(native.config!.numChannels, 1);
      expect(native.config!.encoder, AudioEncoder.wav);
      expect(native.cancellations, 1);
      expect(platform.permissions, 1);
    },
  );

  test('owner lost during permission cannot start native capture', () async {
    native.permissionBarrier = Completer<bool>();
    var current = true;
    final work = recorder.record(
      isCurrent: () => current,
      onCancel: () {},
      onState: (_) {},
      use: (_) async => fail('Stale owner imported'),
    );
    await native.permissionEntered.future;
    current = false;
    native.permissionBarrier!.complete(true);
    await native.disposed.future;
    expect(native.path, isNull);
    expect(vault.held, 1);
    expect(vault.imported, isNull);
    native.release.complete();
    await work;
    expect(vault.held, 0);
  });

  test('stop during start still acknowledges capture and settles', () async {
    native.startBarrier = Completer<void>();
    final states = <HermesVoiceState>[];
    final work = recorder.record(
      isCurrent: () => true,
      onCancel: () {},
      onState: states.add,
      use: (_) async => fail('Synthetic import should stop'),
    );
    final failure = expectLater(work, throwsFormatException);
    await native.entered.future;
    recorder.stop();
    native.startBarrier!.complete();
    await native.disposed.future;
    expect(states, contains(HermesVoiceState.recording));
    expect(states, contains(HermesVoiceState.importing));
    expect(vault.held, 1);
    native.release.complete();
    await failure;
    expect(vault.held, 0);
  });

  test(
    'permission denial creates no file or import and waits for native release',
    () async {
      native.granted = false;
      final states = <HermesVoiceState>[];
      final work = recorder.record(
        isCurrent: () => true,
        onCancel: () {},
        onState: states.add,
        use: (_) async => fail('Denied recording imported'),
      );
      await native.disposed.future;
      expect(states, contains(HermesVoiceState.permissionDenied));
      expect(native.path, isNull);
      expect(vault.held, 1);
      native.release.complete();
      await work;
      expect(vault.held, 0);
    },
  );

  test('partition cancellation fences a starting recorder', () async {
    native.startBarrier = Completer<void>();
    var cancelled = false;
    final work = recorder.record(
      isCurrent: () => !cancelled,
      onCancel: () {
        cancelled = true;
      },
      onState: (_) {},
      use: (_) async => fail('Departed recording imported'),
    );
    await native.entered.future;
    vault.cancel!();
    native.startBarrier!.complete();
    await native.disposed.future;
    native.release.complete();
    await work;
    expect(cancelled, isTrue);
    expect(vault.held, 0);
  });
  test(
    'native stop after permission loss fences import and waits for release',
    () async {
      final recording = Completer<void>();
      final states = <HermesVoiceState>[];
      final work = recorder.record(
        isCurrent: () => true,
        onCancel: () {},
        onState: (state) {
          states.add(state);
          if (state == HermesVoiceState.recording) recording.complete();
        },
        use: (_) async => fail('Interrupted recording imported'),
      );
      await recording.future;
      final path = native.path!;
      expect(await File(path).exists(), isTrue);
      native.granted = false;
      native.recording = false;
      native.events.add(RecordState.stop);
      await native.disposed.future;
      expect(states, contains(HermesVoiceState.interrupted));
      expect(states, isNot(contains(HermesVoiceState.importing)));
      expect(vault.imported, isNull);
      expect(vault.held, 1);
      expect(await File(path).exists(), isTrue);
      native.release.complete();
      await work;
      expect(vault.held, 0);
      expect(await File(path).exists(), isFalse);
      expect(states.last, HermesVoiceState.idle);
    },
  );
  testWidgets(
    'real 60-second bound stops mono WAV and selects voice semantics',
    (tester) async {
      // The take starts on the test's fake clock, so the production ceiling
      // Timer in AudioRecorderService runs on fake time. The doubles' file
      // I/O still needs the real event loop: settle alternates real turns
      // with microtask pumps without moving the fake clock.
      Future<void> settle(bool Function() done, String what) async {
        for (var turn = 0; turn < 2000 && !done(); turn++) {
          await tester.pump();
          if (!done()) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 1)),
            );
          }
        }
        expect(done(), isTrue, reason: '$what must settle (hang guard)');
      }

      Future<bool> wavExists() async =>
          (await tester.runAsync(() => File(native.path!).exists()))!;

      var maxDurations = 0;
      final states = <HermesVoiceState>[];
      // Captured rather than awaited with expectLater: a failed boundary
      // check must end the test, not leave it waiting on an unpumped take.
      var settled = false;
      Object? failure;
      unawaited(
        recorder
            .record(
              isCurrent: () => true,
              onCancel: () {},
              onState: states.add,
              onMaxDuration: () => maxDurations++,
              use: (_) async => fail('Synthetic import should stop'),
            )
            .then<void>((_) {}, onError: (Object error) => failure = error)
            .whenComplete(() => settled = true),
      );
      await settle(
        () => states.contains(HermesVoiceState.recording),
        'the take start',
      );

      await tester.pump(
        const Duration(seconds: 60) - const Duration(milliseconds: 1),
      );
      const early = 'the take must still record 1 ms before 60 s';
      expect(states.last, HermesVoiceState.recording, reason: early);
      expect(native.recording, isTrue, reason: early);
      expect(native.disposed.isCompleted, isFalse, reason: early);
      expect(maxDurations, 0, reason: early);
      expect(vault.imported, isNull, reason: early);

      await tester.pump(const Duration(milliseconds: 1));
      await settle(() => native.disposed.isCompleted, 'the 60 s auto-stop');
      expect(
        maxDurations,
        1,
        reason: 'the recorder must report its own ceiling to the composer',
      );
      expect(vault.imported!.kind, HermesMediaKind.voice);
      expect(vault.imported!.mimeType, 'audio/wav');
      expect(await wavExists(), isTrue);
      native.release.complete();
      await settle(() => settled, 'the take release');
      expect(failure, isFormatException);
      expect(await wavExists(), isFalse);

      await tester.pump(const Duration(seconds: 60));
      expect(maxDurations, 1, reason: 'the ceiling must stop a take once');
      expect(native.disposalCalls, 1);
      expect(vault.imports, 1);
    },
    // Hang guard only: the case runs in well under a second.
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'a permission probe releases its client and opens no vault file',
    () async {
      native.release.complete();
      expect(await recorder.hasPermission(), isTrue);
      expect(platform.permissions, 1);
      await native.disposed.future;
      expect(vault.held, 0);
      expect(native.path, isNull);
    },
  );

  test('a denied probe answers false without starting a take', () async {
    native.granted = false;
    native.release.complete();
    expect(await recorder.hasPermission(), isFalse);
    expect(vault.held, 0);
    expect(native.config, isNull);
  });

  test('amplitude reaches the composer while the take runs', () async {
    final amplitudes = <double>[];
    final subscription = recorder.amplitudeChanges.listen(amplitudes.add);
    final recording = Completer<void>();
    final work = recorder.record(
      isCurrent: () => true,
      onCancel: () {},
      onState: (state) {
        if (state == HermesVoiceState.recording) recording.complete();
      },
      use: (_) async => fail('Cancelled recording imported'),
    );
    await recording.future;
    native.amplitudes.add(Amplitude(current: -30, max: 0));
    await Future<void>.delayed(Duration.zero);
    recorder.cancel();
    await native.disposed.future;
    native.release.complete();
    await work;
    await subscription.cancel();
    expect(amplitudes, isNotEmpty);
    expect(amplitudes.first, closeTo(0.5, 0.001));
  });
}
