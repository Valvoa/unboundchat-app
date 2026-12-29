// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:ui' show Tristate;
import 'package:flutter/rendering.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_shell.dart';
import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';
import 'data_fixtures.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  Future<void> mount(
    WidgetTester tester,
    Map<String, Object?> payload, {
    bool enabled = true,
    Locale locale = const Locale('en'),
  }) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        locale: locale,
        child: Scaffold(
          body: SingleChildScrollView(
            child: UiBlockView(
              block: parseUiBlock(jsonEncode(payload)),
              enabled: enabled,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('ticker groups prices and preserves FX precision by locale', (
    tester,
  ) async {
    for (final (locale, expected) in [
      (const Locale('en'), '11,842.70'),
      (const Locale('de'), '11.842,70'),
      (const Locale('fr'), '11\u202f842,70'),
    ]) {
      await mount(tester, dataFixtures['ibex']!, locale: locale);
      expect(find.text(expected), findsOneWidget);
    }
    await mount(tester, dataFixtures['eur_usd']!, locale: const Locale('de'));
    expect(find.text('1,0842'), findsOneWidget);
    await mount(tester, {...dataFixtures['eur_usd']!, 'price': 1.084256});
    expect(find.text('1.0843'), findsOneWidget);
    await mount(tester, {...dataFixtures['eur_usd']!, 'price': 1.08});
    expect(find.text('1.08'), findsOneWidget);
  });

  testWidgets('ticker keeps tiny nonzero prices visible in each locale', (
    tester,
  ) async {
    for (final (locale, separator) in [
      (const Locale('en'), '.'),
      (const Locale('de'), ','),
      (const Locale('fr'), ','),
    ]) {
      for (final (price, expected) in [
        (0.0000123, '1${separator}23E-5'),
        (-0.0000123, '-1${separator}23E-5'),
        (1e-100, '1E-100'),
        (5e-324, '4${separator}941E-324'),
      ]) {
        await mount(tester, {
          ...dataFixtures['eur_usd']!,
          'price': price,
        }, locale: locale);
        expect(find.text(expected), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      await mount(tester, {
        ...dataFixtures['eur_usd']!,
        'price': 0,
      }, locale: locale);
      expect(find.text('0${separator}00'), findsOneWidget);
    }
  });

  testWidgets('ticker shows local dates, today time, and only foreign offsets', (
    tester,
  ) async {
    final old = DateTime(2020, 10, 16, 17, 35);
    String stamp(DateTime date) {
      final minutes = date.timeZoneOffset.inMinutes;
      final hours = (minutes.abs() ~/ 60).toString().padLeft(2, '0');
      final rest = (minutes.abs() % 60).toString().padLeft(2, '0');
      return '${date.toIso8601String()}${minutes < 0 ? '-' : '+'}$hours:$rest';
    }

    await mount(tester, {
      ...dataFixtures['ibex']!,
      'asOf': stamp(old),
      'source': 'Test source',
    });
    expect(find.text('As of Oct 16, 17:35 · Test source'), findsOneWidget);
    await mount(tester, {
      ...dataFixtures['ibex']!,
      'asOf': stamp(old),
      'source': 'Test source',
    }, locale: const Locale('de'));
    expect(find.text('Stand: 16. Okt., 17:35 · Test source'), findsOneWidget);
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day, 17, 35);
    await mount(tester, {
      ...dataFixtures['ibex']!,
      'asOf': stamp(today),
      'source': 'Test source',
    });
    expect(find.text('As of 17:35 · Test source'), findsOneWidget);
    for (final (offset, suffix) in [
      ('+05:45', 'UTC+5:45'),
      ('-03:30', 'UTC-3:30'),
      ('Z', 'UTC+0'),
    ]) {
      await mount(tester, {
        ...dataFixtures['ibex']!,
        'asOf': '2020-10-16T17:35:00$offset',
        'source': 'Test source',
      });
      final parsed = DateTime.parse('2020-10-16T17:35:00$offset');
      final wall = DateTime.utc(2020, 10, 16, 17, 35);
      final foreign =
          wall.difference(parsed) != parsed.toLocal().timeZoneOffset;
      expect(
        find.text(
          'As of Oct 16, 17:35${foreign ? ' $suffix' : ''} · Test source',
        ),
        findsOneWidget,
      );
    }
  });

  testWidgets('ticker secondary stats stay on one compact line', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await mount(tester, dataFixtures['eur_usd']!);
    final range = find.text('1.0808–1.0856');
    expect(tester.getSize(range).height, lessThanOrEqualTo(24));
    expect(tester.widget<Text>(range).maxLines, 1);
  });

  testWidgets('ticker price unit shares the number baseline with a small gap', (
    tester,
  ) async {
    await mount(tester, dataFixtures['ibex']!);
    double baseline(Finder finder) =>
        tester.getTopLeft(finder).dy +
        tester
            .renderObject<RenderParagraph>(finder)
            .getDryBaseline(const BoxConstraints(), TextBaseline.alphabetic)!;
    final price = find.textContaining(RegExp(r'11,?842\.70'));
    final unit = find.text('points');
    expect(baseline(price), closeTo(baseline(unit), .1));
    expect(
      tester.getTopLeft(unit).dx - tester.getTopRight(price).dx,
      inInclusiveRange(4, 8),
    );
  });

  testWidgets(
    'ticker shows arrows and signs in both directions, including percent-only',
    (tester) async {
      for (final (fixture, expected) in [
        ('eur_usd', '▲ +0.0021 (+0.19 %)'),
        ('ibex', '▼ -62.4 (-0.52 %)'),
      ]) {
        await mount(tester, dataFixtures[fixture]!);
        final text = find.text(expected);
        expect(text, findsOneWidget);
        final c = Theme.of(tester.element(text)).extension<AppChroma>()!;
        expect(
          tester.widget<Text>(text).style!.color,
          fixture == 'ibex' ? c.danger : c.success,
        );
      }
      await mount(tester, {...dataFixtures['eur_usd']!}..remove('change'));
      expect(find.text('▲ (+0.19 %)'), findsOneWidget);
      await mount(
        tester,
        {...dataFixtures['eur_usd']!}
          ..remove('change')
          ..remove('changePct'),
      );
      expect(find.textContaining('▲'), findsNothing);
      expect(find.textContaining('▼'), findsNothing);
      expect(find.textContaining('As of Oct 16, 17:30'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'progress derives its bar and uses five accessible status icons',
    (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        await mount(tester, dataFixtures['job']!);
        expect(
          tester
              .widget<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator),
              )
              .value,
          .5,
        );
        for (final label in [
          'Completed',
          'Active',
          'Pending',
          'Failed',
          'Skipped',
        ]) {
          expect(find.bySemanticsLabel(label), findsWidgets);
        }
        for (final icon in [
          Icons.check_circle_outline,
          Icons.donut_large,
          Icons.radio_button_unchecked,
          Icons.cancel_outlined,
          Icons.block,
        ]) {
          expect(find.byIcon(icon), findsWidgets);
        }
        expect(find.byType(CircularProgressIndicator), findsNothing);
        await mount(tester, {...dataFixtures['job']!, 'percent': 12.5});
        expect(
          tester
              .widget<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator),
              )
              .value,
          .125,
        );
        expect(tester.takeException(), isNull);
      } finally {
        semantics.dispose();
      }
    },
  );

  testWidgets('progress keeps title and time together and is compact', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(358, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await mount(tester, dataFixtures['job']!);
    for (final (label, time) in [
      ('Prepare release', '14:02'),
      ('Build Windows package', '14:08'),
      ('Build Android release', '14:09'),
      ('Upload symbols', '14:10'),
    ]) {
      expect(
        tester.getTopLeft(find.text(time)).dy,
        closeTo(tester.getTopLeft(find.text(label)).dy, .1),
      );
    }
    for (final status in ['Completed', 'Active', 'Pending', 'Skipped']) {
      expect(find.text(status), findsNothing);
    }
    expect(
      find.text('Failed · Upload rejected; retry needed', findRichText: true),
      findsOneWidget,
    );
    // Round 1 was 566 logical pixels tall at this width.
    expect(
      tester.getSize(find.byType(UiBlockShell)).height,
      inInclusiveRange(280, 370),
    );
    await mount(tester, {
      ...dataFixtures['job']!,
      'items': [
        {'label': 'Upload', 'status': 'failed'},
      ],
    });
    expect(find.text('Failed'), findsOneWidget);
  });

  testWidgets('progress sample height is bounded to about 40 percent shorter', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(358, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await mount(tester, dataFixtures['job']!);
    expect(
      tester.getSize(find.byType(UiBlockShell)).height,
      inInclusiveRange(280, 370),
    );
  });

  testWidgets('progress shows only failure text, inline before its detail', (
    tester,
  ) async {
    await mount(tester, dataFixtures['job']!);
    for (final word in ['Completed', 'Active', 'Pending', 'Skipped']) {
      expect(find.text(word), findsNothing);
    }
    final failure = find.text(
      'Failed · Upload rejected; retry needed',
      findRichText: true,
    );
    expect(failure, findsOneWidget);
    final text = tester.widget<Text>(
      find.ancestor(of: failure, matching: find.byType(Text)).first,
    );
    final prefix = (text.textSpan! as TextSpan).children!.first as TextSpan;
    expect(
      prefix.style!.color,
      Theme.of(tester.element(failure)).extension<AppChroma>()!.danger,
    );
  });

  testWidgets('progress percent follows the app locale', (tester) async {
    for (final (locale, expected) in [
      (const Locale('en'), '50%'),
      (const Locale('de'), '50\u00a0%'),
      (const Locale('tr'), '%50'),
    ]) {
      await mount(tester, dataFixtures['job']!, locale: locale);
      expect(find.text(expected), findsOneWidget);
    }
  });

  testWidgets('tree plain rows are compact and branch targets remain 44 px', (
    tester,
  ) async {
    await mount(tester, {
      'type': 'tree',
      'title': 'Outline',
      'nodes': [
        {
          'label': 'Root',
          'children': [
            {'label': 'First'},
            {'label': 'Second'},
            {'label': 'Third'},
          ],
        },
      ],
    });
    final rowGap =
        tester.getTopLeft(find.text('Second')).dy -
        tester.getTopLeft(find.text('First')).dy;
    expect(rowGap, inInclusiveRange(32, 36));
    final root = find.byKey(const ValueKey('tree-0'));
    expect(tester.getSize(root).height, inInclusiveRange(44, 48));
    await tester.tapAt(tester.getBottomLeft(root) + const Offset(60, -2));
    await tester.pump();
    expect(find.text('First'), findsNothing);
  });

  testWidgets(
    'tree details share the row when they fit and wrap below otherwise',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(358, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      const long =
          'A long detail that needs the full row width to stay readable';
      await mount(tester, {
        'type': 'tree',
        'title': 'Team',
        'nodes': [
          {'label': 'Mobile', 'detail': 'Android and iOS'},
          {'label': 'Verification', 'detail': long},
        ],
      });
      final label = tester.getRect(find.text('Mobile'));
      final detail = tester.getRect(find.text('Android and iOS'));
      expect(detail.center.dy, closeTo(label.center.dy, 1));
      expect(
        detail.right,
        closeTo(
          tester.getRect(find.byType(UiBlockShell)).right -
              UiBlockShell.horizontalInset,
          .1,
        ),
      );
      final below = tester.getRect(find.text(long));
      final above = tester.getRect(find.text('Verification'));
      expect(below.top - above.bottom, inInclusiveRange(0, 4));
      expect(below.height, greaterThan(20));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('tree supports keyboard toggle, semantics and disabled state', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      await mount(tester, dataFixtures['files']!);
      final root = find.byKey(const ValueKey('tree-0'));
      expect(
        tester.getSemantics(root).flagsCollection.isExpanded,
        Tristate.isTrue,
      );
      expect(find.text('lib/'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(find.text('lib/'), findsNothing);
      expect(
        tester.getSemantics(root).flagsCollection.isExpanded,
        Tristate.isFalse,
      );
      await tester.tap(root);
      await tester.pump();
      expect(find.text('lib/'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await mount(tester, dataFixtures['files']!, enabled: false);
      await tester.tap(find.byKey(const ValueKey('tree-0')));
      await tester.pump();
      expect(find.text('lib/'), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('progress times and wide tree details reach the card end inset', (
    tester,
  ) async {
    await mount(tester, dataFixtures['job']!);
    final end =
        tester.getRect(find.byType(UiBlockShell)).right -
        UiBlockShell.horizontalInset;
    expect(tester.getRect(find.text('14:02')).right, closeTo(end, .1));
    await mount(tester, dataFixtures['org']!);
    expect(
      tester.getRect(find.text('Coordinates the release')).right,
      closeTo(end, .1),
    );
  });

  testWidgets(
    'sparkline handles absent, single, constant and extreme finite series',
    (tester) async {
      for (final series in <List<num>>[
        [],
        [1],
        [1, 1, 1],
        [-1e308, 0, 1e308],
        [0, 5e-324],
      ]) {
        await mount(tester, {...dataFixtures['eur_usd']!, 'series': series});
        expect(tester.takeException(), isNull);
        expect(find.text('1.0842'), findsOneWidget);
      }
    },
  );

  testWidgets('ticker stats fill the available grid columns', (tester) async {
    await mount(tester, dataFixtures['eur_usd']!);
    final shell = tester.getRect(find.byType(UiBlockShell));
    expect(
      tester.getRect(find.text('Day range')).left,
      closeTo(shell.center.dx + AppSpacing.m / 2, .1),
    );
  });

  for (final brightness in Brightness.values) {
    for (final width in [390.0, 760.0]) {
      testWidgets(
        'data blocks at 2x text, ${brightness.name}, $width, RTL and accent extremes',
        (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = Size(width, 900);
          addTearDown(tester.view.resetDevicePixelRatio);
          addTearDown(tester.view.resetPhysicalSize);
          for (final seed in [
            AccentPresets.all.first.color,
            AccentPresets.all[5].color,
          ]) {
            for (final direction in TextDirection.values) {
              for (final entry in dataFixtures.entries) {
                await tester.pumpWidget(
                  createTestApp(
                    overrides: const [],
                    theme: AppTheme.fromSeed(seed, brightness),
                    child: Scaffold(
                      body: MediaQuery(
                        data: const MediaQueryData(
                          textScaler: TextScaler.linear(2),
                          disableAnimations: true,
                        ),
                        child: Directionality(
                          textDirection: direction,
                          child: SingleChildScrollView(
                            child: UiBlockView(
                              key: ValueKey((entry.key, seed, direction)),
                              block: parseUiBlock(jsonEncode(entry.value)),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
                await tester.pumpAndSettle();
                expect(tester.takeException(), isNull, reason: entry.key);
              }
            }
          }
        },
      );
    }
  }
}
