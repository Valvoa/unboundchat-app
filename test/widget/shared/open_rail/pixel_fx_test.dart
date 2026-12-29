// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx_anchor.dart';
import 'package:unboundchat/shared/widgets/open_rail/pixel_fx_host.dart';

void main() {
  setUp(() => PixelFx.debugRandom = math.Random(7));

  test('copy and favorite bursts retain their source points', () {
    expect(PixelBurst.copy.anchor, const Offset(.2, .5));
    expect(PixelBurst.favorite.anchor, const Offset(.9, .3));
  });

  testWidgets('burst ends, ticker stops, and taps pass through', (
    tester,
  ) async {
    final hostKey = GlobalKey<PixelFxHostState>();
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: false),
          child: PixelFxHost(
            key: hostKey,
            child: Scaffold(
              body: Builder(
                builder: (context) => Center(
                  child: ElevatedButton(
                    onPressed: () {
                      taps++;
                      PixelFx.burst(context, const Offset(400, 300));
                    },
                    child: const Text('Tap'),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Tap'));
    await tester.pump();
    expect(taps, 1);
    expect(hostKey.currentState!.debugParticleCount, 10);
    expect(hostKey.currentState!.debugTickerActive, isTrue);
    await tester.tap(find.text('Tap'));
    expect(taps, 2);
    await tester.pump(const Duration(seconds: 2));
    expect(hostKey.currentState!.debugParticleCount, 0);
    expect(hostKey.currentState!.debugTickerActive, isFalse);
    await tester.tap(find.text('Tap'));
    await tester.pump(const Duration(milliseconds: 16));
    expect(hostKey.currentState!.debugParticleCount, 10);
    await tester.pump(const Duration(seconds: 2));
    expect(hostKey.currentState!.debugParticleCount, 0);
  });

  testWidgets('reduced motion skips particles and the ticker', (tester) async {
    final hostKey = GlobalKey<PixelFxHostState>();
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: PixelFxHost(
            key: hostKey,
            child: Builder(
              builder: (context) => TextButton(
                onPressed: () => PixelFx.rain(context, const PixelRain(n: 120)),
                child: const Text('Rain'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Rain'));
    await tester.pump();
    expect(hostKey.currentState!.debugParticleCount, 0);
    expect(hostKey.currentState!.debugTickerActive, isFalse);
  });

  testWidgets('120 rain particles fit in one frame', (tester) async {
    final hostKey = GlobalKey<PixelFxHostState>();
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: false),
          child: PixelFxHost(
            key: hostKey,
            child: Builder(
              builder: (context) => TextButton(
                onPressed: () => PixelFx.rain(context, const PixelRain(n: 120)),
                child: const Text('Rain'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Rain'));
    await tester.pump(const Duration(milliseconds: 16));
    expect(hostKey.currentState!.debugParticleCount, 120);
    expect(tester.takeException(), isNull);
  });

  testWidgets('named anchor tracks its rendered global rectangle', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: Padding(
              padding: EdgeInsets.all(20),
              child: PixelFxAnchor(
                id: PixelFxAnchorId.modelPill,
                child: SizedBox(width: 80, height: 32),
              ),
            ),
          ),
        ),
      ),
    );
    expect(
      PixelFxAnchor.rectOf(PixelFxAnchorId.modelPill),
      const Rect.fromLTWH(20, 20, 80, 32),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    expect(PixelFxAnchor.rectOf(PixelFxAnchorId.modelPill), isNull);
  });

  testWidgets('trail spawns eighteen particles and clears after its stagger', (
    tester,
  ) async {
    final hostKey = GlobalKey<PixelFxHostState>();
    await tester.pumpWidget(
      MaterialApp(
        home: PixelFxHost(
          key: hostKey,
          child: Builder(
            builder: (context) => TextButton(
              onPressed: () => PixelFx.trail(
                context,
                const Rect.fromLTWH(20, 20, 80, 32),
                const Rect.fromLTWH(300, 200, 80, 32),
                PixelTrail.modelPill,
              ),
              child: const Text('Trail'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Trail'));
    await tester.pump();
    expect(hostKey.currentState!.debugParticleCount, 18);
    await tester.pump(const Duration(milliseconds: 1200));
    expect(hostKey.currentState!.debugParticleCount, 0);
  });

  testWidgets('delayed trail survives disposal of its source route', (
    tester,
  ) async {
    final hostKey = GlobalKey<PixelFxHostState>();
    BuildContext? homeContext;
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => PixelFxHost(key: hostKey, child: child!),
        home: Scaffold(
          body: Builder(
            builder: (context) {
              homeContext = context;
              return const PixelFxAnchor(
                id: PixelFxAnchorId.modelPill,
                child: SizedBox(width: 80, height: 32),
              );
            },
          ),
        ),
      ),
    );
    unawaited(
      Navigator.of(homeContext!).push(
        PageRouteBuilder<void>(
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (context, _, _) => Scaffold(
            body: TextButton(
              onPressed: () {
                PixelFx.trailToAnchor(
                  context,
                  const Rect.fromLTWH(20, 20, 80, 32),
                  PixelFxAnchorId.modelPill,
                  delay: const Duration(milliseconds: 260),
                  spec: PixelTrail.modelPill,
                );
                Navigator.of(context).pop();
              },
              child: const Text('Choose model'),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Choose model'));
    await tester.pump();
    await tester.pump();
    expect(find.text('Choose model'), findsNothing);
    await tester.pump(const Duration(milliseconds: 300));
    expect(hostKey.currentState!.debugParticleCount, 18);
  });

  testWidgets('host caps particles at four hundred', (tester) async {
    final hostKey = GlobalKey<PixelFxHostState>();
    await tester.pumpWidget(
      MaterialApp(
        home: PixelFxHost(
          key: hostKey,
          child: Builder(
            builder: (context) => TextButton(
              onPressed: () => PixelFx.rain(context, const PixelRain(n: 600)),
              child: const Text('Rain'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Rain'));
    expect(hostKey.currentState!.debugParticleCount, 400);
  });
}
