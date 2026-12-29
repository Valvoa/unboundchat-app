// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/pin_pad.dart';
import 'package:unboundchat/shared/widgets/lock_overlay.dart';

void main() {
  testWidgets('PIN pad accepts six taps and physical keyboard backspace', (
    tester,
  ) async {
    var pin = '';
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => PinPad(
              length: 6,
              entered: pin.length,
              onDigit: (digit) => setState(() => pin += digit),
              onBackspace: () =>
                  setState(() => pin = pin.substring(0, pin.length - 1)),
              backspaceLabel: 'Backspace',
            ),
          ),
        ),
      ),
    );

    for (final digit in '123456'.split('')) {
      await tester.tap(find.text(digit));
      await tester.pump();
    }
    expect(pin, '123456');
    final semantics = tester.ensureSemantics();
    expect(tester.getSemantics(find.text('1')).label, '1');
    semantics.dispose();

    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();
    expect(pin, '12345');
    await tester.sendKeyEvent(LogicalKeyboardKey.digit6, character: '6');
    await tester.pump();
    expect(pin, '123456');
  });

  testWidgets('keyboard digits resume after lock cover is removed', (
    tester,
  ) async {
    var pin = '';
    final locked = ValueNotifier<bool>(false);
    addTearDown(locked.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: ValueListenableBuilder<bool>(
          valueListenable: locked,
          builder: (context, isLocked, _) => LockOverlay(
            locked: isLocked,
            lock: (_) => const ColoredBox(color: Colors.black),
            child: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) => PinPad(
                  length: 6,
                  entered: pin.length,
                  onDigit: (digit) => setState(() => pin += digit),
                  onBackspace: () =>
                      setState(() => pin = pin.substring(0, pin.length - 1)),
                  backspaceLabel: 'Backspace',
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.digit1, character: '1');
    await tester.pump();
    expect(pin, '1');
    locked.value = true;
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.digit2, character: '2');
    await tester.pump();
    expect(pin, '1');
    locked.value = false;
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.digit3, character: '3');
    await tester.pump();
    expect(pin, '13');
  });
}
