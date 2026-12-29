// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';

import '../../helpers/test_app.dart';

final _field = find.byKey(const ValueKey('hermes-text-field'));
final _panel = find.byKey(const ValueKey('hermes-command-autocomplete'));

const _asset = HermesStoredMedia(
  version: HermesMediaAssetVersion('11111111-1111-4111-8111-111111111111', 1),
  direction: HermesMessageDirection.outbound,
  kind: HermesMediaKind.document,
  mimeType: 'text/plain',
  displayName: 'shortcut.txt',
  state: HermesMediaAssetState.ready,
  size: 3,
  sha256: null,
  ciphertextSize: null,
  ciphertextSha256: null,
);

final class _PendingPicker implements HermesMediaPickerPort {
  final selected = Completer<void>();

  @override
  Future<void> pick({
    required bool Function() isCurrent,
    required void Function() onCancel,
    required Future<void> Function(HermesStoredMedia asset) use,
    void Function(HermesMediaPickReport report)? onReport,
  }) async {
    await selected.future;
    final hold = isCurrent() ? use(_asset) : Future<void>.value();
    onReport?.call(const HermesMediaPickReport(accepted: 1, rejected: 0));
    await hold;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected media operation');
}

Widget _app({
  required Future<void> Function(String) send,
  bool enabled = true,
  HermesMediaPickerPort? picker,
  Future<void> Function(HermesStoredMedia, String)? sendMedia,
}) => createTestApp(
  overrides: const [],
  child: Scaffold(
    body: HermesChatInput(
      onSend: send,
      enabled: enabled,
      mediaPicker: picker,
      onSendMedia: sendMedia,
    ),
  ),
);

TextEditingController _controller(WidgetTester tester) =>
    tester.widget<TextField>(_field).controller!;

Future<void> _type(WidgetTester tester, String text) async {
  await tester.tap(_field);
  await tester.enterText(_field, text);
  await tester.pump();
}

Future<bool> _shiftEnter(
  WidgetTester tester, {
  LogicalKeyboardKey key = LogicalKeyboardKey.enter,
  LogicalKeyboardKey shift = LogicalKeyboardKey.shiftLeft,
}) async {
  final platform = _keyPlatform(key);
  await tester.sendKeyDownEvent(shift, platform: platform);
  final handled = await tester.sendKeyEvent(key, platform: platform);
  await tester.sendKeyUpEvent(shift, platform: platform);
  await tester.pump();
  return handled;
}

// Flutter's legacy Windows simulator has no numpad-Enter keycode. Keep the
// app's Windows override while delivering that logical key with Linux raw data.
String? _keyPlatform(LogicalKeyboardKey key) =>
    defaultTargetPlatform == TargetPlatform.windows &&
        key == LogicalKeyboardKey.numpadEnter
    ? 'linux'
    : null;

// Key simulation does not run the native text-input plugin. After verifying
// that a key is unconsumed, deliver the newline that plugin would insert.
Future<void> _platformNewline(WidgetTester tester) async {
  expect(
    tester.testTextInput.setClientArgs!['inputAction'],
    'TextInputAction.newline',
  );
  final value = _controller(tester).value;
  tester.testTextInput.updateEditingValue(
    value.replaced(value.selection, '\n'),
  );
  await tester.pump();
}

void _testWidgets(String description, WidgetTesterCallback body) {
  testWidgets(description, (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await body(tester);
    } finally {
      // Flutter checks foundation overrides before package:test tearDown runs.
      debugDefaultTargetPlatformOverride = null;
    }
  });
}

