// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/chat/data/providers/ui_block_state_provider.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block_parser.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_aware_markdown.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_shell.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_block_view.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_database.dart';
import 'ui_blocks_info_fixtures.dart';
import 'ui_blocks_fixtures.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  Future<void> mount(
    WidgetTester tester,
    String type, {
    double width = 390,
    Map<String, Object?>? payload,
    Map<String, dynamic> saved = const {},
    ValueChanged<Map<String, dynamic>?>? changed,
    ThemeData? theme,
    double scale = 1,
    bool rtl = false,
  }) async {
    await tester.binding.setSurfaceSize(Size(width, 1100));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        theme: theme,
        child: Scaffold(
          body: MediaQuery(
            data: MediaQueryData(
              textScaler: TextScaler.linear(scale),
              disableAnimations: true,
            ),
            child: Directionality(
              textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
              child: SingleChildScrollView(
                child: UiBlockView(
                  key: UniqueKey(),
                  block: parseUiBlock(
                    jsonEncode(payload ?? infoBlockPayloads[type]),
                  ),
                  initialState: saved,
                  onChanged: changed,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('shell kicker ends at the content edge', (tester) async {
    const contentKey = ValueKey('shell-content');
    for (final width in [390.0, 760.0]) {
      for (final rtl in [false, true]) {
        for (final variant in ['kicker', 'counter']) {
          for (final title in ['Anaga walk', null]) {
            await tester.binding.setSurfaceSize(Size(width, 1100));
            addTearDown(() => tester.binding.setSurfaceSize(null));
            await tester.pumpWidget(
              createTestApp(
                overrides: const [],
                child: Directionality(
                  textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
                  child: Scaffold(
                    body: UiBlockShell(
                      title: title,
                      kicker: variant == 'kicker' ? 'Trip notes' : null,
                      trailing: variant == 'counter'
                          ? const Text('2 / 5')
                          : null,
                      child: const SizedBox(key: contentKey, height: 20),
                    ),
                  ),
                ),
              ),
            );
            final kicker = tester.getRect(
              find.text(variant == 'kicker' ? 'TRIP NOTES' : '2 / 5'),
            );
            final content = tester.getRect(find.byKey(contentKey));
            expect(
              rtl ? kicker.left : kicker.right,
              closeTo(rtl ? content.left : content.right, .01),
            );
          }
        }
      }
    }
  });

  testWidgets('shell keeps a long title on one line with ellipsis', (
    tester,
  ) async {
    await mount(
      tester,
      'facts',
      payload: {
        ...infoBlockPayloads['facts']!,
        'title': List.filled(10, 'A long walk title').join(' '),
      },
    );
    final title = find.text(List.filled(10, 'A long walk title').join(' '));
    final paragraph = tester.renderObject<RenderParagraph>(
      find.descendant(of: title, matching: find.byType(RichText)),
    );
    expect(paragraph.maxLines, 1);
    expect(paragraph.overflow, TextOverflow.ellipsis);
    expect(paragraph.didExceedMaxLines, isTrue);
  });

  testWidgets('callout links flow as text at normal line height', (
    tester,
  ) async {
    for (final label in [
      'park guide',
      'park guide with a long trail description that wraps across lines',
    ]) {
      final text = 'Check the $label.';
      await mount(
        tester,
        'callout',
        payload: {...infoBlockPayloads['callout']!, 'text': text},
      );
      final plain = find.byWidgetPredicate(
        (widget) => widget is RichText && widget.text.toPlainText() == text,
      );
      final normalHeight = tester.getSize(plain).height;
      await mount(
        tester,
        'callout',
        payload: {
          ...infoBlockPayloads['callout']!,
          'text': 'Check the [$label](https://example.org/park).',
        },
      );
      final richText = find.byWidgetPredicate(
        (widget) =>
            widget is RichText &&
            widget.text.toPlainText().startsWith('Check the'),
      );
      final paragraph = tester.renderObject<RenderParagraph>(richText);
      expect(paragraph.text.toPlainText(), text);
      expect(paragraph.size.height, closeTo(normalHeight, .01));
      final boxes = paragraph.getBoxesForSelection(
        TextSelection(
          baseOffset: 'Check the '.length,
          extentOffset: text.length - 1,
        ),
      );
      expect(boxes, hasLength(label == 'park guide' ? 1 : 2));
      if (label == 'park guide') {
        final prefix = paragraph
            .getBoxesForSelection(
              const TextSelection(baseOffset: 0, extentOffset: 9),
            )
            .single;
        expect(boxes.single.top, closeTo(prefix.top, .01));
      }
      void checkTextOnly(InlineSpan span) {
        expect(span, isNot(isA<WidgetSpan>()));
        if (span is TextSpan) {
          for (final child in span.children ?? <InlineSpan>[]) {
            checkTextOnly(child);
          }
        }
      }

      checkTextOnly(paragraph.text);
    }
  });

  testWidgets(
    'compare cards scroll on phones, fit on wide screens and keep the explicit pick',
    (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        await mount(tester, 'compare');
        expect(
          tester
              .getSemantics(find.byKey(const ValueKey('compare-card-0')))
              .flagsCollection
              .isSelected,
          Tristate.isFalse,
        );
        expect(
          tester
              .getSemantics(find.byKey(const ValueKey('compare-card-1')))
              .flagsCollection
              .isSelected,
          Tristate.isTrue,
        );
        final scroll = tester
            .stateList<ScrollableState>(find.byType(Scrollable))
            .singleWhere(
              (s) => axisDirectionToAxis(s.axisDirection) == Axis.horizontal,
            );
        expect(scroll.position.maxScrollExtent, greaterThan(0));
        await tester.drag(
          find.byType(SingleChildScrollView).last,
          const Offset(-300, 0),
        );
        await tester.pumpAndSettle();
        expect(scroll.position.pixels, greaterThan(0));
        await mount(tester, 'compare', width: 1000);
        final wide = tester
            .stateList<ScrollableState>(find.byType(Scrollable))
            .singleWhere(
              (s) => axisDirectionToAxis(s.axisDirection) == Axis.horizontal,
            );
        expect(wide.position.maxScrollExtent, 0);
        expect(find.text('€85 / night'), findsOneWidget);
      } finally {
        semantics.dispose();
      }
    },
  );

  testWidgets(
    'compare falls back to the first badge and details can be saved and restored',
    (tester) async {
      Map<String, dynamic>? saved;
      final payload =
          jsonDecode(jsonEncode(infoBlockPayloads['compare']))
              as Map<String, Object?>;
      ((payload['items'] as List)[1] as Map).remove('pick');
      await mount(
        tester,
        'compare',
        payload: payload,
        changed: (value) => saved = value,
      );
      final semantics = tester.ensureSemantics();
      try {
        expect(
          tester
              .getSemantics(find.byKey(const ValueKey('compare-card-0')))
              .flagsCollection
              .isSelected,
          Tristate.isTrue,
        );
        expect(find.text('Cafés nearby'), findsNothing);
        await tester.tap(find.byKey(const ValueKey('compare-details-0')));
        await tester.pumpAndSettle();
        expect(find.text('Cafés nearby'), findsOneWidget);
        expect(saved, {
          'expanded': [0],
        });
        await mount(tester, 'compare', payload: payload, saved: saved!);
        expect(find.text('Cafés nearby'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('compare-details-0')));
        await tester.pumpAndSettle();
        expect(find.text('Cafés nearby'), findsNothing);
      } finally {
        semantics.dispose();
      }
    },
  );

  testWidgets(
    'callout shows bold, italic and an actionable link without loading images',
    (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        final launched = <Object?>[];
        const channel = MethodChannel('plugins.flutter.io/url_launcher');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              if (call.method == 'launch') {
                launched.add((call.arguments as Map)['url']);
              }
              return true;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null),
        );
        await mount(
          tester,
          'callout',
          payload: {
            ...infoBlockPayloads['callout']!,
            'text':
                'Bring **water** and a *jacket*. [Park guide](https://example.org/park) ![private](https://example.org/image.png)',
          },
        );
        final spans = <TextSpan>[];
        void visit(InlineSpan span) {
          if (span is TextSpan) {
            spans.add(span);
            for (final child in span.children ?? <InlineSpan>[]) {
              visit(child);
            }
          }
        }

        for (final element in find.byType(RichText).evaluate()) {
          visit((element.widget as RichText).text);
        }
        expect(
          spans.any(
            (s) => s.text == 'water' && s.style?.fontWeight == FontWeight.bold,
          ),
          isTrue,
        );
        expect(
          spans.any(
            (s) => s.text == 'jacket' && s.style?.fontStyle == FontStyle.italic,
          ),
          isTrue,
        );
        expect(find.byType(Image), findsNothing);
        expect(
          find.semantics.byLabel('Park guide').evaluate().single,
          matchesSemantics(
            label: 'Park guide',
            isLink: true,
            hasTapAction: true,
          ),
        );
        // Inline links use the same message-link helper as the surrounding answer.
        final richText = find.byWidgetPredicate(
          (widget) =>
              widget is RichText &&
              widget.text.toPlainText().contains('Park guide'),
        );
        final paragraph = tester.renderObject<RenderParagraph>(richText);
        final start = paragraph.text.toPlainText().indexOf('Park guide');
        final box = paragraph
            .getBoxesForSelection(
              TextSelection(
                baseOffset: start,
                extentOffset: start + 'Park guide'.length,
              ),
            )
            .first;
        await tester.tapAt(paragraph.localToGlobal(box.toRect().center));
        await tester.pumpAndSettle();
        // The platform boundary stays mocked; no network call is made.
        expect(launched, ['https://example.org/park']);
      } finally {
        semantics.dispose();
      }
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets(
      'all info blocks handle $brightness, large text, RTL and accent extremes',
      (tester) async {
        for (final accent in [
          AccentPresets.all.first.color,
          AccentPresets.all[5].color,
        ]) {
          for (final type in infoBlockPayloads.keys) {
            await mount(
              tester,
              type,
              width: 320,
              scale: 2,
              rtl: true,
              theme: AppTheme.fromSeed(accent, brightness),
            );
            expect(tester.takeException(), isNull, reason: type);
            expect(find.byType(UiBlockShell), findsOneWidget);
          }
        }
      },
    );
  }

  testWidgets('compare details can be opened with the keyboard', (
    tester,
  ) async {
    await mount(tester, 'compare', width: 1000);
    final label = find
        .descendant(
          of: find.byKey(const ValueKey('compare-details-0')),
          matching: find.byType(Text),
        )
        .first;
    for (
      var tab = 0;
      tab < 4 && !Focus.of(tester.element(label)).hasPrimaryFocus;
      tab++
    ) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    expect(Focus.of(tester.element(label)).hasPrimaryFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('Cafés nearby'), findsOneWidget);
  });

  testWidgets('long facts and tradeoffs wrap and full timelines stay visible', (
    tester,
  ) async {
    final long = List.filled(8, 'A longer useful label').join(' ');
    for (final width in [320.0, 760.0]) {
      for (final type in ['facts', 'proscons', 'scorecard', 'timeline']) {
        final payload =
            jsonDecode(jsonEncode(infoBlockPayloads[type]))
                as Map<String, Object?>;
        if (type == 'proscons') {
          payload['pros'] = [long];
          payload['cons'] = [long];
        } else {
          final field = type == 'scorecard' ? 'criteria' : 'items';
          final first = (payload[field] as List).first as Map;
          final item = {...first};
          for (final key in ['label', 'title', 'date', 'detail', 'value']) {
            if (item[key] is String) {
              item[key] = long;
            }
          }
          payload[field] = List.filled(
            type == 'facts'
                ? 16
                : type == 'timeline'
                ? 20
                : 8,
            item,
          );
        }
        await mount(tester, type, width: width, scale: 2, payload: payload);
        expect(tester.takeException(), isNull, reason: type);
      }
    }
  });

  testWidgets('every restyled legacy block uses the shared shell', (
    tester,
  ) async {
    for (final source in uiBlockSources.values) {
      await mount(
        tester,
        'unused',
        payload: jsonDecode(source) as Map<String, Object?>,
      );
      expect(find.byType(UiBlockShell), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('compare expansions survive a database-backed remount', (
    tester,
  ) async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
    );
    final source = jsonEncode(infoBlockPayloads['compare']);
    Future<void> mountSaved() async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [databaseProvider.overrideWithValue(db)],
          child: Scaffold(
            body: SingleChildScrollView(
              child: UiAwareMarkdown(
                messageId: message.id,
                text: '```ui\n$source\n```',
                markdownBuilder: Text.new,
              ),
            ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pumpAndSettle();
    }

    await mountSaved();
    await tester.tap(find.byKey(const ValueKey('compare-details-0')));
    await tester.pump();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(UiAwareMarkdown)),
    );
    await tester.runAsync(
      () => container.read(uiBlockStateWriterProvider).flush(),
    );
    await tester.pumpWidget(const SizedBox());
    await mountSaved();
    expect(find.text('Cafés nearby'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
