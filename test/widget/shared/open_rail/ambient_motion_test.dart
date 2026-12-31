// SPDX-License-Identifier: MIT
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/hermes/hermes_transient_status.dart';
import 'package:unboundchat/shared/widgets/open_rail/ambient_motion.dart';
import 'package:unboundchat/shared/widgets/open_rail/animated_ub_logo.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_corner.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_field.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx_host.dart';

import '../../../helpers/test_app.dart';
import '../../../helpers/test_provider_overrides.dart';
import '../../chat/helpers/hermes_rich_message_fixture.dart';

const _scene = PixelField(
  seed: 3,
  child: Center(
    child: OpenCornerBox(
      child: SizedBox.square(
        dimension: 180,
        child: Center(child: AnimatedUbLogo(dimension: 80, alive: true)),
      ),
    ),
  ),
);

OpenCornerPixelsPainter _corner(WidgetTester tester) => tester
    .widgetList<CustomPaint>(find.byType(CustomPaint))
    .map((paint) => paint.painter)
    .whereType<OpenCornerPixelsPainter>()
    .single;

List<Rect> _pixels(WidgetTester tester) {
  final canvas = TestRecordingCanvas();
  final painter = _corner(tester);
  painter.paint(canvas, Size.square(painter.gap));
  return [
    for (final call in canvas.invocations)
      if (call.invocation.memberName == #drawRRect)
        (call.invocation.positionalArguments.first as RRect).outerRect,
  ];
}

Future<void> _rest(WidgetTester tester) async {
  await tester.pumpAndSettle(
    const Duration(milliseconds: 100),
    EnginePhase.sendSemanticsUpdate,
    const Duration(seconds: 8),
  );
  expect(tester.binding.transientCallbackCount, 0);
  expect(tester.binding.hasScheduledFrame, isFalse);
}

void main() {
  setUp(() => AppMotionFx.debugAmbientLoopsEnabled = true);

  testWidgets(
    'one clock slows all three decorations and keeps the last picture',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: PixelFxHost(child: _scene)),
      );
      await tester.pump();
      expect(tester.binding.transientCallbackCount, 1);
      final field = tester.state<PixelFieldState>(find.byType(PixelField));
      final phase = _corner(tester).floatAnimation;
      await tester.pump(const Duration(milliseconds: 5984));
      final before = _pixels(tester);
      final life = field.debugFirstLife;
      final value = phase.value;
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.binding.hasScheduledFrame, isFalse);
      final after = _pixels(tester);
      expect(after, hasLength(3));
      for (var i = 0; i < 3; i++) {
        expect((after[i].center - before[i].center).distance, lessThan(.05));
      }
      expect((phase.value - value).abs(), lessThan(.016 / 5));
      expect(field.debugFirstLife - life, lessThan(1));
      await tester.pump(const Duration(seconds: 20));
      expect(_pixels(tester), after);
      final rest = phase.value;
      await tester.tapAt(const Offset(10, 10));
      await tester.pump();
      expect(_pixels(tester), after);
      await tester.pump(const Duration(milliseconds: 16));
      expect(phase.value - rest, inExclusiveRange(0, .016 / 5));
      await _rest(tester);
    },
  );

  testWidgets(
    'keys extend the same motion without rebuilding or resetting the phase',
    (tester) async {
      var builds = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: PixelFxHost(
            child: Builder(
              builder: (_) {
                builds++;
                return _scene;
              },
            ),
          ),
        ),
      );
      await _rest(tester);
      final painter = _corner(tester);
      final startBuilds = builds;
      final prior = painter.floatAnimation.value;
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.pump();
      expect(tester.binding.transientCallbackCount, 1);
      expect(painter.floatAnimation.value, prior);
      for (var i = 0; i < 70; i++) {
        final last = painter.floatAnimation.value;
        await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.binding.transientCallbackCount, 1);
        expect(
          (painter.floatAnimation.value - last) % 1,
          inExclusiveRange(0, .021),
        );
      }
      expect(builds, startBuilds);
      expect(_corner(tester), same(painter));
      await tester.pump(const Duration(seconds: 5));
      expect(tester.binding.hasScheduledFrame, isTrue);
      await _rest(tester);
    },
  );

  testWidgets(
    'window entry, wheel, scroll and foreground wake motion but hover does not',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: PixelFxHost(child: _scene)),
      );
      await _rest(tester);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(10, 10));
      await tester.pump();
      expect(tester.binding.hasScheduledFrame, isTrue);
      await _rest(tester);
      await mouse.moveTo(const Offset(30, 30));
      await tester.pump();
      expect(tester.binding.hasScheduledFrame, isFalse);
      await tester.sendEventToBinding(
        const PointerScrollEvent(
          position: Offset(20, 20),
          scrollDelta: Offset(0, 40),
        ),
      );
      await _restAfterWake(tester);
      await mouse.removePointer();
      ScrollUpdateNotification(
        metrics: FixedScrollMetrics(
          minScrollExtent: 0,
          maxScrollExtent: 200,
          pixels: 42,
          viewportDimension: 100,
          axisDirection: AxisDirection.down,
          devicePixelRatio: 1,
        ),
        context: tester.element(find.byType(PixelField)),
        scrollDelta: 42,
      ).dispatch(tester.element(find.byType(PixelField)));
      await _restAfterWake(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _restAfterWake(tester);
    },
  );

  testWidgets(
    'a press while slowing preserves phase, then hidden time is skipped',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: PixelFxHost(child: _scene)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 5700));
      await tester.pump(const Duration(milliseconds: 16));
      final phase = _corner(tester).floatAnimation;
      final before = phase.value;
      await tester.tapAt(const Offset(10, 10));
      await tester.pump(const Duration(milliseconds: 16));
      expect((phase.value - before) % 1, inExclusiveRange(0, .016 / 5));
      await tester.pump(const Duration(seconds: 5));
      expect(tester.binding.transientCallbackCount, 1);
      final binding = tester.binding;
      final saved = phase.value;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      try {
        await tester.pump(const Duration(minutes: 1));
        expect(binding.transientCallbackCount, 0);
        expect(phase.value, saved);
      } finally {
        binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
      await tester.pump();
      expect(phase.value, saved);
      await _restAfterWake(tester);
    },
  );

  testWidgets('reduced motion stays still through user input', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: true),
          child: PixelFxHost(child: _scene),
        ),
      ),
    );
    await _rest(tester);
    final picture = _pixels(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.tapAt(const Offset(10, 10));
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isFalse);
    expect(_pixels(tester), picture);
  });

  testWidgets(
    'ordinary reply edges wake the corner and the stop ring keeps running',
    (tester) async {
      await initTestPreferences();
      final (:db, :overrides) = createTestOverrides();
      addTearDown(db.close);
      final loading = ValueNotifier(false);
      addTearDown(loading.dispose);
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: PixelFxHost(
            child: Scaffold(
              body: ValueListenableBuilder<bool>(
                valueListenable: loading,
                builder: (_, busy, child) => ChatInput(
                  isLoading: busy,
                  onStop: () {},
                  onSend: (_, attachments, {onAccepted}) => true,
                ),
              ),
            ),
          ),
        ),
      );
      await _rest(tester);
      loading.value = true;
      await _expectMovingCorner(tester);
      await tester.pump(const Duration(seconds: 7));
      final phase = _corner(tester).floatAnimation.value;
      await tester.pump(const Duration(milliseconds: 100));
      expect(_corner(tester).floatAnimation.value, phase);
      expect(tester.binding.hasScheduledFrame, isTrue);
      loading.value = false;
      await _expectMovingCorner(tester);
      await _rest(tester);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(Duration.zero);
    },
  );

  testWidgets('Hermes wakes at reply edges and ignores status refreshes', (
    tester,
  ) async {
    final fixture = await HermesRichTestFixture.create(tester: tester);
    addTearDown(fixture.dispose);
    await tester.pumpWidget(
      AmbientMotion(child: fixture.app(reducedMotion: false)),
    );
    // Hermes also has an independent live status pulse.
    for (var i = 0; i < 32; i++) {
      await tester.pump(const Duration(milliseconds: 250));
    }
    void typing() => fixture.transientStore.accept(
      HermesTransientStatusActive(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        kind: HermesTransientStatusKind.typing,
        expiresAt: DateTime.now().add(const Duration(minutes: 1)),
      ),
    );
    typing();
    await _expectMovingCorner(tester);
    await tester.pump(const Duration(seconds: 7));
    final phase = _corner(tester).floatAnimation.value;
    typing();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(_corner(tester).floatAnimation.value, phase);
    fixture.transientStore.accept(
      const HermesTransientStatusClear(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
      ),
    );
    await _expectMovingCorner(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(Duration.zero);
  });

  for (final hermes in [false, true]) {
    testWidgets(
      '${hermes ? "Hermes" : "ordinary"} composer wakes for a software keyboard edit',
      (tester) async {
        await initTestPreferences();
        final (:db, :overrides) = createTestOverrides();
        addTearDown(db.close);
        await tester.pumpWidget(
          createTestApp(
            overrides: overrides,
            child: PixelFxHost(
              child: Scaffold(
                body: hermes
                    ? HermesChatInput(onSend: (_) async {})
                    : ChatInput(onSend: (_, attachments, {onAccepted}) => true),
              ),
            ),
          ),
        );
        await _rest(tester);
        final field = tester.widget<TextField>(find.byType(TextField).first);
        field.onChanged!('a');
        await _restAfterWake(tester);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(Duration.zero);
      },
    );
  }
}

Future<void> _restAfterWake(WidgetTester tester) async {
  await tester.pump();
  expect(tester.binding.transientCallbackCount, 1);
  await _rest(tester);
}

Future<void> _expectMovingCorner(WidgetTester tester) async {
  final phase = _corner(tester).floatAnimation;
  final initial = phase.value;
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  expect(phase.value, isNot(initial));
}