void main() {
  setUp(() {
    PlatformUI.debugIsDesktopOverride = true;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    PlatformUI.debugIsDesktopOverride = null;
  });

  _testWidgets('Linux IM newline with Shift sends without inserting newline', (
    tester,
  ) async {
    final sent = <String>[];
    await tester.pumpWidget(_app(send: (text) async => sent.add(text)));
    await _type(tester, 'Hello');
    await simulateKeyDownEvent(LogicalKeyboardKey.shiftLeft, platform: 'linux');
    await _platformNewline(tester);
    await simulateKeyUpEvent(LogicalKeyboardKey.shiftLeft, platform: 'linux');
    await tester.pumpAndSettle();

    expect(sent, ['Hello']);
    expect(_controller(tester).text, isEmpty);
  });

  _testWidgets('Linux IM path preserves pending and staged attachment guards', (
    tester,
  ) async {
    final sent = <String>[];
    final media = <(HermesStoredMedia, String)>[];
    final picker = _PendingPicker();
    await tester.pumpWidget(
      _app(
        send: (text) async => sent.add(text),
        picker: picker,
        sendMedia: (asset, caption) async => media.add((asset, caption)),
      ),
    );
    await tester.tap(find.byTooltip('Attach file'));
    await tester.pump();
    await _type(tester, 'Caption');
    await simulateKeyDownEvent(LogicalKeyboardKey.shiftLeft, platform: 'linux');
    await _platformNewline(tester);
    await simulateKeyUpEvent(LogicalKeyboardKey.shiftLeft, platform: 'linux');
    expect(sent, isEmpty);
    expect(media, isEmpty);
    expect(_controller(tester).text, 'Caption');

    picker.selected.complete();
    await tester.pump();
    await simulateKeyDownEvent(LogicalKeyboardKey.shiftLeft, platform: 'linux');
    await _platformNewline(tester);
    await simulateKeyUpEvent(LogicalKeyboardKey.shiftLeft, platform: 'linux');
    await tester.pumpAndSettle();
    expect(sent, isEmpty);
    expect(media, [(_asset, 'Caption')]);
    expect(_controller(tester).text, isEmpty);
  });

  for (final platform in [
    TargetPlatform.linux,
    TargetPlatform.windows,
    TargetPlatform.macOS,
  ]) {
    for (final key in [
      LogicalKeyboardKey.enter,
      LogicalKeyboardKey.numpadEnter,
    ]) {
      _testWidgets('$platform Shift+${key.keyLabel} sends exactly once', (
        tester,
      ) async {
        debugDefaultTargetPlatformOverride = platform;
        final sent = <String>[];
        await tester.pumpWidget(_app(send: (text) async => sent.add(text)));
        await _type(tester, 'Hello');

        expect(find.byTooltip('Send message (Shift+Enter)'), findsOneWidget);
        await _shiftEnter(tester, key: key);
        await tester.pumpAndSettle();

        expect(sent, ['Hello']);
        expect(_controller(tester).text, isEmpty);
      });

      _testWidgets(
        '$platform ${key.keyLabel} inserts a newline without sending',
        (tester) async {
          debugDefaultTargetPlatformOverride = platform;
          final sent = <String>[];
          await tester.pumpWidget(_app(send: (text) async => sent.add(text)));
          await _type(tester, 'Hello');

          expect(
            await tester.sendKeyEvent(key, platform: _keyPlatform(key)),
            isFalse,
          );
          await _platformNewline(tester);

          expect(sent, isEmpty);
          expect(_controller(tester).text, 'Hello\n');
        },
      );
    }
  }

  _testWidgets('right Shift also sends', (tester) async {
    final sent = <String>[];
    await tester.pumpWidget(_app(send: (text) async => sent.add(text)));
    await _type(tester, 'Hello');
    await _shiftEnter(tester, shift: LogicalKeyboardKey.shiftRight);
    await tester.pumpAndSettle();
    expect(sent, ['Hello']);
  });

  _testWidgets('empty and whitespace drafts do not send or insert a newline', (
    tester,
  ) async {
    final sent = <String>[];
    await tester.pumpWidget(_app(send: (text) async => sent.add(text)));
    for (final draft in ['', '   ']) {
      await _type(tester, draft);
      await _shiftEnter(tester);
      expect(sent, isEmpty);
      expect(_controller(tester).text, draft);
    }
  });

  _testWidgets('disabling a populated input prevents sending', (tester) async {
    final sent = <String>[];
    Future<void> send(String text) async => sent.add(text);
    await tester.pumpWidget(_app(send: send));
    await _type(tester, 'Hello');
    await tester.pumpWidget(_app(send: send, enabled: false));

    await _shiftEnter(tester);

    expect(sent, isEmpty);
    expect(_controller(tester).text, 'Hello');
  });

  for (final key in [
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.numpadEnter,
  ]) {
    _testWidgets('held Shift+${key.keyLabel} cannot send a subsequent draft', (
      tester,
    ) async {
      final sent = <String>[];
      await tester.pumpWidget(_app(send: (text) async => sent.add(text)));
      await _type(tester, 'First');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(key);
      await tester.pumpAndSettle();
      expect(sent, ['First']);

      await tester.enterText(_field, 'Next');
      await tester.sendKeyRepeatEvent(key);
      await tester.sendKeyRepeatEvent(key);
      await tester.pump();
      await tester.sendKeyUpEvent(key);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);

      expect(sent, ['First']);
      expect(_controller(tester).text, 'Next');
    });

    _testWidgets('Shift+${key.keyLabel} does not send composing text', (
      tester,
    ) async {
      final sent = <String>[];
      await tester.pumpWidget(_app(send: (text) async => sent.add(text)));
      await _type(tester, '日本語');
      final controller = _controller(tester);
      controller.value = controller.value.copyWith(
        composing: const TextRange(start: 0, end: 3),
      );
      await tester.pump();

      final composingValue = controller.value;
      expect(await _shiftEnter(tester, key: key), isFalse);
      expect(sent, isEmpty);
      expect(controller.value, composingValue);

      controller.value = const TextEditingValue(
        text: '日本語',
        selection: TextSelection.collapsed(offset: 3),
      );
      await _shiftEnter(tester, key: key);
      await tester.pumpAndSettle();
      expect(sent, ['日本語']);
    });
  }

  _testWidgets('submission lock protects a newer draft until settlement', (
    tester,
  ) async {
    final sent = <String>[];
    final settled = Completer<void>();
    await tester.pumpWidget(
      _app(
        send: (text) {
          sent.add(text);
          return settled.future;
        },
      ),
    );
    await _type(tester, 'First');
    await _shiftEnter(tester);
    expect(_controller(tester).text, 'First');
    await tester.enterText(_field, 'Next');
    await _shiftEnter(tester);
    expect(sent, ['First']);
    expect(_controller(tester).text, 'Next');

    settled.complete();
    await tester.pumpAndSettle();
    await _shiftEnter(tester);
    await tester.pumpAndSettle();
    expect(sent, ['First', 'Next']);
  });

  _testWidgets('pending selection blocks sending; staged attachment sends', (
    tester,
  ) async {
    final sent = <String>[];
    final media = <(HermesStoredMedia, String)>[];
    final picker = _PendingPicker();
    await tester.pumpWidget(
      _app(
        send: (text) async => sent.add(text),
        picker: picker,
        sendMedia: (asset, caption) async => media.add((asset, caption)),
      ),
    );
    await tester.tap(find.byTooltip('Attach file'));
    await tester.pump();
    await _type(tester, 'Caption');
    await _shiftEnter(tester);
    expect(sent, isEmpty);
    expect(media, isEmpty);
    expect(_controller(tester).text, 'Caption');

    picker.selected.complete();
    await tester.pump();
    await _shiftEnter(tester);
    await tester.pumpAndSettle();
    expect(sent, isEmpty);
    expect(media, [(_asset, 'Caption')]);
    expect(_controller(tester).text, isEmpty);
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    _testWidgets('$platform keeps its existing keyboard and submit behavior', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      PlatformUI.debugIsDesktopOverride = false;
      final sent = <String>[];
      await tester.pumpWidget(_app(send: (text) async => sent.add(text)));
      await _type(tester, 'Hello');

      expect(find.byTooltip('Send message'), findsOneWidget);
      expect(find.byTooltip('Send message (Shift+Enter)'), findsNothing);
      await _shiftEnter(tester);
      await _shiftEnter(tester, key: LogicalKeyboardKey.numpadEnter);
      expect(sent, isEmpty);

      await tester.enterText(_field, 'Mobile submit');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(sent, ['Mobile submit']);
    });
  }

  for (final shift in [false, true]) {
    for (final key in [
      LogicalKeyboardKey.enter,
      LogicalKeyboardKey.numpadEnter,
    ]) {
      for (final highlighted in [false, true]) {
        _testWidgets(
          '${shift ? 'Shift+' : ''}${key.keyLabel} preserves autocomplete '
          'with highlighted=$highlighted',
          (tester) async {
            final sent = <String>[];
            await tester.pumpWidget(_app(send: (text) async => sent.add(text)));
            await _type(tester, '/st');
            expect(_panel, findsOneWidget);
            if (highlighted) {
              await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
            }
            final handled = shift
                ? await _shiftEnter(tester, key: key)
                : await tester.sendKeyEvent(key);
            expect(handled, highlighted);
            if (!highlighted) {
              expect(_controller(tester).text, '/st');
              expect(_panel, findsOneWidget);
              await _platformNewline(tester);
            }
            await tester.pump();

            expect(sent, isEmpty);
            expect(_controller(tester).text, highlighted ? '/stop' : '/st\n');
            expect(_panel, findsNothing);
          },
        );
      }
    }
  }
}
