// SPDX-License-Identifier: MIT
import 'dart:ui' as ui;
import 'package:flutter/rendering.dart';
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_chart_painter.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_chart.dart';
import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';
import 'ui_blocks_fixtures.dart';

class _TextCanvas implements Canvas {
  final paragraphs = <({double width, bool ellipsized, Offset offset})>[];
  @override
  void drawParagraph(ui.Paragraph paragraph, Offset offset) {
    paragraphs.add((
      width: paragraph.longestLine,
      ellipsized: paragraph.didExceedMaxLines,
      offset: offset,
    ));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final brightness in Brightness.values) {
    for (final scale in [1.0, 1.3, 2.0]) {
      testWidgets('phone country table $brightness scale=$scale fits', (
        tester,
      ) async {
        await tester.binding.setSurfaceSize(const Size(412, 915));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          createTestApp(
            overrides: [],
            theme: AppTheme.fromSeed(AccentPresets.defaultSeed, brightness),
            child: MediaQuery(
              data: MediaQueryData(
                textScaler: TextScaler.linear(scale),
                disableAnimations: true,
              ),
              child: Scaffold(
                body: SingleChildScrollView(
                  child: UiBlockView(
                    block: UiTableBlock(
                      columns: const [
                        UiTableColumn(label: 'Country'),
                        UiTableColumn(label: 'Population (millions)'),
                      ],
                      rows: const [
                        ['Germany', 84],
                        ['France', 68],
                        ['Spain', 48],
                        ['Italy', 59],
                        ['Poland', 38],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final horizontal = tester
            .stateList<ScrollableState>(find.byType(Scrollable))
            .where(
              (state) =>
                  axisDirectionToAxis(state.axisDirection) == Axis.horizontal,
            )
            .single;
        if (scale < 2) {
          expect(horizontal.position.maxScrollExtent, 0);
        }
        for (final text in [
          '84',
          '68',
          '48',
          '59',
          '38',
          'Population (millions)',
        ]) {
          final paragraph = tester.renderObject<RenderParagraph>(
            find.descendant(
              of: find.text(
                text == 'Population (millions)' ? text.toUpperCase() : text,
              ),
              matching: find.byType(RichText),
            ),
          );
          expect(paragraph.didExceedMaxLines, isFalse);
          final header = text == 'Population (millions)';
          final origin = paragraph.localToGlobal(Offset.zero);
          final bounds = header
              ? tester.getRect(find.byTooltip(text))
              : origin & paragraph.size;
          final display = paragraph.text.toPlainText();
          // Selection includes invisible trailing spaces on right-aligned
          // wrapped lines. Check the visible words against the padded header
          // bounds, including its reserved mono-tracking space.
          final ranges = header
              ? RegExp(r'\S+')
                    .allMatches(display)
                    .map(
                      (match) => TextSelection(
                        baseOffset: match.start,
                        extentOffset: match.end,
                      ),
                    )
              : [TextSelection(baseOffset: 0, extentOffset: text.length)];
          for (final range in ranges) {
            final boxes = paragraph.getBoxesForSelection(range);
            expect(boxes, isNotEmpty);
            for (final box in boxes) {
              expect(
                origin.dx + box.left,
                greaterThanOrEqualTo(bounds.left - .01),
              );
              expect(
                origin.dx + box.right,
                lessThanOrEqualTo(bounds.right + .01),
                reason: text,
              );
              expect(
                origin.dy + box.bottom,
                lessThanOrEqualTo(bounds.bottom + .01),
                reason: text,
              );
            }
          }
        }
        expect(
          tester.widget<DataTable>(find.byType(DataTable)).columns.last.numeric,
          isTrue,
        );
        await tester.tap(find.byTooltip('Country'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });
    }
  }
  testWidgets('phone chart paints every short label and bounds long labels', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(412, 915));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final scale in [1.0, 1.3, 2.0]) {
      for (final long in [false, true]) {
        await tester.pumpWidget(
          createTestApp(
            overrides: [],
            child: MediaQuery(
              data: MediaQueryData(
                textScaler: TextScaler.linear(scale),
                disableAnimations: true,
              ),
              child: Scaffold(
                body: UiBlockView(
                  block: UiChartBlock(
                    kind: UiChartKind.bar,
                    unit: 'million',
                    labels: long
                        ? List.generate(5, (i) => 'A very long country name $i')
                        : ['Germany', 'France', 'Spain', 'Italy', 'Poland'],
                    series: [
                      UiChartSeries(
                        name: 'Population',
                        values: [84, 68, 48, 59, 38],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
        final plot = find.byWidgetPredicate(
          (w) => w is CustomPaint && w.painter is UiChartPainter,
        );
        final painter =
            tester.widget<CustomPaint>(plot).painter! as UiChartPainter;
        final size = tester.getSize(plot);
        final canvas = _TextCanvas();
        painter.paint(canvas, size);
        final labels = canvas.paragraphs
            .where((p) => p.offset.dy > size.height - scale * 24 - 1)
            .toList();
        expect(labels, hasLength(5));
        for (var i = 0; i < labels.length; i++) {
          final label = labels[i];
          if (!long && scale == 1) {
            expect(label.ellipsized, isFalse);
          }
          expect(label.offset.dx, greaterThanOrEqualTo(0));
          expect(label.offset.dx + label.width, lessThanOrEqualTo(size.width));
          if (i > 0) {
            expect(
              labels[i - 1].offset.dx + labels[i - 1].width,
              lessThanOrEqualTo(label.offset.dx),
            );
          }
        }
        final values = <double>[];
        final recording = UiChartPainter(
          block: painter.block,
          colors: painter.colors,
          grid: painter.grid,
          textStyle: painter.textStyle,
          textScaler: painter.textScaler,
          direction: painter.direction,
          formatValue: (n) {
            values.add(n);
            return painter.formatValue(n);
          },
          selected: null,
        );
        recording.paint(_TextCanvas(), size);
        expect(
          values,
          isNot(contains(0)),
          reason: 'Zero is unitless on the axis',
        );
      }
    }
  });

  for (final width in [320.0, 900.0]) {
    for (final brightness in Brightness.values) {
      for (final scale in [1.0, 1.3, 2.0]) {
        testWidgets('all blocks width=$width ${brightness.name} scale=$scale', (
          tester,
        ) async {
          await tester.binding.setSurfaceSize(Size(width, 1200));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          for (final type in uiBlockSources.keys) {
            await tester.pumpWidget(
              createTestApp(
                overrides: [],
                theme: AppTheme.fromSeed(AccentPresets.defaultSeed, brightness),
                child: MediaQuery(
                  data: MediaQueryData(
                    textScaler: TextScaler.linear(scale),
                    disableAnimations: true,
                  ),
                  child: Scaffold(
                    body: SingleChildScrollView(
                      child: UiBlockView(
                        key: ValueKey(type),
                        block: fixtureBlock(type),
                        onSend: (_) async => true,
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();
            expect(tester.takeException(), isNull, reason: type);
          }
        });
      }
    }
  }
  for (final kind in UiChartKind.values) {
    testWidgets('chart $kind has spoken data and keyboard value inspection', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();

      await tester.pumpWidget(
        createTestApp(
          overrides: [],
          child: Scaffold(
            body: UiBlockView(
              block: UiChartBlock(
                title: 'Costs',
                kind: kind,
                labels: ['A', 'B'],
                series: [
                  UiChartSeries(name: 'Plan', values: [10, 20]),
                ],
                unit: '€',
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(
        find.bySemanticsLabel(RegExp(r'Costs.*Plan: A 10 €', dotAll: true)),
        findsWidgets,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(find.text('Plan: A 10 €'), findsOneWidget);
      final plot = find.byWidgetPredicate(
        (widget) => widget is CustomPaint && widget.painter is UiChartPainter,
      );
      final rect = tester.getRect(plot);
      final point = kind == UiChartKind.pie
          ? rect.center + Offset(rect.height * .3, 0)
          : rect.center;
      await tester.tapAt(point);
      await tester.pump();
      expect(
        tester
            .widgetList<Tooltip>(find.byType(Tooltip))
            .any((tip) => tip.message?.startsWith('Plan:') == true),
        isTrue,
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: point);
      await mouse.moveTo(point + const Offset(2, 2));
      await tester.pump();
      await mouse.removePointer();
      await tester.pump(const Duration(seconds: 3));

      expect(tester.takeException(), isNull);
      expect(find.byType(UiChart), findsOneWidget);
      semantics.dispose();
    });
  }
  testWidgets(
    'dense stacked charts and extreme finite values remain renderable',
    (tester) async {
      for (final kind in [
        UiChartKind.bar,
        UiChartKind.area,
        UiChartKind.line,
        UiChartKind.pie,
      ]) {
        for (final magnitude in [1e-320, 1.0, 1e308]) {
          final count = kind == UiChartKind.pie ? 8 : 50;
          final block = UiChartBlock(
            kind: kind,
            stacked: kind != UiChartKind.line && kind != UiChartKind.pie,
            labels: List.generate(count, (i) => 'A long category label $i'),
            series: [
              for (var s = 0; s < (kind == UiChartKind.pie ? 1 : 4); s++)
                UiChartSeries(
                  name: 'Series $s',
                  values: List.generate(
                    count,
                    (i) =>
                        (i.isEven || kind == UiChartKind.pie ? 1 : -1) *
                        magnitude,
                  ),
                ),
            ],
          );
          await tester.pumpWidget(
            createTestApp(
              overrides: [],
              child: Scaffold(
                body: SingleChildScrollView(child: UiBlockView(block: block)),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull, reason: '$kind $magnitude');
        }
      }
    },
  );
}
