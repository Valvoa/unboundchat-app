// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_typing_indicator.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';

const _noticeKey = ValueKey('hermes-transient-status');
const _stopKey = ValueKey('hermes-live-stop');

/// Past the 220 ms entrance, and a phase the staggered wave has all three dots
/// at visibly different amplitudes — the frame worth pinning in a golden.
const _goldenPhase = Duration(milliseconds: 400);

Widget _host({
  required Brightness brightness,
  String label = 'Hermes is typing…',
  String? detail,
  bool working = false,
  bool stopPending = false,
  bool reducedMotion = false,
  bool enabled = true,
  double textScale = 1,
  double width = 412,
  TextDirection textDirection = TextDirection.ltr,
  VoidCallback? onStop,
  Key? captureKey,
}) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    locale: const Locale('en'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    theme: AppTheme.fromSeed(AccentPresets.defaultSeed, brightness),
    home: Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(textScale),
          disableAnimations: reducedMotion,
          accessibleNavigation: reducedMotion,
        ),
        child: Directionality(
          textDirection: textDirection,
          child: Center(
            child: SizedBox(
              width: width,
              child: RepaintBoundary(
                key: captureKey,
                child: ColoredBox(
                  color: context.chroma.canvas,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: HermesTypingIndicator(
                      key: _noticeKey,
                      label: label,
                      detail: detail,
                      working: working,
                      stopPending: stopPending,
                      onStop: enabled ? (onStop ?? () {}) : null,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

double _dotScale(WidgetTester tester, int index) => tester
    .widget<Transform>(find.byKey(hermesTypingDotKey(index)))
    .transform
    .storage[0];

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await loadDesignGoldenFonts();
  });

  testWidgets('the dots wave: amplitudes move and differ per dot', (
    tester,
  ) async {
    await tester.pumpWidget(_host(brightness: Brightness.light));
    // Past the entrance so only the ambient loop is left moving.
    await tester.pump(const Duration(milliseconds: 260));
    final first = [for (var i = 0; i < 3; i++) _dotScale(tester, i)];
    await tester.pump(const Duration(milliseconds: 180));
    final second = [for (var i = 0; i < 3; i++) _dotScale(tester, i)];

    expect(tester.hasRunningAnimations, isTrue);
    expect(first, isNot(equals(second)));
    // Staggered, not synchronised: the three dots are never all alike.
    expect(first.toSet().length, greaterThan(1));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('reduced motion parks three steady dots and no ticker', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(brightness: Brightness.light, reducedMotion: true),
    );
    await tester.pump(const Duration(milliseconds: 260));

    expect(tester.hasRunningAnimations, isFalse);
    for (var i = 0; i < 3; i++) {
      expect(_dotScale(tester, i), 1.0);
    }
    // Nothing left to advance: a second pump changes nothing.
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('unmounting leaves no running ticker', (tester) async {
    await tester.pumpWidget(_host(brightness: Brightness.dark));
    await tester.pump(const Duration(milliseconds: 260));
    expect(tester.hasRunningAnimations, isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));

    expect(find.byKey(_noticeKey), findsNothing);
    expect(tester.hasRunningAnimations, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('label and detail render as one exact line', (tester) async {
    await tester.pumpWidget(
      _host(
        brightness: Brightness.light,
        label: 'Hermes is working…',
        detail: 'Stop requested.',
        working: true,
      ),
    );
    await tester.pump(const Duration(milliseconds: 260));

    expect(find.text('Hermes is working… · Stop requested.'), findsOneWidget);
    expect(find.text('Hermes is working…'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('exactly one live region announces the status', (tester) async {
    await tester.pumpWidget(
      _host(
        brightness: Brightness.light,
        detail: 'Stop request not confirmed.',
      ),
    );
    await tester.pump(const Duration(milliseconds: 260));

    expect(
      find.descendant(
        of: find.byKey(_noticeKey),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Semantics && widget.properties.liveRegion == true,
        ),
      ),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('Stop is a quiet 44x44 target that fires once', (tester) async {
    var stops = 0;
    await tester.pumpWidget(
      _host(brightness: Brightness.light, onStop: () => stops++),
    );
    await tester.pump(const Duration(milliseconds: 260));

    final stop = find.byKey(_stopKey);
    expect(stop, findsOneWidget);
    expect(tester.getSize(stop), const Size(44, 44));
    expect(tester.getSemantics(stop).label, 'Stop');

    await tester.tap(stop);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    expect(stops, 1);

    final theme = Theme.of(tester.element(stop));
    final foreground = tester
        .widget<TextButton>(stop)
        .style!
        .foregroundColor!
        .resolve(<WidgetState>{});
    expect(foreground, isNotNull);
    expect(foreground, isNot(theme.colorScheme.error));
    expect(foreground, theme.extension<AppChroma>()!.textSecondary);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('Stop disables and shows the pending spinner', (tester) async {
    await tester.pumpWidget(
      _host(brightness: Brightness.light, enabled: false),
    );
    await tester.pump(const Duration(milliseconds: 260));
    expect(tester.widget<TextButton>(find.byKey(_stopKey)).onPressed, isNull);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    await tester.pumpWidget(
      _host(brightness: Brightness.light, enabled: false, stopPending: true),
    );
    await tester.pump(const Duration(milliseconds: 260));
    expect(
      find.descendant(
        of: find.byKey(_stopKey),
        matching: find.byType(CircularProgressIndicator),
      ),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('RTL mirrors the row', (tester) async {
    await tester.pumpWidget(
      _host(brightness: Brightness.light, textDirection: TextDirection.rtl),
    );
    await tester.pump(const Duration(milliseconds: 260));

    final avatarStart = tester.getTopLeft(find.byKey(hermesTypingDotKey(0))).dx;
    final stopStart = tester.getTopLeft(find.byKey(_stopKey)).dx;
    // Mark leads, Stop trails — which in RTL puts Stop on the left.
    expect(stopStart, lessThan(avatarStart));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('text scale 2 at 320 px does not overflow', (tester) async {
    await tester.pumpWidget(
      _host(brightness: Brightness.light, textScale: 2, width: 320),
    );
    await tester.pump(const Duration(milliseconds: 260));

    expect(tester.takeException(), isNull);
    expect(find.byKey(_noticeKey), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  group('goldens', () {
    final cases = <String, Widget Function(Key)>{
      'light': (key) => _host(brightness: Brightness.light, captureKey: key),
      'dark': (key) => _host(
        brightness: Brightness.dark,
        label: 'Hermes is working…',
        detail: 'Stop requested.',
        working: true,
        captureKey: key,
      ),
      'rtl': (key) => _host(
        brightness: Brightness.light,
        textDirection: TextDirection.rtl,
        captureKey: key,
      ),
      'scale2': (key) => _host(
        brightness: Brightness.dark,
        textScale: 2,
        width: 320,
        captureKey: key,
      ),
      'reduced': (key) => _host(
        brightness: Brightness.light,
        reducedMotion: true,
        captureKey: key,
      ),
    };

    for (final entry in cases.entries) {
      testWidgets('hermes typing indicator ${entry.key}', (tester) async {
        tester.view.physicalSize = const Size(824, 400);
        tester.view.devicePixelRatio = 2;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        final capture = GlobalKey();
        await tester.pumpWidget(entry.value(capture));
        // A fixed phase, never `pumpAndSettle`: the ambient loop never
        // settles, and a wall-clock-dependent frame would make this flaky.
        await tester.pump(_goldenPhase);

        await expectLater(
          find.byKey(capture),
          matchesGoldenFile('goldens/hermes_typing_indicator_${entry.key}.png'),
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      });
    }
  });
}
