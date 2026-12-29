// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/lock_overlay.dart';
import 'package:unboundchat/shared/widgets/open_rail/theme_reveal.dart';

const _overlayKey = ValueKey('themeRevealOverlay');

void main() {
  for (final boundary in [
    'lock',
    'unresolved',
    'partition error',
    'new account',
  ]) {
    testWidgets('explicit reveal cannot cover $boundary with private pixels', (
      tester,
    ) async {
      final scene = _PrivacyScene();
      addTearDown(scene.dispose);
      await tester.pumpWidget(scene.widget);
      final reveal = scene.reveal(() => scene.set(color: Colors.blue));
      await tester.pump();
      await tester.pump();
      expect(find.byKey(_overlayKey), findsOneWidget);

      scene.cross(boundary);
      await tester.pump();
      expect(find.byKey(_overlayKey), findsNothing);
      expect(await scene.corner(tester), Colors.red.toARGB32());
      await tester.pump();
      await reveal;
      expect(ThemeReveal.isCapturing, isFalse);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a delayed theme apply cannot publish after lock and unlock', (
    tester,
  ) async {
    final scene = _PrivacyScene();
    addTearDown(scene.dispose);
    final apply = Completer<void>();
    addTearDown(() {
      if (!apply.isCompleted) apply.complete();
    });
    await tester.pumpWidget(scene.widget);
    final reveal = scene.reveal(() => apply.future);
    await tester.pump();
    await tester.pump();
    expect(ThemeReveal.isCapturing, isTrue);

    scene.set(locked: true);
    await tester.pump();
    expect(await scene.corner(tester), Colors.red.toARGB32());
    scene.set(locked: false, color: Colors.blue);
    await tester.pump();
    apply.complete();
    await tester.pump();
    await reveal;
    expect(find.byKey(_overlayKey), findsNothing);
    expect(await scene.corner(tester), Colors.blue.toARGB32());
    expect(ThemeReveal.isCapturing, isFalse);
  });

  testWidgets('A to B to A cannot revive an earlier account capture', (
    tester,
  ) async {
    final scene = _PrivacyScene();
    addTearDown(scene.dispose);
    final apply = Completer<void>();
    addTearDown(() {
      if (!apply.isCompleted) apply.complete();
    });
    await tester.pumpWidget(scene.widget);
    final reveal = scene.reveal(() => apply.future);
    await tester.pump();
    await tester.pump();
    final originalScope = scene.scope;
    scene.set(scope: Object(), color: Colors.red);
    await tester.pump();
    scene.set(scope: originalScope, color: Colors.blue);
    await tester.pump();
    apply.complete();
    await tester.pump();
    await reveal;
    expect(find.byKey(_overlayKey), findsNothing);
    expect(await scene.corner(tester), Colors.blue.toARGB32());
  });

  testWidgets(
    'privacy changes during asynchronous capture still apply intent',
    (tester) async {
      final scene = _PrivacyScene();
      addTearDown(scene.dispose);
      await tester.pumpWidget(scene.widget);
      var applies = 0;
      final reveal = scene.reveal(() => applies++);
      scene.set(locked: true);
      await tester.pump();
      await tester.pump();
      await reveal;
      expect(applies, 1);
      expect(find.byKey(_overlayKey), findsNothing);
      expect(await scene.corner(tester), Colors.red.toARGB32());
      expect(ThemeReveal.isCapturing, isFalse);
    },
  );

  testWidgets('a blocked explicit choice changes theme without capturing', (
    tester,
  ) async {
    final scene = _PrivacyScene()..set(locked: true);
    addTearDown(scene.dispose);
    await tester.pumpWidget(scene.widget);
    var applies = 0;
    await scene.reveal(() => applies++);
    await tester.pump();
    expect(applies, 1);
    expect(find.byKey(_overlayKey), findsNothing);
    expect(await scene.corner(tester), Colors.red.toARGB32());
  });

  for (final boundary in [
    'lock',
    'unresolved',
    'partition error',
    'new account',
  ]) {
    testWidgets('system reveal discards pixels when entering $boundary', (
      tester,
    ) async {
      final scene = _PrivacyScene();
      addTearDown(scene.dispose);
      await tester.pumpWidget(scene.widget);
      scene.set(brightness: Brightness.dark, color: Colors.blue);
      await tester.pump();
      expect(find.byKey(_overlayKey), findsOneWidget);
      scene.cross(boundary);
      await tester.pump();
      expect(find.byKey(_overlayKey), findsNothing);
      expect(await scene.corner(tester), Colors.red.toARGB32());
      await tester.pump(const Duration(seconds: 2));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('same-frame brightness and account change never reuse pixels', (
    tester,
  ) async {
    final scene = _PrivacyScene();
    addTearDown(scene.dispose);
    await tester.pumpWidget(scene.widget);
    scene.set(scope: Object(), brightness: Brightness.dark, color: Colors.red);
    await tester.pump();
    expect(find.byKey(_overlayKey), findsNothing);
    expect(await scene.corner(tester), Colors.red.toARGB32());
    // A later brightness change may capture only the new owner's painted frame.
    scene.set(brightness: Brightness.light, color: Colors.blue);
    await tester.pump();
    expect(find.byKey(_overlayKey), findsOneWidget);
    expect(await scene.corner(tester), Colors.red.toARGB32());
    await tester.pumpAndSettle();
    expect(await scene.corner(tester), Colors.blue.toARGB32());
  });

  testWidgets('live reduced motion releases an explicit reveal', (
    tester,
  ) async {
    final scene = _PrivacyScene();
    addTearDown(scene.dispose);
    await tester.pumpWidget(scene.widget);
    final reveal = scene.reveal(() => scene.set(color: Colors.blue));
    await tester.pump();
    await tester.pump();
    scene.set(reduce: true);
    await tester.pump();
    await tester.pump();
    await reveal;
    expect(find.byKey(_overlayKey), findsNothing);
    expect(await scene.corner(tester), Colors.blue.toARGB32());
    expect(ThemeReveal.isCapturing, isFalse);
  });

  testWidgets('concurrent choices share one capture owner through apply', (
    tester,
  ) async {
    final scene = _PrivacyScene();
    addTearDown(scene.dispose);
    final apply = Completer<void>();
    addTearDown(() {
      if (!apply.isCompleted) apply.complete();
    });
    await tester.pumpWidget(scene.widget);
    final first = scene.reveal(() => apply.future);
    var secondApplies = 0;
    final second = scene.reveal(() => secondApplies++);
    await tester.pump();
    await tester.pump();
    scene.set(locked: true);
    await tester.pump();
    await tester.pump();
    await second;
    expect(secondApplies, 1);
    final firstStillOwnsCapture = ThemeReveal.isCapturing;
    expect(find.byKey(_overlayKey), findsNothing);
    apply.complete();
    await tester.pump();
    await first;
    expect(firstStillOwnsCapture, isTrue);
    expect(ThemeReveal.isCapturing, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('reduced motion during held apply cannot publish a capture', (
    tester,
  ) async {
    final scene = _PrivacyScene();
    addTearDown(scene.dispose);
    final apply = Completer<void>();
    addTearDown(() {
      if (!apply.isCompleted) apply.complete();
    });
    await tester.pumpWidget(scene.widget);
    final reveal = scene.reveal(() => apply.future);
    await tester.pump();
    await tester.pump();
    scene.set(reduce: true, color: Colors.blue);
    await tester.pump();
    apply.complete();
    await tester.pump();
    await tester.pump();
    final published = find.byKey(_overlayKey).evaluate().length;
    scene.set(locked: true);
    await tester.pump();
    await tester.pump();
    await reveal;
    expect(published, 0);
    expect(ThemeReveal.isCapturing, isFalse);
  });
}

/// Uses the production capture and stable lock widgets with an opaque pixel
/// fixture. The scope represents the partition state object used by ChatApp.
class _PrivacyScene extends ValueNotifier<int> {
  _PrivacyScene() : super(0);

  final pixels = GlobalKey();
  final content = GlobalKey();
  Object scope = Object();
  bool locked = false;
  bool ready = true;
  bool reduce = false;
  Color color = Colors.green;
  Brightness brightness = Brightness.light;

  void set({
    Object? scope,
    bool? locked,
    bool? ready,
    bool? reduce,
    Color? color,
    Brightness? brightness,
  }) {
    this.scope = scope ?? this.scope;
    this.locked = locked ?? this.locked;
    this.ready = ready ?? this.ready;
    this.reduce = reduce ?? this.reduce;
    this.color = color ?? this.color;
    this.brightness = brightness ?? this.brightness;
    value++;
  }

  void cross(String boundary) {
    switch (boundary) {
      case 'lock':
        set(locked: true);
      case 'unresolved':
      case 'partition error':
        set(ready: false, scope: Object());
      case 'new account':
        set(scope: Object(), color: Colors.red);
    }
  }

  Widget get widget => MaterialApp(
    home: ValueListenableBuilder<int>(
      valueListenable: this,
      builder: (context, _, _) => RepaintBoundary(
        key: pixels,
        child: MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(platformBrightness: brightness, disableAnimations: reduce),
          child: ThemeRevealHost(
            followSystem: true,
            captureAllowed: !locked && ready,
            captureScope: scope,
            child: ready
                ? LockOverlay(
                    locked: locked,
                    lock: (_) => const ColoredBox(color: Colors.red),
                    child: ColoredBox(
                      color: color,
                      child: SizedBox.expand(key: content),
                    ),
                  )
                : const ColoredBox(color: Colors.red, child: SizedBox.expand()),
          ),
        ),
      ),
    ),
  );

  Future<void> reveal(FutureOr<void> Function() apply) => ThemeReveal.run(
    content.currentContext!,
    tapGlobal: const Offset(400, 300),
    apply: apply,
  );

  Future<int> corner(WidgetTester tester) async {
    final boundary =
        pixels.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final result = await tester.runAsync(() async {
      final image = await boundary.toImage();
      try {
        final data = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        return Color.fromARGB(
          data.getUint8(3),
          data.getUint8(0),
          data.getUint8(1),
          data.getUint8(2),
        );
      } finally {
        image.dispose();
      }
    });
    return result!.toARGB32();
  }
}
