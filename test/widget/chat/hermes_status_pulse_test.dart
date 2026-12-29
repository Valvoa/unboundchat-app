// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_header.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_status_pulse.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

Widget _pulseHost({required bool reduced}) => createTestApp(
  overrides: const [],
  child: Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(
        context,
      ).copyWith(disableAnimations: reduced, accessibleNavigation: reduced),
      child: const Scaffold(
        body: Center(child: HermesStatusPulse(pulsing: true)),
      ),
    ),
  ),
);

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() => AppMotionFx.debugAmbientLoopsEnabled = true);
  tearDown(() => AppMotionFx.debugAmbientLoopsEnabled = true);

  testWidgets('connected status ring grows during its cycle', (tester) async {
    await tester.pumpWidget(_pulseHost(reduced: false));
    await tester.pump(const Duration(milliseconds: 100));
    final first = tester.getSize(
      find.byKey(const ValueKey('hermes-status-ring')),
    );
    await tester.pump(const Duration(milliseconds: 1050));
    final second = tester.getSize(
      find.byKey(const ValueKey('hermes-status-ring')),
    );
    expect(second.width, greaterThanOrEqualTo(28));
    expect(second.width, greaterThan(first.width));
    expect(tester.getSize(find.byType(HermesStatusPulse)).width, 10);
    expect(find.byKey(const ValueKey('hermes-status-square')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('reduced motion keeps a still square with no ticker', (
    tester,
  ) async {
    await tester.pumpWidget(_pulseHost(reduced: true));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('hermes-status-ring')), findsNothing);
    expect(find.byKey(const ValueKey('hermes-status-square')), findsOneWidget);
    expect(tester.hasRunningAnimations, isFalse);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('header waits before announcing catch-up and keeps it visible', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: HermesChatHeader(
            title: 'Hermes',
            connected: true,
            catchingUp: true,
          ),
        ),
      ),
    );
    final subtitle = find.byKey(const ValueKey('hermes-catch-up-subtitle'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(subtitle, findsNothing);
    await tester.pump(const Duration(milliseconds: 100));
    expect(subtitle, findsOneWidget);
    final liveRegions = tester.widgetList<Semantics>(
      find.ancestor(of: subtitle, matching: find.byType(Semantics)),
    );
    expect(
      liveRegions.any((semantics) => semantics.properties.liveRegion == true),
      isTrue,
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: HermesChatHeader(title: 'Hermes', connected: true),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 599));
    expect(subtitle, findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1));
    expect(subtitle, findsNothing);
  });

  testWidgets('unknown availability has no status text', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(body: HermesChatHeader(title: 'Hermes')),
      ),
    );
    expect(find.text('Connected'), findsNothing);
    expect(find.text('Not Connected'), findsNothing);
    expect(find.byType(HermesStatusPulse), findsOneWidget);
  });

  testWidgets('unknown availability shows catch-up without a separator', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: HermesChatHeader(title: 'Hermes', catchingUp: true),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 401));
    final text = tester
        .widget<Text>(find.byKey(const ValueKey('hermes-catch-up-subtitle')))
        .data!;
    expect(text, startsWith('Syncing'));
    expect(text, isNot(startsWith(' · ')));
  });

  testWidgets('known availability keeps the catch-up separator', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: HermesChatHeader(
            title: 'Hermes',
            connected: true,
            catchingUp: true,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 401));
    final text = tester
        .widget<Text>(find.byKey(const ValueKey('hermes-catch-up-subtitle')))
        .data!;
    expect(text, startsWith(' · Syncing'));
  });

  testWidgets('2x title announces catch-up only after the debounce', (
    tester,
  ) async {
    Widget host(bool catchingUp) => createTestApp(
      overrides: const [],
      child: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const TextScaler.linear(2)),
          child: Scaffold(
            body: HermesChatHeader(
              title: 'Hermes',
              connected: true,
              catchingUp: catchingUp,
            ),
          ),
        ),
      ),
    );
    String titleValue() => tester
        .widgetList<Semantics>(
          find.ancestor(
            of: find.text('Hermes'),
            matching: find.byType(Semantics),
          ),
        )
        .map((widget) => widget.properties.value ?? '')
        .firstWhere((value) => value.contains('Connected'));

    await tester.pumpWidget(host(true));
    await tester.pump(const Duration(milliseconds: 300));
    expect(titleValue(), isNot(contains('Syncing')));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    expect(titleValue(), contains('Syncing'));
    await tester.pumpWidget(host(false));
    await tester.pump(const Duration(milliseconds: 599));
    expect(titleValue(), contains('Syncing'));
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(titleValue(), isNot(contains('Syncing')));
  });

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('Hermes header ${brightness.name} ${formFactor.name}', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: Scaffold(
            body: Align(
              alignment: Alignment.topCenter,
              child: RepaintBoundary(
                key: const ValueKey('hermes-header-golden'),
                child: HermesChatHeader(
                  title: 'Hermes · home server',
                  connected: true,
                  onBack: formFactor.isDesktop ? null : () {},
                  onSearch: () {},
                ),
              ),
            ),
          ),
        );
        await expectLater(
          find.byKey(const ValueKey('hermes-header-golden')),
          matchesGoldenFile(
            'goldens/hermes_header_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }

  testWidgets('Hermes header mirrors its back control in RTL', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      home: Scaffold(
        body: Directionality(
          textDirection: TextDirection.rtl,
          child: RepaintBoundary(
            key: const ValueKey('hermes-header-rtl-golden'),
            child: HermesChatHeader(
              title: 'Hermes',
              connected: true,
              onBack: () {},
              onSearch: () {},
            ),
          ),
        ),
      ),
    );
    final back = find.byTooltip('Back');
    final search = find.byKey(const ValueKey('hermes-search-button'));
    final tile = find.text('H');
    expect(
      tester.getRect(back).center.dx,
      greaterThan(tester.getRect(search).center.dx),
    );
    expect(
      tester.getRect(tile).center.dx,
      lessThan(tester.getRect(back).center.dx),
    );
    expect(
      tester.getRect(tile).center.dx,
      greaterThan(tester.getRect(search).center.dx),
    );
    await expectLater(
      find.byKey(const ValueKey('hermes-header-rtl-golden')),
      matchesGoldenFile('goldens/hermes_header_rtl.png'),
    );
  });
}
