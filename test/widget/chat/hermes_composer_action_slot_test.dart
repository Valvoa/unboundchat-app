// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/composer_action_target.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input/composer_pills.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';

const _fileAsset = HermesStoredMedia(
  version: HermesMediaAssetVersion('11111111-1111-4111-8111-111111111111', 1),
  direction: HermesMessageDirection.outbound,
  kind: HermesMediaKind.document,
  mimeType: 'text/plain',
  displayName: 'Synthetic slot attachment.txt',
  state: HermesMediaAssetState.ready,
  size: 3,
  sha256: null,
  ciphertextSize: null,
  ciphertextSha256: null,
);

const _voiceAsset = HermesStoredMedia(
  version: HermesMediaAssetVersion('22222222-2222-4222-8222-222222222222', 1),
  direction: HermesMessageDirection.outbound,
  kind: HermesMediaKind.voice,
  mimeType: 'audio/wav',
  displayName: 'slot-voice.wav',
  state: HermesMediaAssetState.ready,
  size: 48,
  sha256: null,
  ciphertextSize: null,
  ciphertextSha256: null,
);

/// Parks inside `pick` exactly as the real picker does, so the composer keeps
/// the draft on screen while the test inspects the slot.
final class _ParkedPicker implements HermesMediaPickerPort {
  int picks = 0;

  @override
  Future<void> pick({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia) use,
    void Function(HermesMediaPickReport report)? onReport,
  }) async {
    picks++;
    final hold = isCurrent() ? use(_fileAsset) : Future<void>.value();
    onReport?.call(const HermesMediaPickReport(accepted: 1, rejected: 0));
    await hold;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected picker call');
}

/// One long `record()` call owns the take, exactly like the vault recorder;
/// `stop`/`cancel` only decide what that call does with it.
final class _HoldRecorder implements HermesVoiceRecorderPort {
  _HoldRecorder({this.noSpeech = false});
  final bool noSpeech;
  int records = 0;
  int cancels = 0;
  Completer<bool>? _choice;
  final _amplitude = StreamController<double>.broadcast();

  Future<void> dispose() => _amplitude.close();

  @override
  Future<bool> hasPermission() async => true;

  @override
  Stream<double> get amplitudeChanges => _amplitude.stream;

  @override
  void stop() {
    final choice = _choice;
    if (choice != null && !choice.isCompleted) choice.complete(true);
  }

  @override
  void cancel() {
    final choice = _choice;
    if (choice != null && !choice.isCompleted) {
      cancels++;
      choice.complete(false);
    }
  }

  @override
  Future<void> record({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required void Function(HermesVoiceState) onState,
    required Future<void> Function(HermesStoredMedia) use,
    void Function()? onMaxDuration,
  }) async {
    records++;
    final choice = Completer<bool>();
    _choice = choice;
    onState(HermesVoiceState.starting);
    try {
      onState(HermesVoiceState.recording);
      if (!await choice.future) return;
      if (noSpeech) {
        onState(HermesVoiceState.noSpeech);
        return;
      }
      await use(_voiceAsset);
    } finally {
      _choice = null;
      onState(HermesVoiceState.idle);
    }
  }
}

Finder _slot() => find.byKey(const ValueKey('hermes-send-button'));
Finder _field() => find.byKey(const ValueKey('hermes-text-field'));
Finder _micFace() => find.bySemanticsLabel('Record voice');
Finder _sendFace() => find.bySemanticsLabel('Send message');

PillIconButton _mic(WidgetTester tester) => tester.widget<PillIconButton>(
  find.descendant(
    of: find.byTooltip('Record voice'),
    matching: find.byType(PillIconButton),
  ),
);

