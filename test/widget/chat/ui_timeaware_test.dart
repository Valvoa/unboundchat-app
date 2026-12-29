// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show SemanticsAction;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsNode;
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/types/dayplan/time_status.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_aware_markdown.dart';
import 'package:unboundchat/shared/providers/ui_block_clock_provider.dart';
import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_data_builders.dart';
import 'package:unboundchat/features/chat/data/providers/ui_block_state_provider.dart';

final timeawarePlan = <String, dynamic>{
  'type': 'dayplan',
  'date': '2027-02-14',
  'title': 'Example Park',
  'items': [
    {
      'time': '11:05',
      'title': 'Горные козы — №8',
      'detail': 'Показ горных коз',
    },
    {'time': '12:00', 'title': 'Медведи — №27'},
    {'time': '12:50', 'title': 'Пингвины — Demo Stage, №14'},
    {'time': '13:20', 'title': 'Черепахи — №36'},
  ],
  'legs': [
    {'mode': 'walk', 'duration': '5 min'},
    null,
    {'mode': 'walk', 'duration': '5 min'},
  ],
};

Future<void> pumpTimeBlock(
  WidgetTester tester,
  Map<String, dynamic> source,
  DateTime Function() clock, {
  double width = 390,
  double scale = 1,
  Brightness brightness = Brightness.light,
  Color? accent,
  bool rtl = false,
  Locale locale = const Locale('en'),
  DateTime? receipt,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 1500);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
  await pumpDesignGolden(
    tester,
    brightness: brightness,
    formFactor: DesignGoldenFormFactor.mobile,
    tickerModeEnabled: receipt != null,
    overrides: [
      uiBlockClockProvider.overrideWithValue(clock),
      if (receipt != null)
        uiBlockStateProvider(42).overrideWith(
          (ref) async => buildTestMessage(id: 42, createdAt: receipt),
        ),
    ],
    home: Builder(
      builder: (context) => Localizations.override(
        context: context,
        locale: locale,
        child: Theme(
          data: AppTheme.fromSeed(
            accent ?? AccentPresets.defaultSeed,
            brightness,
          ),
          child: Directionality(
            textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
            child: Scaffold(
              backgroundColor: context.chroma.canvas,
              body: MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: TextScaler.linear(scale)),
                child: SingleChildScrollView(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: UiBlockView(
                      block: parseUiBlock(jsonEncode(source)),
                      messageId: receipt != null ? 42 : null,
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
  if (receipt != null) await tester.pumpAndSettle();
}

void main() {
  for (final type in ['dayplan', 'timeline']) {
    for (final brightness in Brightness.values) {
      testWidgets(
        '$type keeps the flight live and Evening plain in $brightness',
        (tester) async {
          final source =
              jsonDecode(
                    File(
                      'test/unit/features/chat/ui_blocks/saved_transfer_dayplan.json',
                    ).readAsStringSync(),
                  )
                  as Map<String, dynamic>;
          if (type == 'timeline') {
            source['type'] = type;
            for (final item in source['items'] as List) {
              item['date'] = item['time'];
            }
          }
          final semantics = tester.ensureSemantics();
          try {
            // Timeline clocks get their date from the saved message receipt.
            final receipt = DateTime(2027, 2, 15, 9, 38).toUtc();
            var now = receipt.toLocal();
            await pumpTimeBlock(
              tester,
              source,
              () => now,
              brightness: brightness,
              receipt: receipt,
              width: brightness == Brightness.light ? 320 : 760,
              scale: 2,
              rtl: brightness == Brightness.dark,
              accent: brightness == Brightness.dark
                  ? AccentPresets.all.last.color
                  : AccentPresets.all[5].color,
            );
            final countdown = type == 'dayplan'
                ? 'Next · in 42 min'
                : 'in 42 min';
            expect(find.text(countdown), findsOneWidget);
            expect(
              find.bySemanticsLabel(RegExp('.*Перелёт.*42.*')),
              findsOneWidget,
            );
            const rest = 'Возвращение в отель и отдых';
            final title = find.widgetWithText(UiTimeTitle, rest);
            final plainTitle = tester.widget<UiTimeTitle>(title);
            expect(plainTitle.pill, isNull);
            expect(plainTitle.past, isFalse);
            expect(plainTitle.excludeTitleSemantics, isFalse);
            final row = find
                .ancestor(of: title, matching: find.byType(IntrinsicHeight))
                .first;
            final dot = tester
                .widgetList<Container>(
                  find.descendant(of: row, matching: find.byType(Container)),
                )
                .singleWhere((widget) => widget.constraints?.maxWidth == 9);
            final decoration = dot.decoration! as BoxDecoration;
            expect(
              decoration.color,
              Theme.of(
                tester.element(title),
              ).extension<AppChroma>()!.borderStrong,
            );
            expect(decoration.boxShadow, isNull);
            expect(
              find.bySemanticsLabel(RegExp('.*Возвращение в отель.*')),
              findsWidgets,
            );
            for (final (hour, minute, active) in [
              (10, 40, 'Перелёт Образцово → Примерный'),
              (11, 50, 'Получить машину в DemoCar, терминал T4'),
            ]) {
              now = DateTime(2027, 2, 15, hour, minute);
              await tester.pump(const Duration(minutes: 1));
              await tester.pump();
              expect(
                find.bySemanticsLabel(RegExp('.*$active.*Now.*')),
                findsOneWidget,
              );
            }
            now = DateTime(2027, 2, 15, 21);
            await tester.pump(const Duration(minutes: 1));
            await tester.pump();
            expect(find.text('Now'), findsNothing);
            expect(tester.widget<UiTimeTitle>(title).past, isFalse);
            expect(tester.widget<UiTimeTitle>(title).pill, isNull);
            expect(tester.takeException(), isNull);
          } finally {
            semantics.dispose();
          }
        },
      );
    }
  }
  testWidgets('saved recipe 78 renders both full long steps', (tester) async {
    final source =
        jsonDecode(
              File(
                'test/unit/features/chat/ui_blocks/saved_recipe_78.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    await pumpTimeBlock(tester, source, () => DateTime(2027, 2, 15));
    final steps = source['steps'] as List;
    expect(find.text(steps[1] as String), findsOneWidget);
    expect(find.text(steps[5] as String), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  for (final brightness in Brightness.values) {
    for (final width in [320.0, 760.0, 1440.0]) {
      testWidgets(
        'hourly timeline shows Now and in 2 h in $brightness at $width and ticks',
        (tester) async {
          var now = DateTime(2027, 2, 15, 12);
          final semantics = tester.ensureSemantics();
          try {
            await pumpTimeBlock(
              tester,
              {
                'type': 'timeline',
                'items': [
                  {
                    'date': DateTime(2027, 2, 15, 9).toUtc().toIso8601String(),
                    'title': 'Breakfast',
                  },
                  {
                    'date': DateTime(2027, 2, 15, 12).toUtc().toIso8601String(),
                    'title': 'Lunch',
                  },
                  {
                    'date': DateTime(2027, 2, 15, 14).toUtc().toIso8601String(),
                    'title': 'Walk',
                  },
                ],
              },
              () => now,
              brightness: brightness,
              width: width,
              rtl: width == 760,
              scale: 2,
              accent: brightness == Brightness.dark
                  ? AccentPresets.all.last.color
                  : AccentPresets.all[5].color,
            );
            expect(find.text('Ended'), findsOneWidget);
            expect(find.text('Now'), findsOneWidget);
            expect(find.text('in 2 h'), findsOneWidget);
            expect(
              find.bySemanticsLabel(RegExp('.*Lunch.*Now.*')),
              findsOneWidget,
            );
            now = DateTime(2027, 2, 15, 14);
            await tester.pump(const Duration(minutes: 1));
            await tester.pump();
            expect(find.text('Now'), findsOneWidget);
            expect(find.text('in 2 h'), findsNothing);
            expect(
              find.bySemanticsLabel(RegExp('.*Walk.*Now.*')),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);
          } finally {
            semantics.dispose();
          }
        },
      );
    }
  }
  for (final receiptDay in [14, 15]) {
    testWidgets('timeline reads same-day message receipt ($receiptDay)', (
      tester,
    ) async {
      final source = {
        'type': 'timeline',
        'items': [
          {'date': '12:00', 'title': 'Lunch'},
          {'date': '14:00', 'title': 'Walk'},
        ],
      };
      await pumpDesignGolden(
        tester,
        brightness: Brightness.light,
        formFactor: DesignGoldenFormFactor.mobile,
        tickerModeEnabled: true,
        overrides: [
          uiBlockClockProvider.overrideWithValue(
            () => DateTime(2027, 2, 15, 12),
          ),
          uiBlockStateProvider(42).overrideWith(
            (ref) async => buildTestMessage(
              id: 42,
              createdAt: DateTime(2027, 2, receiptDay, 11).toUtc(),
            ),
          ),
        ],
        home: Scaffold(
          body: UiAwareMarkdown(
            messageId: 42,
            text: '```ui\n${jsonEncode(source)}\n```',
            markdownBuilder: (text) => Text(text),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Now'),
        receiptDay == 15 ? findsOneWidget : findsNothing,
      );
      expect(
        find.text('in 2 h'),
        receiptDay == 15 ? findsOneWidget : findsNothing,
      );
    });
  }

  test('zone labels hide matching offsets and label the converted clock', () {
    expect(
      uiTimeZoneLabel('2027-02-14T12:20:00Z', deviceOffset: Duration.zero),
      '',
    );
    expect(
      uiTimeZoneLabel(
        '2027-02-14T12:20:00+02:00',
        deviceOffset: const Duration(hours: 2),
      ),
      '',
    );
    expect(
      uiTimeZoneLabel(
        '2027-02-14T12:20:00Z',
        deviceOffset: const Duration(hours: 1),
      ),
      ' UTC+1',
    );
    expect(
      uiTimeZoneLabel('2027-02-14T12:20:00+01:00', deviceOffset: Duration.zero),
      ' UTC',
    );
    expect(
      uiTimeZoneLabel(
        '2027-02-14T12:20:00Z',
        deviceOffset: const Duration(hours: 5, minutes: 45),
      ),
      ' UTC+5:45',
    );
    expect(
      uiTimeZoneLabel(
        '2027-02-14T12:20:00Z',
        deviceOffset: const Duration(hours: -3, minutes: -30),
      ),
      ' UTC-3:30',
    );
  });
  testWidgets('event converts foreign offsets, ranges and midnight dates', (
    tester,
  ) async {
    const source = '2027-02-14T23:40:00-11:00';
    const endSource = '2027-02-15T00:40:00-11:00';
    final local = DateTime.parse(source).toLocal();
    final end = DateTime.parse(endSource).toLocal();
    // The fixture crosses midnight in its source zone; its local range is on
    // one day in both UTC and Europe/Zagreb (the verification environments).
    final offset = local.timeZoneOffset;
    final minutes = offset.inMinutes.abs();
    final zone = minutes == 0
        ? ' UTC'
        : ' UTC${offset.isNegative ? '-' : '+'}${minutes ~/ 60}${minutes % 60 == 0 ? '' : ':${(minutes % 60).toString().padLeft(2, '0')}'}';
    await pumpTimeBlock(tester, {
      'type': 'event',
      'title': 'Night show',
      'start': source,
      'end': endSource,
    }, () => DateTime(2027, 2, 14));
    expect(find.text(DateFormat.MMMd('en').format(local)), findsOneWidget);
    expect(
      find.text(
        '${DateFormat.Hm('en').format(local)}–${DateFormat.Hm('en').format(end)}$zone',
      ),
      findsOneWidget,
    );
  });
  for (final type in ['dayplan', 'timeline']) {
    testWidgets('$type pills trail short titles on the same top line', (
      tester,
    ) async {
      await pumpTimeBlock(tester, {
        'type': type,
        'date': '2027-02-14',
        'items': [
          {'time': '12:00', 'date': '2027-02-14', 'title': 'A'},
          {'time': '12:30', 'date': '2027-02-15', 'title': 'B'},
        ],
      }, () => DateTime(2027, 2, 14, 12, 20));
      for (final (title, label) in [
        ('A', type == 'dayplan' ? 'Now' : 'Today'),
        ('B', type == 'dayplan' ? 'Next · in 10 min' : 'Next'),
      ]) {
        final text = tester.getRect(find.text(title));
        final pill = tester.getRect(find.widgetWithText(UiTimePill, label));
        expect(text.top, closeTo(pill.top, 1), reason: '$type $label');
        expect(text.right, lessThan(pill.left));
      }
    });
    testWidgets('$type long title comes before its wrapped pill', (
      tester,
    ) async {
      const title = 'A long stop name that needs several full lines';
      await pumpTimeBlock(
        tester,
        {
          'type': type,
          'date': '2027-02-14',
          'items': [
            {'time': '12:00', 'date': '2027-02-14', 'title': title},
          ],
        },
        () => DateTime(2027, 2, 14, 12, 20),
        width: 320,
        scale: 2,
      );
      final text = tester.getRect(find.text(title));
      final pill = tester.getRect(find.byType(UiTimePill));
      expect(text.bottom, lessThanOrEqualTo(pill.top));
      expect(tester.takeException(), isNull);
    });
  }
  testWidgets('dayplan current dot and halo are circular and soft', (
    tester,
  ) async {
    await pumpTimeBlock(
      tester,
      timeawarePlan,
      () => DateTime(2027, 2, 14, 12, 40),
    );
    final dots = tester
        .widgetList<Container>(find.byType(Container))
        .where(
          (widget) =>
              widget.decoration is BoxDecoration &&
              (widget.decoration! as BoxDecoration).boxShadow != null,
        );
    final halo = dots
        .map((widget) => widget.decoration! as BoxDecoration)
        .singleWhere(
          (decoration) => decoration.boxShadow!.any((s) => s.spreadRadius > 0),
        );
    expect(halo.shape, BoxShape.circle);
    expect(halo.boxShadow!.single.blurRadius, greaterThan(0));
  });
  for (final locale in [const Locale('en'), const Locale('ru')]) {
    for (final live in [true, false]) {
      testWidgets('timeline dates use $locale with live=$live', (tester) async {
        await pumpTimeBlock(
          tester,
          {
            'type': 'timeline',
            'items': [
              {'date': '2027-02-13', 'title': 'This year'},
              {'date': '2028-02-13', 'title': 'Next year'},
              if (!live) {'date': 'Next spring', 'title': 'Free text'},
            ],
          },
          () => DateTime(2027, 2, 14),
          locale: locale,
        );
        expect(
          find.text(locale.languageCode == 'ru' ? '13 февр.' : 'Feb 13'),
          findsOneWidget,
        );
        expect(
          find.text(
            DateFormat.yMMMd(locale.toString()).format(DateTime(2028, 2, 13)),
          ),
          findsOneWidget,
        );
        expect(find.text('2027-02-13'), findsNothing);
        if (!live) expect(find.text('Next spring'), findsOneWidget);
      });
    }
  }
  testWidgets('event uses device time and drops the current year', (
    tester,
  ) async {
    final local = DateTime(2027, 2, 14, 14, 20);
    final offset = local.timeZoneOffset;
    final sign = offset.isNegative ? '-' : '+';
    final minutes = offset.inMinutes.abs();
    final zone =
        '$sign${(minutes ~/ 60).toString().padLeft(2, '0')}:${(minutes % 60).toString().padLeft(2, '0')}';
    await pumpTimeBlock(tester, {
      'type': 'event',
      'title': 'Show',
      'start': '${local.toIso8601String()}$zone',
    }, () => DateTime(2027, 2, 14, 12, 20));
    expect(find.text('14:20'), findsOneWidget);
    expect(find.text('Feb 14'), findsOneWidget);
    expect(find.text('Feb 14, 2027'), findsNothing);
  });
  testWidgets('event keeps the year for a different year', (tester) async {
    await pumpTimeBlock(tester, {
      'type': 'event',
      'title': 'Show',
      'start': '2028-02-14T12:20:00Z',
    }, () => DateTime(2027, 2, 14));
    expect(find.text('Feb 14, 2028'), findsOneWidget);
  });
  testWidgets('dayplan shows now, next countdown and state semantics', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      await pumpTimeBlock(
        tester,
        timeawarePlan,
        () => DateTime(2027, 2, 14, 12, 40),
      );
      expect(find.text('Now'), findsOneWidget);
      expect(find.text('Next · in 10 min'), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('.*Медведи.*Now.*')), findsOneWidget);
      expect(
        find.bySemanticsLabel(RegExp('.*Пингвины.*Next, in 10 minutes.*')),
        findsOneWidget,
      );
      expect(
        find.bySemanticsLabel(RegExp('.*Горные козы.*Done.*')),
        findsOneWidget,
      );
    } finally {
      semantics.dispose();
    }
  });
  testWidgets('live stop keeps a separate named Map link', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      final source =
          jsonDecode(jsonEncode(timeawarePlan)) as Map<String, dynamic>;
      (source['items'] as List)[1]['place'] = {'name': 'Example Park'};
      await pumpTimeBlock(tester, source, () => DateTime(2027, 2, 14, 12, 40));
      // RichText spans own semantic nodes without their own widget element.
      final nodes = <SemanticsNode>[];
      void visit(SemanticsNode node) {
        nodes.add(node);
        node.visitChildren((child) {
          visit(child);
          return true;
        });
      }

      for (final view in tester.binding.renderViews) {
        visit(view.owner!.semanticsOwner!.rootSemanticsNode!);
      }
      final map = nodes.singleWhere((node) => node.label == 'Map');
      expect(map.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      expect(find.bySemanticsLabel(RegExp('.*Медведи.*Now.*')), findsOneWidget);
    } finally {
      semantics.dispose();
    }
  });
  testWidgets('spoken countdown uses Finnish relative-time word forms', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      await pumpDesignGolden(
        tester,
        brightness: Brightness.light,
        formFactor: DesignGoldenFormFactor.mobile,
        overrides: [
          uiBlockClockProvider.overrideWithValue(
            () => DateTime(2027, 2, 14, 9, 55),
          ),
        ],
        home: Builder(
          builder: (context) => Localizations.override(
            context: context,
            locale: const Locale('fi'),
            child: Scaffold(
              body: UiBlockView(block: parseUiBlock(jsonEncode(timeawarePlan))),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.bySemanticsLabel(RegExp('.*1 tunnin 10 minuutin kuluttua.*')),
        findsOneWidget,
      );
    } finally {
      semantics.dispose();
    }
  });
  testWidgets('next shows hours and speaks full time units', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      await pumpTimeBlock(
        tester,
        timeawarePlan,
        () => DateTime(2027, 2, 14, 9, 55),
      );
      expect(find.text('Next · in 1 h 10 min'), findsOneWidget);
      expect(
        find.bySemanticsLabel(RegExp('.*Next, in 1 hour 10 minutes.*')),
        findsOneWidget,
      );
    } finally {
      semantics.dispose();
    }
  });
  testWidgets(
    'minute boundary updates just the block and stops in background',
    (tester) async {
      var now = DateTime(2027, 2, 14, 12, 40, 40);
      await pumpTimeBlock(tester, timeawarePlan, () => now);
      expect(find.text('Next · in 10 min'), findsOneWidget);
      now = DateTime(2027, 2, 14, 12, 41);
      await tester.pump(const Duration(seconds: 19));
      expect(find.text('Next · in 10 min'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Next · in 9 min'), findsOneWidget);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      now = DateTime(2027, 2, 14, 12, 50);
      await tester.pump(const Duration(minutes: 9));
      expect(find.text('Next · in 9 min'), findsOneWidget);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(find.text('Next · in 30 min'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(minutes: 2));
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('another day is unchanged across ticks', (tester) async {
    var now = DateTime(2027, 2, 15, 12, 40);
    await pumpTimeBlock(tester, timeawarePlan, () => now);
    expect(find.text('Now'), findsNothing);
    expect(find.textContaining('Next ·'), findsNothing);
    now = now.add(const Duration(minutes: 1));
    await tester.pump(const Duration(minutes: 1));
    expect(find.text('Now'), findsNothing);
    expect(find.textContaining('Next ·'), findsNothing);
  });
  testWidgets('inactive plan keeps the original time column for ranges', (
    tester,
  ) async {
    final source =
        jsonDecode(jsonEncode(timeawarePlan)) as Map<String, dynamic>;
    (source['items'] as List)[1]['time'] = '12:00–12:45';
    await pumpTimeBlock(
      tester,
      source,
      () => DateTime(2027, 2, 15, 12, 40),
      scale: 2,
    );
    expect(find.text('Now'), findsNothing);
    expect(tester.getSize(find.text('11:05')).width, 46);
  });
  testWidgets('event shows hours and minute countdown, then now and ended', (
    tester,
  ) async {
    var now = DateTime(2027, 2, 14, 10, 50);
    await pumpTimeBlock(tester, {
      'type': 'event',
      'title': 'Show',
      'start': DateTime(2027, 2, 14, 13).toUtc().toIso8601String(),
    }, () => now);
    expect(find.text('in 2 h 10 min'), findsOneWidget);
    now = DateTime(2027, 2, 14, 13);
    await tester.pump(const Duration(minutes: 1));
    expect(find.text('Now'), findsOneWidget);
    now = DateTime(2027, 2, 14, 14);
    await tester.pump(const Duration(minutes: 1));
    expect(find.text('Ended'), findsOneWidget);
  });
  testWidgets(
    'timeline changes at local midnight and invalid labels stay plain',
    (tester) async {
      var now = DateTime(2027, 2, 14, 23, 59);
      await pumpTimeBlock(tester, {
        'type': 'timeline',
        'items': [
          {'date': '2027-02-14', 'title': 'Today stop'},
          {'date': '2027-02-15', 'title': 'Tomorrow stop'},
        ],
      }, () => now);
      expect(find.text('Today'), findsOneWidget);
      expect(find.text('Next'), findsOneWidget);
      now = DateTime(2027, 2, 15);
      await tester.pump(const Duration(minutes: 1));
      expect(find.text('Today'), findsOneWidget);
      expect(find.text('Next'), findsNothing);
      await pumpTimeBlock(tester, {
        'type': 'timeline',
        'items': [
          {'date': 'October', 'title': 'A stop'},
        ],
      }, () => now);
      expect(find.text('Today'), findsNothing);
    },
  );
  for (final width in [320.0, 390.0, 760.0]) {
    testWidgets('range times and 200% text fit at $width', (tester) async {
      final source =
          jsonDecode(jsonEncode(timeawarePlan)) as Map<String, dynamic>;
      (source['items'] as List)[1]['time'] = '12:00–12:45';
      await pumpTimeBlock(
        tester,
        source,
        () => DateTime(2027, 2, 14, 12, 40),
        width: width,
        scale: 2,
      );
      expect(find.text('Now'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
  for (final brightness in Brightness.values) {
    testWidgets('live states fit with RTL and amber in ${brightness.name}', (
      tester,
    ) async {
      await pumpTimeBlock(
        tester,
        timeawarePlan,
        () => DateTime(2027, 2, 14, 12, 40),
        brightness: brightness,
        accent: AccentPresets.all[5].color,
        rtl: true,
      );
      expect(find.text('Now'), findsOneWidget);
      expect(find.text('Next · in 10 min'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
  for (final hour in [12, 21]) {
    testWidgets(
      'markdown uses saved receipt at $hour without changing other blocks',
      (tester) async {
        final source = Map<String, dynamic>.from(timeawarePlan)..remove('date');
        await pumpDesignGolden(
          tester,
          brightness: Brightness.light,
          formFactor: DesignGoldenFormFactor.mobile,
          // Riverpod pauses async subscriptions under the golden harness's
          // default disabled TickerMode; this test needs the message read live.
          tickerModeEnabled: true,
          overrides: [
            uiBlockClockProvider.overrideWithValue(
              () => DateTime(2027, 2, 14, 12, 20),
            ),
            uiBlockStateProvider(42).overrideWith(
              (ref) async => buildTestMessage(
                id: 42,
                createdAt: DateTime(
                  2027,
                  2,
                  14,
                  hour,
                  hour == 12 ? 15 : 0,
                ).toUtc(),
              ),
            ),
          ],
          home: Scaffold(
            body: UiAwareMarkdown(
              messageId: 42,
              text: '```ui\n${jsonEncode(source)}\n```',
              markdownBuilder: (text) => Text(text),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Медведи — №27'), findsOneWidget);
        expect(find.text('Now'), hour == 12 ? findsOneWidget : findsNothing);
      },
    );
  }
}
