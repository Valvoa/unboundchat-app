// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_catch_up_indicator.dart';

import '../../helpers/test_app.dart';

const _lineKey = ValueKey('hermes-catch-up-line');
const _subtitleKey = ValueKey('hermes-catch-up-subtitle');
const _transcriptKey = ValueKey('catch-up-transcript-probe');

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTestPreferences();
  });

  Widget host({required bool catchingUp, bool reduceMotion = false}) {
    final column = Column(
      children: [
        Row(
          children: [
            const Expanded(child: Text('Helper')),
            HermesCatchUpSubtitle(catchingUp: catchingUp),
          ],
        ),
        // Mirrors the chat screen: the line is an overlay on the body, never
        // a row, so it can never move the transcript.
        Expanded(
          child: Stack(
            children: [
              const Positioned.fill(
                child: ColoredBox(
                  key: _transcriptKey,
                  color: Color(0xFF000000),
                  child: SizedBox.expand(),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: HermesCatchUpIndicator(catchingUp: catchingUp),
              ),
            ],
          ),
        ),
      ],
    );
    return createTestApp(
      overrides: const [],
      child: Scaffold(
        body: reduceMotion
            ? MediaQuery(
                data: const MediaQueryData(disableAnimations: true),
                child: column,
              )
            : column,
      ),
    );
  }

  // The indeterminate line never settles, so every wait here is an explicit
  // pump past the cross-fade rather than `pumpAndSettle`.
  Future<void> settleFade(WidgetTester tester) =>
      tester.pump(const Duration(milliseconds: 200));

  testWidgets('a 200 ms pass never shows the indicator', (tester) async {
    await tester.pumpWidget(host(catchingUp: false));
    await tester.pumpWidget(host(catchingUp: true));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpWidget(host(catchingUp: false));
    await tester.pump(const Duration(seconds: 2));

    expect(find.byKey(_lineKey), findsNothing);
    expect(find.byKey(_subtitleKey), findsNothing);
  });

  testWidgets('a one second pass shows and holds the indicator', (
    tester,
  ) async {
    await tester.pumpWidget(host(catchingUp: false));
    await tester.pumpWidget(host(catchingUp: true));
    await tester.pump(const Duration(milliseconds: 399));
    expect(find.byKey(_lineKey), findsNothing);
    expect(find.byKey(_subtitleKey), findsNothing);

    await tester.pump(const Duration(milliseconds: 2));
    expect(find.byKey(_lineKey), findsOneWidget);
    expect(find.byKey(_subtitleKey), findsOneWidget);

    // The pass ends 400 ms after the indicator appeared: the minimum-visible
    // hold has to keep it on screen for the remaining 200 ms.
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpWidget(host(catchingUp: false));
    await tester.pump();
    expect(find.byKey(_lineKey), findsOneWidget);
    expect(find.byKey(_subtitleKey), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 400));
    await settleFade(tester);
    expect(find.byKey(_lineKey), findsNothing);
    expect(find.byKey(_subtitleKey), findsNothing);
  });

  testWidgets('reduced motion renders a static determinate line', (
    tester,
  ) async {
    await tester.pumpWidget(host(catchingUp: false, reduceMotion: true));
    await tester.pumpWidget(host(catchingUp: true, reduceMotion: true));
    await tester.pump(const Duration(milliseconds: 401));

    expect(find.byKey(_lineKey), findsOneWidget);
    expect(
      tester.widget<LinearProgressIndicator>(find.byKey(_lineKey)).value,
      1,
    );
    // No ticker left running: a repeating indeterminate animation would keep
    // the frame scheduler busy forever under reduced motion.
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('the transcript never moves when catch-up starts', (
    tester,
  ) async {
    await tester.pumpWidget(host(catchingUp: false));
    await settleFade(tester);
    final idle = tester.getTopLeft(find.byKey(_transcriptKey));

    await tester.pumpWidget(host(catchingUp: true));
    await tester.pump(const Duration(milliseconds: 401));
    await settleFade(tester);

    expect(find.byKey(_lineKey), findsOneWidget);
    expect(tester.getTopLeft(find.byKey(_transcriptKey)), idle);
    expect(
      tester.getSize(find.byType(HermesCatchUpIndicator)).height,
      hermesCatchUpIndicatorHeight,
    );
  });

  testWidgets('the subtitle announces as a live region', (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(host(catchingUp: false));
    await tester.pumpWidget(host(catchingUp: true));
    await tester.pump(const Duration(milliseconds: 401));
    await settleFade(tester);

    final subtitle = tester.widget<Text>(find.byKey(_subtitleKey));
    expect(subtitle.data, isNotEmpty);
    expect(
      tester.getSemantics(find.byKey(_subtitleKey)),
      matchesSemantics(label: subtitle.data, isLiveRegion: true),
    );
    handle.dispose();
  });
}