void main() {
  setUp(initTestPreferences);

  Widget composer({
    HermesMediaPickerPort? picker,
    HermesVoiceRecorderPort? recorder,
    Future<void> Function(String)? onSend,
    Future<void> Function(HermesStoredMedia, String)? onSendMedia,
    bool reduceMotion = false,
    int? replyId,
  }) {
    final input = HermesChatInput(
      onSend: onSend ?? (_) async {},
      mediaPicker: picker,
      voiceRecorder: recorder,
      onSendMedia: onSendMedia,
      replyTargetLocalMessageId: replyId,
    );
    return createTestApp(
      overrides: const [],
      child: Scaffold(
        body: reduceMotion
            ? MediaQuery(
                data: const MediaQueryData(disableAnimations: true),
                child: input,
              )
            : input,
      ),
    );
  }

  testWidgets('holding the mic records without a tooltip or tap hint', (
    tester,
  ) async {
    final recorder = _HoldRecorder();
    addTearDown(recorder.dispose);
    await tester.pumpWidget(
      composer(picker: _ParkedPicker(), recorder: recorder),
    );
    await tester.pumpAndSettle();
    final hold = await tester.startGesture(tester.getCenter(_slot()));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
    await tester.pump();
    expect(recorder.records, 1);
    expect(find.text('Record voice'), findsNothing);
    expect(find.text('Hold to record voice message'), findsNothing);
    await hold.moveBy(const Offset(-150, 0));
    await hold.up();
    await tester.pumpAndSettle();
  });

  testWidgets('a held unavailable mic never shows a recording caption', (
    tester,
  ) async {
    final recorder = _HoldRecorder();
    addTearDown(recorder.dispose);
    await tester.pumpWidget(
      composer(picker: _ParkedPicker(), recorder: recorder, replyId: 7),
    );
    await tester.pumpAndSettle();
    final hold = await tester.startGesture(tester.getCenter(_slot()));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      recorder.records,
      0,
      reason: 'selected replies still block recording',
    );
    expect(find.text('Record voice'), findsNothing);
    await hold.up();
    await tester.pumpAndSettle();
  });

  testWidgets('silent Hermes take sends nothing and shows no speech', (
    tester,
  ) async {
    final recorder = _HoldRecorder(noSpeech: true);
    addTearDown(recorder.dispose);
    var sends = 0;
    await tester.pumpWidget(
      composer(
        picker: _ParkedPicker(),
        recorder: recorder,
        onSendMedia: (_, _) async {
          sends++;
        },
      ),
    );
    await tester.pumpAndSettle();
    final hold = await tester.startGesture(tester.getCenter(_slot()));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 100));
    await tester.pump();
    expect(recorder.records, 1);
    await hold.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(sends, 0);
    expect(find.text('No speech detected.'), findsOneWidget);
    expect(
      find.text('Recording was interrupted. Please try again.'),
      findsNothing,
    );
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('tapping the mic shows the hold hint without recording', (
    tester,
  ) async {
    final recorder = _HoldRecorder();
    addTearDown(recorder.dispose);
    await tester.pumpWidget(
      composer(picker: _ParkedPicker(), recorder: recorder),
    );
    await tester.pumpAndSettle();
    await tester.tap(_slot());
    await tester.pump();
    expect(recorder.records, 0);
    expect(find.text('Hold to record voice message'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('an empty composer offers the mic and nothing else', (
    tester,
  ) async {
    final recorder = _HoldRecorder();
    addTearDown(recorder.dispose);
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      composer(picker: _ParkedPicker(), recorder: recorder),
    );
    await tester.pumpAndSettle();

    expect(_slot(), findsOneWidget);
    expect(
      find.descendant(of: _slot(), matching: find.byType(PillIconButton)),
      findsOneWidget,
    );
    expect(_micFace(), findsOneWidget);
    expect(_sendFace(), findsNothing);
    expect(find.byType(PillSendButton), findsNothing);
    handle.dispose();
  });

  testWidgets('one typed character morphs the slot into send', (tester) async {
    final recorder = _HoldRecorder();
    addTearDown(recorder.dispose);
    final sent = <String>[];
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      composer(
        picker: _ParkedPicker(),
        recorder: recorder,
        onSend: (text) async => sent.add(text),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(_field(), 'h');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(_sendFace(), findsOneWidget);
    expect(_micFace(), findsNothing);
    expect(_slot(), findsOneWidget);
    expect(tester.widget<ComposerActionTarget>(_slot()).onActivate, isNotNull);

    await tester.tap(_slot());
    await tester.pumpAndSettle();
    expect(sent, ['h']);

    // Deleting the only character brings the mic straight back.
    await tester.enterText(_field(), '');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(_micFace(), findsOneWidget);
    expect(_sendFace(), findsNothing);
    handle.dispose();
  });

  testWidgets('a media draft with a blank caption shows send, not the mic', (
    tester,
  ) async {
    final recorder = _HoldRecorder();
    addTearDown(recorder.dispose);
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      composer(
        picker: _ParkedPicker(),
        recorder: recorder,
        onSendMedia: (_, _) async {},
      ),
    );
    await tester.pumpAndSettle();
    expect(_micFace(), findsOneWidget);

    await tester.tap(find.byTooltip('Attach file'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(
      find.byKey(
        const ValueKey(
          'media-draft-remove-11111111-1111-4111-8111-111111111111:1',
        ),
      ),
      findsOneWidget,
    );
    expect(tester.widget<TextField>(_field()).controller!.text, isEmpty);
    expect(_sendFace(), findsOneWidget);
    expect(_micFace(), findsNothing);
    expect(tester.widget<ComposerActionTarget>(_slot()).onActivate, isNotNull);
    handle.dispose();
  });

  testWidgets('the morph never reflows the composer row', (tester) async {
    final recorder = _HoldRecorder();
    addTearDown(recorder.dispose);
    await tester.pumpWidget(
      composer(picker: _ParkedPicker(), recorder: recorder),
    );
    await tester.pumpAndSettle();

    final slotBefore = tester.getRect(_slot());
    final attachBefore = tester.getRect(find.byTooltip('Attach file'));

    await tester.enterText(_field(), 'h');
    await tester.pumpAndSettle();

    expect(tester.getRect(_slot()), slotBefore);
    expect(tester.getRect(find.byTooltip('Attach file')), attachBefore);
    expect(slotBefore.width, 44);
    expect(slotBefore.height, 44);
  });

  testWidgets('reduced motion swaps the face in a single frame', (
    tester,
  ) async {
    final recorder = _HoldRecorder();
    addTearDown(recorder.dispose);
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      composer(picker: _ParkedPicker(), recorder: recorder, reduceMotion: true),
    );
    await tester.pumpAndSettle();
    expect(_micFace(), findsOneWidget);

    await tester.enterText(_field(), 'h');
    await tester.pump(Duration.zero);

    expect(_sendFace(), findsOneWidget);
    expect(_micFace(), findsNothing);
    handle.dispose();
  });

  for (final hasPicker in [false, true]) {
    testWidgets(
      'missing recorder keeps an explanatory mic; picker=$hasPicker',
      (tester) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final handle = tester.ensureSemantics();
        await tester.pumpWidget(
          composer(picker: hasPicker ? _ParkedPicker() : null),
        );
        await tester.pumpAndSettle();
        expect(_micFace(), findsOneWidget);
        expect(_sendFace(), findsNothing);
        expect(_mic(tester).onLongPressStart, isNull);
        expect(
          tester.widget<ComposerActionTarget>(_slot()).onActivate,
          isNotNull,
        );
        final l10n = AppLocalizations.of(
          tester.element(find.byType(HermesChatInput)),
        )!;
        await tester.tap(_slot());
        await tester.pump();
        expect(
          find.text(l10n.agentProblemUnavailable(l10n.hermes)),
          findsOneWidget,
        );
        expect(logs.join(), contains('event=chat.recording_admission.blocked'));
        expect(logs.join(), contains('reason=recorder_missing'));
        expect(find.text('Hold to record voice message'), findsNothing);
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        handle.dispose();
      },
    );
  }

  testWidgets('an in-flight send holds the slot on the spinner', (
    tester,
  ) async {
    final recorder = _HoldRecorder();
    addTearDown(recorder.dispose);
    final barrier = Completer<void>();
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      composer(
        picker: _ParkedPicker(),
        recorder: recorder,
        onSend: (_) async => barrier.future,
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(_field(), 'h');
    await tester.pumpAndSettle();
    await tester.tap(_slot());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(_sendFace(), findsNothing);
    expect(_micFace(), findsNothing);
    expect(tester.widget<ComposerActionTarget>(_slot()).onActivate, isNull);

    barrier.complete();
    await tester.pumpAndSettle();
    // The draft was consumed, so the slot lands back on the mic.
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(_micFace(), findsOneWidget);
    handle.dispose();
  });

  testWidgets('holding the morph slot records and releasing sends', (
    tester,
  ) async {
    final recorder = _HoldRecorder();
    addTearDown(recorder.dispose);
    final sent = <(HermesStoredMedia, String)>[];
    await tester.pumpWidget(
      composer(
        picker: _ParkedPicker(),
        recorder: recorder,
        onSendMedia: (asset, caption) async => sent.add((asset, caption)),
      ),
    );
    await tester.pumpAndSettle();

    final gesture = await tester.startGesture(tester.getCenter(_slot()));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await tester.pump();
    await tester.pump();

    expect(recorder.records, 1);
    expect(find.text('Slide left to cancel'), findsOneWidget);

    await gesture.up();
    await tester.pump();
    await tester.pumpAndSettle();

    expect(sent.length, 1);
    expect(sent.single.$1.displayName, _voiceAsset.displayName);
    expect(recorder.cancels, 0);
    await drainTimers(tester);
  });

  testWidgets('typing during a hold keeps the mic bound to the gesture', (
    tester,
  ) async {
    final recorder = _HoldRecorder();
    addTearDown(recorder.dispose);
    final sent = <(HermesStoredMedia, String)>[];
    await tester.pumpWidget(
      composer(
        picker: _ParkedPicker(),
        recorder: recorder,
        onSendMedia: (asset, caption) async => sent.add((asset, caption)),
      ),
    );
    await tester.pumpAndSettle();

    final gesture = await tester.startGesture(tester.getCenter(_slot()));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await tester.pump();
    await tester.pump();
    expect(recorder.records, 1);

    // The command autocomplete does exactly this: text arrives mid-hold.
    await tester.enterText(_field(), '/s');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.byTooltip('Record voice'), findsOneWidget);
    expect(_mic(tester).onLongPressEnd, isNotNull);

    await gesture.up();
    await tester.pump();
    await tester.pumpAndSettle();

    expect(sent.length, 1);
    await drainTimers(tester);
  });
}
