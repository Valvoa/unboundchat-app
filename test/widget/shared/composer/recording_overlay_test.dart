// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/widgets/composer/recording_indicators.dart';
import 'package:unboundchat/shared/widgets/composer/recording_overlay.dart';

import '../../../helpers/test_app.dart';

void main() {
  group('ComposerRecordingOverlay', () {
    Future<void> pumpOverlay(
      WidgetTester tester, {
      required Key key,
      required double amplitude,
      required Duration elapsed,
      required bool cancelArmed,
      bool reducedMotion = false,
    }) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: MediaQuery(
            data: MediaQueryData(disableAnimations: reducedMotion),
            child: Scaffold(
              body: ComposerRecordingOverlay(
                key: key,
                amplitude: amplitude,
                elapsed: elapsed,
                cancelArmed: cancelArmed,
                slideOffset: 0,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('renders a tabular mm:ss timer', (tester) async {
      await pumpOverlay(
        tester,
        key: const ValueKey('timer'),
        amplitude: 0,
        elapsed: const Duration(minutes: 1, seconds: 5),
        cancelArmed: false,
      );

      final timer = tester.widget<Text>(find.text('01:05'));
      expect(timer.style?.fontFeatures, const [FontFeature.tabularFigures()]);
      expect(find.text('Slide left to cancel'), findsOneWidget);
      await drainTimers(tester);
    });

    testWidgets('arming cancel switches the hint to release-to-cancel', (
      tester,
    ) async {
      await pumpOverlay(
        tester,
        key: const ValueKey('armed'),
        amplitude: 0,
        elapsed: Duration.zero,
        cancelArmed: true,
      );

      expect(find.text('Release to cancel'), findsOneWidget);
      expect(find.text('Slide left to cancel'), findsNothing);
      expect(find.text('00:00'), findsOneWidget);
      await drainTimers(tester);
    });

    testWidgets('the waveform starts flat before the first sample', (
      tester,
    ) async {
      await pumpOverlay(
        tester,
        key: const ValueKey('quiet'),
        amplitude: 0,
        elapsed: Duration.zero,
        cancelArmed: false,
      );
      final quiet = _barHeights(tester);

      await pumpOverlay(
        tester,
        key: const ValueKey('loud'),
        amplitude: 1,
        elapsed: Duration.zero,
        cancelArmed: false,
      );
      final loud = _barHeights(tester);

      expect(quiet, hasLength(48));
      expect(loud, hasLength(48));
      expect(quiet, everyElement(4));
      expect(loud, everyElement(4));
      await drainTimers(tester);
    });

    testWidgets('waveform samples the latest recorder amplitude', (
      tester,
    ) async {
      await pumpOverlay(
        tester,
        key: const ValueKey('moving-waveform'),
        amplitude: 0,
        elapsed: Duration.zero,
        cancelArmed: false,
      );
      await tester.pump(const Duration(milliseconds: 110));
      expect(_barHeights(tester).last, 4);
      await pumpOverlay(
        tester,
        key: const ValueKey('moving-waveform'),
        amplitude: 1,
        elapsed: Duration.zero,
        cancelArmed: false,
      );
      await tester.pump(const Duration(milliseconds: 110));
      await tester.pump(const Duration(milliseconds: 100));
      final after = _barHeights(tester);
      expect(after.first, 4);
      expect(after.last, 26);
      await drainTimers(tester);
    });
    testWidgets('reduced motion holds a flat current-amplitude row', (
      tester,
    ) async {
      await pumpOverlay(
        tester,
        key: const ValueKey('reduced-waveform'),
        amplitude: 1,
        elapsed: Duration.zero,
        cancelArmed: false,
        reducedMotion: true,
      );
      expect(_barHeights(tester), everyElement(26));
      await drainTimers(tester);
    });
  });
}

List<double> _barHeights(WidgetTester tester) {
  final bars = find.descendant(
    of: find.byType(WaveformIndicator),
    matching: find.byType(AnimatedContainer),
  );
  return tester.widgetList<AnimatedContainer>(bars).map((bar) {
    final size = tester.getSize(find.byWidget(bar));
    return size.height;
  }).toList();
}
