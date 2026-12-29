// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:record/record.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/composer_pills.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/file/file_picker_service.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/hermes/hermes_media_picker.dart';
import 'package:unboundchat/services/hermes/hermes_voice_recorder.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/voice/audio_recorder_service.dart';
import 'package:unboundchat/shared/widgets/composer/hold_to_record_control.dart';

import '../../helpers/test_app.dart';

final class _Platform implements TrustedPlatformInteractionRunner {
  @override
  Future<T> runTrustedPlatformInteraction<T>(Future<T> Function() action) =>
      action();
}

/// Joins the real recorder action before deleting the private WAV.
final class _Vault implements HermesMediaVaultPort {
  _Vault(this.root);
  final Directory root;
  int held = 0;
  int takes = 0;
  File? file;
  Completer<void> settled = Completer<void>();

  @override
  Future<T> withTemporaryFile<T>({
    HermesMediaAssetVersion? version,
    required String extension,
    required void Function() onCancel,
    required Future<T> Function(String path) action,
  }) async {
    held++;
    settled = Completer<void>();
    final temporary = File('${root.path}/${takes++}.$extension');
    file = temporary;
    await temporary.create();
    try {
      return await action(temporary.path);
    } finally {
      await temporary.delete();
      held--;
      settled.complete();
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected vault import');
}

/// Native release is independent of the UI cancel result.
final class _Native implements AudioRecorderClient {
  _Native({this.failStart = false, this.delayRelease = false});
  final bool failStart;
  final bool delayRelease;
  final entered = Completer<void>();
  final disposed = Completer<void>();
  final release = Completer<void>();
  final states = StreamController<RecordState>.broadcast();
  final amplitudes = StreamController<Amplitude>.broadcast();
  bool recording = false;
  int starts = 0;

  @override
  Future<bool> hasPermission() async => true;
  @override
  Future<void> start(RecordConfig config, {required String path}) async {
    starts++;
    entered.complete();
    if (failStart) throw StateError('Synthetic native start failure');
    recording = true;
  }

  @override
  Future<void> cancel() async => recording = false;
  @override
  Future<bool> isRecording() async => recording;
  @override
  Future<String?> stop() async => throw StateError('Unexpected send');
  @override
  Stream<RecordState> onStateChanged() => states.stream;
  @override
  Stream<Amplitude> onAmplitudeChanged(Duration interval) => amplitudes.stream;
  @override
  Future<void> dispose() async {
    disposed.complete();
    if (delayRelease) await release.future;
    if (starts == 0) {
      unawaited(states.close());
      unawaited(amplitudes.close());
      return;
    }
    await states.close();
    await amplitudes.close();
  }
}

Future<void> _flushUntil(WidgetTester tester, bool Function() settled) async {
  // Real disk I/O posts back into the widget clock. Alternate both clocks,
  // rather than awaiting a fake-clock continuation inside runAsync.
  final elapsed = Stopwatch()..start();
  while (!settled() && elapsed.elapsed < const Duration(seconds: 10)) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
    await tester.pump();
  }
  expect(settled(), isTrue, reason: 'native fixture did not settle');
}

void main() {
  setUp(initTestPreferences);

  for (final failStart in [false, true]) {
    testWidgets(
      'real recorder keeps vault held through delayed release, failed=$failStart',
      (tester) async {
        final root = await tester.runAsync(
          () => Directory.systemTemp.createTemp('hermes-native-composer-'),
        );
        addTearDown(() async {
          await tester.runAsync(() => root!.delete(recursive: true));
        });
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final vault = _Vault(root!);
        final platform = _Platform();
        final native = _Native(failStart: failStart, delayRelease: true);
        final retryNative = _Native();
        var clients = 0;
        final picker = HermesMediaPicker(
          files: FilePickerService(),
          vault: vault,
          platformInteractions: platform,
        );
        final recorder = HermesVoiceRecorder(
          vault: vault,
          picker: picker,
          platformInteractions: platform,
          createClient: () => switch (++clients) {
            2 => native,
            4 => retryNative,
            _ => _Native(), // Permission probes are independently disposed.
          },
        );
        var sends = 0;
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(
              body: HermesChatInput(
                onSend: (_) async => fail('Unexpected text send'),
                mediaPicker: picker,
                voiceRecorder: recorder,
                onSendMedia: (_, _) async => sends++,
              ),
            ),
          ),
        );
        Finder mic() => find.byTooltip('Record voice');
        PillIconButton button() => tester.widget(
          find.descendant(of: mic(), matching: find.byType(PillIconButton)),
        );
        final staleStart = button().onLongPressStart!;
        final gesture = await tester.startGesture(tester.getCenter(mic()));
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        await tester.pump();
        await tester.pump();
        await _flushUntil(tester, () => native.entered.isCompleted);
        await tester.pump();
        await tester.pump();
        if (!failStart) {
          expect(find.text('Slide left to cancel'), findsOneWidget);
          await gesture.moveBy(const Offset(-100, 0));
          await tester.pump();
        }
        await gesture.up();
        await tester.pump();
        await _flushUntil(tester, () => native.disposed.isCompleted);
        await tester.pump();
        expect(vault.held, 1);
        expect(await tester.runAsync(vault.file!.exists), isTrue);
        expect(button().onLongPressStart, isNull);
        final port =
            tester
                    .widget<HoldToRecordControl<HermesStoredMedia>>(
                      find.byType(HoldToRecordControl<HermesStoredMedia>),
                    )
                    .port
                as ComposerVoiceAdmissionPort;
        expect(port.admissionReason, ComposerVoiceStartReason.cleanupPending);
        staleStart(const LongPressStartDetails());
        await tester.pump();
        expect(native.starts, 1);
        expect(
          clients,
          2,
          reason: 'busy holds cannot even open a permission probe',
        );
        expect(sends, 0);
        await tester.pump(InteractionBudgets.storage);
        await tester.pump(InteractionBudgets.storage);
        final stalls = logs.where(
          (line) => line.contains('chat.recording_settlement.timed_out'),
        );
        expect(stalls, hasLength(1));
        expect(vault.held, 1);
        expect(await tester.runAsync(vault.file!.exists), isTrue);
        expect(button().onLongPressStart, isNull);

        native.release.complete();
        await _flushUntil(tester, () => vault.settled.isCompleted);
        await tester.pump();
        await tester.pump();
        expect(vault.held, 0);
        expect(await tester.runAsync(vault.file!.exists), isFalse);
        expect(port.admissionReason, isNull);
        await drainTimers(tester);
        final retry = await tester.startGesture(tester.getCenter(mic()));
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        await tester.pump();
        await tester.pump();
        await _flushUntil(tester, () => retryNative.entered.isCompleted);
        await tester.pump();
        await tester.pump();
        expect(retryNative.starts, 1);
        await retry.moveBy(const Offset(-100, 0));
        await tester.pump();
        await retry.up();
        await tester.pump();
        await _flushUntil(tester, () => vault.settled.isCompleted);
        await tester.pump();
        expect(sends, 0);
        expect(vault.held, 0);
        await tester.pumpWidget(const SizedBox());
        await drainTimers(tester);
      },
    );
  }
}
