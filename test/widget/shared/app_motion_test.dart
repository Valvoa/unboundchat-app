// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/config/page_transitions.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/_pulse_halo.dart';
import 'package:unboundchat/features/chat/presentation/widgets/animated_message_bubble.dart';
import 'package:unboundchat/shared/widgets/composer/recording_indicators.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_status_indicator.dart';

void main() {
  testWidgets('accessibility media resolves every duration to zero', (
    tester,
  ) async {
    final resolved = <Duration>[];
    await tester.pumpWidget(
      _MotionHost(
        media: const MediaQueryData(disableAnimations: true),
        child: Builder(
          builder: (context) {
            resolved.add(AppMotion.accessible(context, AppMotion.deliberate));
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(resolved.single, Duration.zero);

    resolved.clear();
    await tester.pumpWidget(
      _MotionHost(
        media: const MediaQueryData(accessibleNavigation: true),
        child: Builder(
          builder: (context) {
            resolved.add(AppMotion.accessible(context, AppMotion.deliberate));
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(resolved.single, Duration.zero);
  });

  testWidgets('reduced motion bypasses custom page transitions', (
    tester,
  ) async {
    const child = SizedBox(key: ValueKey('route-child'));
    Widget? transition;
    await tester.pumpWidget(
      _MotionHost(
        media: const MediaQueryData(disableAnimations: true),
        child: Builder(
          builder: (context) {
            transition = const AppPageTransitionsBuilder().buildTransitions(
              MaterialPageRoute<void>(builder: (_) => child),
              context,
              const AlwaysStoppedAnimation(1),
              const AlwaysStoppedAnimation(0),
              child,
            );
            return transition!;
          },
        ),
      ),
    );

    expect(transition, isA<ColoredBox>());
    expect((transition! as ColoredBox).child, same(child));
    expect(
      find.descendant(
        of: find.byWidget(transition!),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Opacity ||
              widget is FadeTransition ||
              widget is Transform,
        ),
      ),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('route-child')), findsOneWidget);
  });

  testWidgets('ambient status widgets have no ticker under reduced motion', (
    tester,
  ) async {
    await tester.pumpWidget(
      const _MotionHost(
        media: MediaQueryData(disableAnimations: true),
        child: SizedBox.shrink(),
      ),
    );
    await tester.pump(const Duration(seconds: 2));
    final hostCallbacks = tester.binding.transientCallbackCount;

    await tester.pumpWidget(
      const _MotionHost(
        media: MediaQueryData(disableAnimations: true),
        child: Column(
          children: [
            PulseHalo(active: true, color: Colors.blue),
            StreamingCursor(color: Colors.blue),
            MessageStatusIndicator(status: MessageStatus.streaming),
            PulsingTranscriptionIndicator(),
            PulsingRecordIndicator(),
            AnimatedSyncIcon(),
          ],
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 2));

    expect(tester.binding.transientCallbackCount, hostCallbacks);
  });

  testWidgets('ambient ticker stops when reduced motion turns on', (
    tester,
  ) async {
    const halo = PulseHalo(active: true, color: Colors.blue);
    await tester.pumpWidget(
      const _MotionHost(media: MediaQueryData(), child: SizedBox.shrink()),
    );
    await tester.pump();
    final hostCallbacks = tester.binding.transientCallbackCount;

    await tester.pumpWidget(
      const _MotionHost(media: MediaQueryData(), child: halo),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.binding.transientCallbackCount, greaterThan(hostCallbacks));

    await tester.pumpWidget(
      const _MotionHost(
        media: MediaQueryData(disableAnimations: true),
        child: halo,
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.binding.transientCallbackCount, hostCallbacks);
  });
}

class _MotionHost extends StatelessWidget {
  const _MotionHost({required this.media, required this.child});

  final MediaQueryData media;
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
      home: MediaQuery(
        data: media,
        child: Scaffold(body: child),
      ),
    );
  }
}
