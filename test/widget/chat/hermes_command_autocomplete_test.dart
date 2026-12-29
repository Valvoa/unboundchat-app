// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_command_autocomplete.dart';
import 'package:unboundchat/features/hermes/hermes_command_catalog.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';

import '../../helpers/test_app.dart';

Finder _field() => find.byKey(const ValueKey('hermes-text-field'));
Finder _panel() => find.byKey(const ValueKey('hermes-command-autocomplete'));
Finder _row(String name) =>
    find.byKey(ValueKey('hermes-command-suggestion-$name'));

TextField _textField(WidgetTester tester) => tester.widget<TextField>(_field());

const _asset = HermesStoredMedia(
  version: HermesMediaAssetVersion('11111111-1111-4111-8111-111111111111', 1),
  direction: HermesMessageDirection.outbound,
  kind: HermesMediaKind.document,
  mimeType: 'text/plain',
  displayName: 'hermes-suggestion.txt',
  state: HermesMediaAssetState.ready,
  size: 3,
  sha256: null,
  ciphertextSize: null,
  ciphertextSha256: null,
);

/// Media picker that parks a draft asset in the composer and never returns.
final class _ParkedMediaPicker implements HermesMediaPickerPort {
  final _held = Completer<void>();

  @override
  Future<void> pick({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia asset) use,
    void Function(HermesMediaPickReport report)? onReport,
  }) async {
    final hold = isCurrent() ? use(_asset) : Future<void>.value();
    onReport?.call(const HermesMediaPickReport(accepted: 1, rejected: 0));
    await hold;
    await _held.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected export');
}

/// Voice recorder that stays in the recording state.
final class _ParkedVoiceRecorder implements HermesVoiceRecorderPort {
  final _held = Completer<void>();

  @override
  Future<void> record({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia asset) use,
    required void Function(HermesVoiceState state) onState,
    void Function()? onMaxDuration,
  }) async {
    onState(HermesVoiceState.recording);
    await _held.future;
  }

  @override
  Future<bool> hasPermission() async => true;

  @override
  Stream<double> get amplitudeChanges => const Stream<double>.empty();

  @override
  void cancel() {
    if (!_held.isCompleted) _held.complete();
  }

  @override
  void stop() {
    if (!_held.isCompleted) _held.complete();
  }
}

Widget _app({
  Future<void> Function(String)? send,
  HermesMediaPickerPort? mediaPicker,
  HermesVoiceRecorderPort? voiceRecorder,
}) => createTestApp(
  overrides: const [],
  child: Scaffold(
    body: HermesChatInput(
      onSend: send ?? (_) async {},
      mediaPicker: mediaPicker,
      voiceRecorder: voiceRecorder,
      onSendMedia: mediaPicker == null ? null : (_, _) async {},
    ),
  ),
);

Future<void> _type(WidgetTester tester, String value) async {
  await tester.tap(_field());
  await tester.pump();
  await tester.enterText(_field(), value);
  await tester.pump();
}

