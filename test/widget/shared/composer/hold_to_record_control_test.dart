// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/composer/hold_to_record_control.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/composer_pills.dart';
import 'package:unboundchat/shared/widgets/composer/recording_overlay.dart';

import '../../../helpers/test_app.dart';

void main() {
  group('HoldToRecordControl', () {
    late _FakeRecorderPort port;
    late _RecordingObserverSpy observer;
    late List<String?> completed;
    late List<MethodCall> haptics;

    setUp(() {
      port = _FakeRecorderPort();
      observer = _RecordingObserverSpy();
      completed = <String?>[];
      haptics = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'HapticFeedback.vibrate') {
              haptics.add(call);
            }
            return null;
          });
    });

    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
      await port.dispose();
    });

    int selectionHaptics() => haptics
        .where((call) => call.arguments == 'HapticFeedbackType.selectionClick')
        .length;

    Future<void> pumpControl(
      WidgetTester tester, {
      bool keyboardMic = false,
    }) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: HoldToRecordControl<String>(
              port: port,
              observer: observer,
              onCompleted: completed.add,
              builder: (context, recording) {
                return Stack(
                  children: [
                    if (keyboardMic)
                      PillIconButton(
                        key: const ValueKey('keyboard-mic'),
                        icon: Icons.mic,
                        tooltip: 'Hold to record',
                        onTap: () {},
                        onLongPressStart: recording.onLongPressStart,
                        onLongPressEnd: recording.onLongPressEnd,
                        onLongPressCancel: recording.onLongPressCancel,
                      )
                    else
                      GestureDetector(
                        onLongPressStart: recording.onLongPressStart,
                        onLongPressMoveUpdate: recording.onLongPressMoveUpdate,
                        onLongPressEnd: (_) => recording.onLongPressEnd(),
                        onLongPressCancel: recording.onLongPressCancel,
                        behavior: HitTestBehavior.opaque,
                        child: const SizedBox(
                          key: ValueKey('mic'),
                          width: double.infinity,
                          height: 128,
                        ),
                      ),
                    if (recording.isRecording)
                      Positioned.fill(
                        child: ComposerRecordingOverlay(
                          amplitude: 0.5,
                          elapsed: recording.elapsed,
                          cancelArmed: recording.cancelArmed,
                          slideOffset: recording.slideOffset,
                          onHorizontalDragUpdate:
                              recording.onHorizontalDragUpdate,
                          onHorizontalDragEnd: recording.onHorizontalDragEnd,
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();
    }

    Future<TestGesture> beginHold(WidgetTester tester) async {
      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(const ValueKey('mic'))),
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await tester.pump();
      return gesture;
    }

    Future<void> focusMicrophone(WidgetTester tester) async {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final node = FocusManager.instance.primaryFocus;
      expect(node, isNotNull);
      var ownsMic = node!.context?.widget.key == const ValueKey('keyboard-mic');
      node.context?.visitAncestorElements((element) {
        ownsMic |= element.widget.key == const ValueKey('keyboard-mic');
        return !ownsMic;
      });
      expect(ownsMic, isTrue);
    }

    for (final key in [LogicalKeyboardKey.enter, LogicalKeyboardKey.space]) {
      testWidgets('keyboard hold $key records once and release delivers', (
        tester,
      ) async {
        await pumpControl(tester, keyboardMic: true);
        await focusMicrophone(tester);
        await tester.sendKeyDownEvent(key);
        await tester.pump();
        await tester.pump();
        expect(port.startCount, 1);
        expect(port.stopCount, 0);
        expect(find.text('Slide left to cancel'), findsOneWidget);
        await simulateKeyRepeatEvent(key);
        expect(port.startCount, 1);
        await tester.sendKeyUpEvent(key);
        await tester.pump();
        await tester.pump();
        expect(port.stopCount, 1);
        expect(port.cancelCount, 0);
        expect(completed, ['/recordings/take.m4a']);
        expect(observer.failures, isEmpty);
        await tester.pump(const Duration(seconds: 1));
      });
    }

    testWidgets('keyboard release during permission joins the recording', (
      tester,
    ) async {
      final permission = Completer<bool>();
      port.permissionResult = permission;
      await pumpControl(tester, keyboardMic: true);
      await focusMicrophone(tester);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(port.permissionCount, 1);
      expect(port.startCount, 0);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      expect(port.stopCount, 0);
      permission.complete(true);
      await tester.pump();
      await tester.pump();
      expect(port.startCount, 1);
      expect(port.stopCount, 1);
      expect(port.cancelCount, 0);
      expect(completed, ['/recordings/take.m4a']);
      expect(observer.failures, isEmpty);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('keyboard focus loss during permission cancels after join', (
      tester,
    ) async {
      final permission = Completer<bool>();
      port.permissionResult = permission;
      await pumpControl(tester, keyboardMic: true);
      await focusMicrophone(tester);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(port.permissionCount, 1);
      FocusManager.instance.primaryFocus!.unfocus();
      await tester.pump();
      permission.complete(true);
      await tester.pump();
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      expect(port.startCount, 1);
      expect(port.stopCount, 0);
      expect(port.cancelCount, 1);
      expect(completed, isEmpty);
      expect(observer.failures, isEmpty);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('hold starts once and release delivers the recording', (
      tester,
    ) async {
      await pumpControl(tester);

      final gesture = await beginHold(tester);
      expect(port.startCount, 1);
      expect(find.text('Slide left to cancel'), findsOneWidget);

      await gesture.up();
      await tester.pump();
      await tester.pump();

      expect(port.startCount, 1);
      expect(port.stopCount, 1);
      expect(port.cancelCount, 0);
      expect(completed, ['/recordings/take.m4a']);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('removal cancels an active recording', (tester) async {
      await pumpControl(tester);
      await beginHold(tester);
      expect(port.startCount, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(port.cancelCount, 1);
      expect(completed, isEmpty);
      expect(observer.traces, contains('dispose_cancel_returned'));
    });

    testWidgets('removal during permission never starts capture', (
      tester,
    ) async {
      port.permissionResult = Completer<bool>();
      await pumpControl(tester);
      await beginHold(tester);
      await tester.pumpWidget(const SizedBox.shrink());
      port.permissionResult!.complete(true);
      await tester.pump();
      expect(port.startCount, 0);
      expect(completed, isEmpty);
    });

    for (final admission in [false, true]) {
      testWidgets('removal joins pending start (admission: $admission)', (
        tester,
      ) async {
        if (admission) port = _AdmissionRecorderPort();
        port.startResult = Completer<bool>();
        await pumpControl(tester);
        await beginHold(tester);
        expect(port.startCount, 1);
        await tester.pumpWidget(const SizedBox.shrink());
        port.startResult!.complete(true);
        await tester.pump();
        await tester.pump();
        expect(port.cancelCount, 1);
        expect(completed, isEmpty);
        expect(observer.traces, contains('dispose_cancel_returned'));
      });
    }

    testWidgets('removal cancellation failure reaches the diagnostic owner', (
      tester,
    ) async {
      final failing = _AdmissionRecorderPort();
      port = failing;
      await pumpControl(tester);
      await beginHold(tester);
      failing.cancelThrows = true;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(observer.failures, ['cancel:cancelling']);
      expect(tester.takeException(), isNull);
    });

    testWidgets('sliding past the threshold arms cancel and discards', (
      tester,
    ) async {
      await pumpControl(tester);

      final gesture = await beginHold(tester);
      await gesture.moveBy(const Offset(-100, 0));
      await tester.pump();

      expect(find.text('Release to cancel'), findsOneWidget);
      expect(find.text('Slide left to cancel'), findsNothing);
      expect(selectionHaptics(), 1);

      await gesture.up();
      await tester.pump();
      await tester.pump();

      expect(port.cancelCount, 1);
      expect(port.stopCount, 0);
      expect(completed, isEmpty);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('sliding short of the threshold still sends the recording', (
      tester,
    ) async {
      await pumpControl(tester);

      final gesture = await beginHold(tester);
      await gesture.moveBy(const Offset(-60, 0));
      await tester.pump();

      expect(find.text('Slide left to cancel'), findsOneWidget);
      expect(selectionHaptics(), 0);

      await gesture.up();
      await tester.pump();
      await tester.pump();

      expect(port.stopCount, 1);
      expect(port.cancelCount, 0);
      expect(completed, ['/recordings/take.m4a']);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('review 4 cancel throw during start allows another hold', (
      tester,
    ) async {
      final richPort = _AdmissionRecorderPort();
      port = richPort;
      port.permissionResult = Completer<bool>();
      richPort.cancelThrows = true;
      await pumpControl(tester);
      final detector = tester.widget<GestureDetector>(
        find
            .ancestor(
              of: find.byKey(const ValueKey('mic')),
              matching: find.byType(GestureDetector),
            )
            .first,
      );
      detector.onLongPressStart!(const LongPressStartDetails());
      await tester.pump();
      detector.onLongPressCancel!();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(observer.failures, ['cancel:starting']);
      port.permissionResult!.complete(true);
      await tester.pump();
      expect(port.startCount, 0);
      richPort.cancelThrows = false;
      port.permissionResult = null;
      final retry = await beginHold(tester);
      expect(port.startCount, 1);
      await retry.up();
      await tester.pump();
      expect(completed, ['/recordings/take.m4a']);
      await drainTimers(tester);
    });

    testWidgets('the hold auto-stops after 60 seconds', (tester) async {
      await pumpControl(tester);

      final gesture = await beginHold(tester);
      for (var second = 0; second < 59; second++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(port.stopCount, 0);
      expect(find.text('00:59'), findsOneWidget);

      await tester.pump(const Duration(seconds: 1));
      await tester.pump();

      expect(port.stopCount, 1);
      expect(completed, ['/recordings/take.m4a']);
      expect(
        observer.traces,
        contains('ui_limit_reached'),
        reason: 'the 60 s ceiling must stay observable',
      );

      await gesture.up();
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('a native interruption mid-hold ends the recording cleanly', (
      tester,
    ) async {
      await pumpControl(tester);

      final gesture = await beginHold(tester);
      expect(find.text('Slide left to cancel'), findsOneWidget);

      port.emitNativeState(ComposerRecorderNativeState.idle);
      await tester.pump();
      await tester.pump();

      expect(
        find.text('Recording was interrupted. Please try again.'),
        findsOneWidget,
      );
      expect(find.text('Slide left to cancel'), findsNothing);
      expect(observer.interruptions, 1);
      expect(completed, isEmpty);

      await gesture.up();
      await tester.pump();
      await tester.pump();

      // The interruption already returned the machine to idle, so the release
      // must not reach the recorder at all.
      expect(port.stopCount, 0);
      expect(port.cancelCount, 0);
      await drainTimers(tester);
    });
  });
}

class _FakeRecorderPort implements ComposerVoiceRecorderPort<String> {
  final _nativeState =
      StreamController<ComposerRecorderNativeState>.broadcast();

  int permissionCount = 0;
  int startCount = 0;
  int stopCount = 0;
  int cancelCount = 0;
  bool permissionGranted = true;
  Completer<bool>? permissionResult;
  bool startSucceeds = true;
  Completer<bool>? startResult;
  String? stopResult = '/recordings/take.m4a';

  void emitNativeState(ComposerRecorderNativeState state) {
    _nativeState.add(state);
  }

  Future<void> dispose() => _nativeState.close();

  @override
  Future<bool> hasPermission() async {
    permissionCount++;
    final pending = permissionResult;
    if (pending != null) return pending.future;
    return permissionGranted;
  }

  @override
  Future<bool> start({required VoidCallback onMaxDuration}) async {
    startCount++;
    return startResult?.future ?? startSucceeds;
  }

  @override
  Future<String?> stop() async {
    stopCount++;
    return stopResult;
  }

  @override
  Future<void> cancel() async {
    cancelCount++;
  }

  @override
  Stream<ComposerRecorderNativeState> get nativeStateChanges =>
      _nativeState.stream;
}

class _RecordingObserverSpy implements ComposerRecordingObserver {
  final traces = <String>[];
  final failures = <String>[];
  int interruptions = 0;

  @override
  void trace(
    String phase, {
    ComposerRecordingPhase? interactionState,
    bool? hasPermission,
    bool? started,
    bool? hasResult,
  }) {
    traces.add(phase);
  }

  @override
  void startFailed(
    ComposerRecordingPhase phase, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    failures.add('start:${phase.name}');
  }

  @override
  void stopFailed(
    ComposerRecordingPhase phase, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    failures.add('stop:${phase.name}');
  }

  @override
  void cancelFailed(
    ComposerRecordingPhase phase, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    failures.add('cancel:${phase.name}');
  }

  @override
  void interrupted({
    required ComposerRecordingPhase phase,
    required ComposerRecorderNativeState nativeState,
  }) {
    interruptions++;
  }

  @override
  void hapticFailed(String intensity, Object error, StackTrace stackTrace) {
    failures.add('haptic:$intensity');
  }

  @override
  void releaseSubscription(Future<void> Function() cancel) {
    unawaited(cancel());
  }
}

class _AdmissionRecorderPort extends _FakeRecorderPort
    implements ComposerVoiceAdmissionPort {
  @override
  String refusalMessage(
    ComposerVoiceStartReason reason,
    AppLocalizations l10n,
  ) => l10n.voiceRecordingStartFailed;

  bool cancelThrows = false;
  final refusals = <ComposerVoiceStartReason>[];

  @override
  ComposerVoiceStartReason? get admissionReason => null;

  @override
  void reportRefusal(ComposerVoiceStartReason reason) => refusals.add(reason);

  @override
  Future<ComposerVoiceStartResult> startWithReason({
    required VoidCallback onMaxDuration,
  }) async {
    await start(onMaxDuration: onMaxDuration);
    return const ComposerVoiceStartResult.started();
  }

  @override
  Future<void> cancel() async {
    if (cancelThrows) throw StateError('Synthetic cancel failure');
    await super.cancel();
  }
}
