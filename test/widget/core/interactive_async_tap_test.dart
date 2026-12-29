// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/widgets/interactive.dart';

void main() {
  testWidgets('Tab visits actions and Enter and Space activate them', (
    tester,
  ) async {
    final calls = <String>[];
    await tester.pumpWidget(
      _TestHost(
        child: Row(
          children: [
            Interactive(
              semanticLabel: 'First action',
              style: InteractiveStyle.action,
              onTap: () => calls.add('first'),
              child: const Text('First'),
            ),
            Interactive(
              semanticLabel: 'Second action',
              style: InteractiveStyle.action,
              onTap: () => calls.add('second'),
              child: const Text('Second'),
            ),
          ],
        ),
      ),
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final first = find.byType(Interactive).first;
    final firstDecoration = tester.widget<AnimatedContainer>(
      find
          .descendant(of: first, matching: find.byType(AnimatedContainer))
          .first,
    );
    expect((firstDecoration.decoration as BoxDecoration).boxShadow, isNotEmpty);
    final firstSemantics = tester.widget<Semantics>(
      find.descendant(
        of: first,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Semantics && widget.properties.label == 'First action',
        ),
      ),
    );
    expect(firstSemantics.properties.label, 'First action');
    expect(firstSemantics.properties.button, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final secondDecoration = tester.widget<AnimatedContainer>(
      find
          .descendant(
            of: find.byType(Interactive).last,
            matching: find.byType(AnimatedContainer),
          )
          .first,
    );
    expect(
      (secondDecoration.decoration as BoxDecoration).boxShadow,
      isNotEmpty,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(calls, ['first', 'second']);
  });
  testWidgets('onTapAsync invokes the handler once', (tester) async {
    var calls = 0;

    await tester.pumpWidget(
      _TestHost(
        child: Interactive(
          onTapAsync: () async {
            calls++;
          },
          child: const _TapTarget(),
        ),
      ),
    );

    await tester.tap(find.byKey(_tapTargetKey));
    await tester.pump();

    expect(calls, 1);
  });

  testWidgets('pending onTapAsync ignores repeat taps', (tester) async {
    final action = Completer<void>();
    var calls = 0;

    await tester.pumpWidget(
      _TestHost(
        child: Interactive(
          onTapAsync: () {
            calls++;
            return action.future;
          },
          child: const _TapTarget(),
        ),
      ),
    );

    await tester.tap(find.byKey(_tapTargetKey));
    await tester.tap(find.byKey(_tapTargetKey));
    await tester.tap(find.byKey(_tapTargetKey));
    await tester.tap(find.byKey(_tapTargetKey));

    expect(calls, 1);

    action.complete();
    await tester.pump();
  });

  testWidgets('builder observes busy until the future completes', (
    tester,
  ) async {
    final action = Completer<void>();
    final busyStates = <bool>[];

    await tester.pumpWidget(
      _TestHost(
        child: Interactive(
          semanticLabel: 'Async action',
          onTapAsync: () => action.future,
          builder: (context, state, child) {
            busyStates.add(state.busy);
            return const _TapTarget();
          },
        ),
      ),
    );

    expect(busyStates.last, isFalse);

    await tester.tap(find.byKey(_tapTargetKey));
    await tester.pump();

    expect(busyStates.last, isTrue);
    expect(
      tester
          .widget<Opacity>(
            find.ancestor(
              of: find.byKey(_tapTargetKey),
              matching: find.byType(Opacity),
            ),
          )
          .opacity,
      0.5,
    );
    final busySemantics = tester.widget<Semantics>(
      find.byWidgetPredicate(
        (widget) =>
            widget is Semantics && widget.properties.label == 'Async action',
      ),
    );
    expect(busySemantics.properties.button, isTrue);
    expect(busySemantics.properties.enabled, isFalse);

    action.complete();
    await tester.pump();
    await tester.pump();

    expect(busyStates.last, isFalse);
    final readySemantics = tester.widget<Semantics>(
      find.byWidgetPredicate(
        (widget) =>
            widget is Semantics && widget.properties.label == 'Async action',
      ),
    );
    expect(readySemantics.properties.enabled, isTrue);
  });

  testWidgets('busy clears and async errors propagate', (tester) async {
    final busyStates = <bool>[];
    final error = StateError('async tap failed');
    final surfacedError = Completer<Object>();

    await runZonedGuarded(() async {
      final action = Completer<void>();
      await tester.pumpWidget(
        _TestHost(
          child: Interactive(
            onTapAsync: () => action.future,
            builder: (context, state, child) {
              busyStates.add(state.busy);
              return const _TapTarget();
            },
          ),
        ),
      );

      final detector = tester.widget<GestureDetector>(
        find.descendant(
          of: find.byType(Interactive),
          matching: find.byType(GestureDetector),
        ),
      );
      detector.onTapUp!(TapUpDetails(kind: PointerDeviceKind.touch));
      await tester.pump();
      expect(busyStates.last, isTrue);

      action.completeError(error);
    }, (caught, stackTrace) => surfacedError.complete(caught));
    await tester.pumpAndSettle();

    expect(surfacedError.isCompleted, isTrue);
    expect(await surfacedError.future, same(error));
    expect(busyStates.last, isFalse);
  });

  testWidgets('unmounting while onTapAsync is pending is safe', (tester) async {
    final action = Completer<void>();

    await tester.pumpWidget(
      _TestHost(
        child: Interactive(
          onTapAsync: () => action.future,
          child: const _TapTarget(),
        ),
      ),
    );

    await tester.tap(find.byKey(_tapTargetKey));
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());

    action.complete();
    await tester.pump();

    expect(tester.takeException(), isNull);
  });

  testWidgets('synchronous onTap behavior is unchanged', (tester) async {
    var calls = 0;

    await tester.pumpWidget(
      _TestHost(
        child: Interactive(onTap: () => calls++, child: const _TapTarget()),
      ),
    );

    await tester.tap(find.byKey(_tapTargetKey));
    await tester.tap(find.byKey(_tapTargetKey));

    expect(calls, 2);
  });

  test('onTap and onTapAsync are mutually exclusive', () {
    expect(
      () => Interactive(
        onTap: () {},
        onTapAsync: () async {},
        child: const SizedBox.shrink(),
      ),
      throwsAssertionError,
    );
  });
}

const _tapTargetKey = ValueKey('interactive-tap-target');

class _TapTarget extends StatelessWidget {
  const _TapTarget();

  @override
  Widget build(BuildContext context) {
    return const SizedBox(
      key: _tapTargetKey,
      width: 24,
      height: 24,
      child: Text('Tap'),
    );
  }
}

class _TestHost extends StatelessWidget {
  const _TestHost({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      theme: ThemeData(
        extensions: [
          AppChroma.from(
            brightness: Brightness.light,
            seed: const Color(0xFF315BE8),
          ),
        ],
      ),
      home: Scaffold(body: Center(child: child)),
    );
  }
}