void main() {
  testWidgets('a bare slash offers every catalogued command', (tester) async {
    await tester.pumpWidget(_app());
    await _type(tester, '/');

    expect(_panel(), findsOneWidget);
    expect(hermesCommandCatalog, hasLength(49));
    expect(
      find.byKey(
        const ValueKey('hermes-command-suggestion-sethome'),
        skipOffstage: false,
      ),
      findsNothing,
    );
    // The panel scrolls, so rows below the fold are offstage but present.
    for (final command in hermesCommandCatalog) {
      expect(
        find.byKey(
          ValueKey('hermes-command-suggestion-${command.name}'),
          skipOffstage: false,
        ),
        findsOneWidget,
        reason: '/${command.name} is missing from the suggestions',
      );
    }

    // The command rows must not push the composer off screen: the panel stays
    // capped at its height fraction and scrolls the overflow instead.
    final screen =
        tester.view.physicalSize.height / tester.view.devicePixelRatio;
    expect(
      tester.getSize(_panel()).height,
      moreOrLessEquals(screen * hermesCommandAutocompleteHeightFraction),
    );
    final position = tester
        .state<ScrollableState>(
          find.descendant(of: _panel(), matching: find.byType(Scrollable)),
        )
        .position;
    expect(
      position.maxScrollExtent,
      greaterThan(0),
      reason: 'the suggestion list has to scroll, not overflow',
    );
  });

  testWidgets('a prefix lists exactly the catalog matches in order', (
    tester,
  ) async {
    await tester.pumpWidget(_app());
    await _type(tester, '/re');

    final expected = hermesCommandCatalog
        .map((command) => command.name)
        .where((name) => name.startsWith('re'))
        .toList();
    expect(expected, ['retry', 'reasoning', 'resume', 'refine', 'restart']);
    for (final name in expected) {
      expect(_row(name), findsOneWidget, reason: '/$name is missing');
    }
    expect(_row('stop'), findsNothing);
    final tops = expected.map((n) => tester.getTopLeft(_row(n)).dy).toList();
    expect(tops, orderedEquals([...tops]..sort()));
    expect(tops[0], tops[1], reason: 'short pills share the first row');
  });

  testWidgets('a prefix narrows the suggestions in catalog order', (
    tester,
  ) async {
    await tester.pumpWidget(_app());
    await _type(tester, '/st');

    expect(_row('stop'), findsOneWidget);
    expect(_row('status'), findsOneWidget);
    expect(_row('steer'), findsOneWidget);
    expect(_row('queue'), findsNothing);
    final order = [
      'stop',
      'status',
      'steer',
    ].map((name) => tester.getTopLeft(_row(name)).dy).toList();
    expect(order, orderedEquals([...order]..sort()));
  });

  testWidgets('every suggestion row stays tappable at 44 logical pixels', (
    tester,
  ) async {
    await tester.pumpWidget(_app());
    await _type(tester, '/st');

    for (final name in ['stop', 'status', 'steer']) {
      expect(tester.getSize(_row(name)).height, greaterThanOrEqualTo(44));
    }
  });

  testWidgets('tapping an argument command replaces the draft and closes', (
    tester,
  ) async {
    var sends = 0;
    await tester.pumpWidget(_app(send: (_) async => sends++));
    await _type(tester, '/mo');

    await tester.tap(_row('model'));
    await tester.pump();

    final field = _textField(tester);
    expect(field.controller!.text, '/model ');
    expect(
      field.controller!.selection,
      const TextSelection.collapsed(offset: 7),
    );
    expect(field.focusNode!.hasFocus, isTrue);
    expect(_panel(), findsNothing);
    expect(sends, 0);
  });

  testWidgets('a finger-speed tap still lands after frames pass', (
    tester,
  ) async {
    await tester.pumpWidget(_app(send: (_) async {}));
    await _type(tester, '/mo');

    // A real tap spans several frames. The text field's tap-outside handler
    // runs on pointer down; if the panel counted as "outside" it would drop
    // focus, close the panel, and the pointer up would hit nothing.
    final gesture = await tester.startGesture(tester.getCenter(_row('model')));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump(const Duration(milliseconds: 80));
    await gesture.up();
    await tester.pump();

    expect(_textField(tester).controller!.text, '/model ');
  });

  testWidgets('tapping an argument-free command inserts the bare literal', (
    tester,
  ) async {
    await tester.pumpWidget(_app());
    await _type(tester, '/sto');

    await tester.tap(_row('stop'));
    await tester.pump();

    final field = _textField(tester);
    expect(field.controller!.text, '/stop');
    expect(
      field.controller!.selection,
      const TextSelection.collapsed(offset: 5),
    );
    expect(_panel(), findsNothing);
  });

  testWidgets('an unmatched prefix closes the popup', (tester) async {
    await tester.pumpWidget(_app());
    await _type(tester, '/s');
    expect(_panel(), findsOneWidget);

    await tester.enterText(_field(), '/x');
    await tester.pump();

    expect(_panel(), findsNothing);
  });

  testWidgets('a slash inside prose never opens the popup', (tester) async {
    await tester.pumpWidget(_app());
    await _type(tester, ' /s');
    expect(_panel(), findsNothing);

    await tester.enterText(_field(), 'hello /s');
    await tester.pump();
    expect(_panel(), findsNothing);

    await tester.enterText(_field(), '/steer go');
    await tester.pump();
    expect(_panel(), findsNothing);
  });

  testWidgets('losing focus closes the popup', (tester) async {
    await tester.pumpWidget(_app());
    await _type(tester, '/s');
    expect(_panel(), findsOneWidget);

    _textField(tester).focusNode!.unfocus();
    await tester.pump();

    expect(_panel(), findsNothing);
  });

  testWidgets('a media draft suppresses the popup', (tester) async {
    final picker = _ParkedMediaPicker();
    await tester.pumpWidget(_app(mediaPicker: picker));
    await _type(tester, '/s');
    expect(_panel(), findsOneWidget);

    await tester.tap(find.byTooltip('Attach file'));
    await tester.pump();

    expect(
      find.byKey(
        const ValueKey(
          'media-draft-remove-11111111-1111-4111-8111-111111111111:1',
        ),
      ),
      findsOneWidget,
    );
    expect(_panel(), findsNothing);
  });

  testWidgets('an active recording suppresses the popup', (tester) async {
    final recorder = _ParkedVoiceRecorder();
    await tester.pumpWidget(
      _app(mediaPicker: _ParkedMediaPicker(), voiceRecorder: recorder),
    );

    // The mic only shows on an empty draft, so the hold starts first, and the
    // finger stays down for the whole assertion.
    final gesture = await tester.startGesture(
      tester.getCenter(find.byTooltip('Record voice')),
    );
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await tester.pump();
    await tester.pump();
    expect(find.text('Slide left to cancel'), findsOneWidget);

    await tester.enterText(_field(), '/s');
    await tester.pump();

    expect(_panel(), findsNothing);
    await gesture.up();
    await tester.pump();
    await tester.pump();
    recorder.cancel();
    await drainTimers(tester);
  });

  testWidgets('down then Enter accepts the highlight and does not send', (
    tester,
  ) async {
    var sends = 0;
    await tester.pumpWidget(_app(send: (_) async => sends++));
    await _type(tester, '/st');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    expect(_textField(tester).controller!.text, '/stop');
    expect(_panel(), findsNothing);
    expect(sends, 0);
  });

  testWidgets('down twice then Tab accepts the second suggestion', (
    tester,
  ) async {
    await tester.pumpWidget(_app());
    await _type(tester, '/st');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();

    expect(_textField(tester).controller!.text, '/status');
    expect(_panel(), findsNothing);
  });

  testWidgets('up wraps to the last suggestion', (tester) async {
    await tester.pumpWidget(_app());
    await _type(tester, '/st');

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();

    expect(_textField(tester).controller!.text, '/steer ');
  });

  testWidgets('Escape closes the popup and leaves the draft alone', (
    tester,
  ) async {
    await tester.pumpWidget(_app());
    await _type(tester, '/st');

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();

    expect(_panel(), findsNothing);
    expect(_textField(tester).controller!.text, '/st');

    // Typing again reopens it.
    await tester.enterText(_field(), '/sto');
    await tester.pump();
    expect(_panel(), findsOneWidget);
  });

  testWidgets('manually typed sethome sends unchanged without a suggestion', (
    tester,
  ) async {
    final sent = <String>[];
    await tester.pumpWidget(_app(send: (text) async => sent.add(text)));
    await _type(tester, '/sethome');

    expect(_panel(), findsNothing);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    expect(sent, ['/sethome']);
  });

  testWidgets('Enter with the popup closed still sends', (tester) async {
    final sent = <String>[];
    await tester.pumpWidget(_app(send: (text) async => sent.add(text)));
    await _type(tester, 'hello there');

    expect(_panel(), findsNothing);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    expect(sent, ['hello there']);
  });

  testWidgets('Enter with the popup open but no highlight still sends', (
    tester,
  ) async {
    final sent = <String>[];
    await tester.pumpWidget(_app(send: (text) async => sent.add(text)));
    await _type(tester, '/st');

    expect(_panel(), findsOneWidget);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    expect(sent, ['/st']);
  });
}
