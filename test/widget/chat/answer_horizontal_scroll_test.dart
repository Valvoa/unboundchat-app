// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/presentation/widgets/answer_horizontal_scroll.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/markdown_answer_table.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_compare.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/ui_table.dart';

import '../../helpers/test_app.dart';
import 'ui_blocks_fixtures.dart';

/// Wide answer content scrolls sideways without a bar on top of it.
///
/// On a phone the chat body carries the system navigation inset, and the
/// scrollbar used it to lift its thumb onto the compare cards.
void main() {
  setUp(() async => initTestPreferences());
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  const navigationInset = EdgeInsets.only(bottom: 48);
  const wideMarkdownTable =
      '| Venue | Kitchen | Drinks | Address |\n|---|---|---|---|\n'
      '| Izakaya | Asian kitchen and cocktails | Long cocktail list | '
      'Karla Metikoša 2b |\n| Mrs.Fogg | Pizza, lasagne, panuozzo | '
      'Steampunk cocktails | Ilica 1 |';

  Future<void> pump(
    WidgetTester tester,
    Widget child, {
    required bool desktop,
    double width = 360,
  }) async {
    PlatformUI.debugIsDesktopOverride = desktop;
    tester.view.physicalSize = const Size(1000, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(padding: navigationInset),
              child: Align(
                alignment: Alignment.topLeft,
                child: SingleChildScrollView(
                  child: SizedBox(width: width, child: child),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }

  Widget compare() =>
      UiCompare(block: fixtureBlock('compare') as UiCompareBlock);
  Widget table() => UiTable(block: fixtureBlock('table') as UiTableBlock);
  Widget markdown() =>
      const TextBubble.content(content: wideMarkdownTable, isUser: false);

  Finder horizontal(Type owner) => find.descendant(
    of: find.byType(owner),
    matching: find.byWidgetPredicate(
      (w) => w is Scrollable && w.axisDirection == AxisDirection.right,
    ),
  );
  Finder scrollbar(Type owner) =>
      find.ancestor(of: horizontal(owner), matching: find.byType(Scrollbar));
  Finder scroller(Type owner) => find.descendant(
    of: find.byType(owner),
    matching: find.byWidgetPredicate(
      (w) => w is SingleChildScrollView && w.scrollDirection == Axis.horizontal,
    ),
  );

  group('phones', () {
    for (final (name, owner, build, width) in [
      ('compare cards', UiCompare, compare, 360.0),
      ('ui tables', UiTable, table, 100.0),
      ('markdown tables', MarkdownAnswerTable, markdown, 300.0),
    ]) {
      testWidgets('draw no scrollbar over $name and still swipe', (
        tester,
      ) async {
        await pump(tester, build(), desktop: false, width: width);
        expect(scrollbar(owner), findsNothing);
        final state = tester.state<ScrollableState>(horizontal(owner));
        expect(state.position.maxScrollExtent, greaterThan(0));
        await tester.drag(horizontal(owner), const Offset(-80, 0));
        await tester.pumpAndSettle();
        expect(state.position.pixels, greaterThan(0));
      });
    }
  });

  group('desktop', () {
    for (final (name, owner, build, width) in [
      ('compare cards', UiCompare, compare, 360.0),
      ('ui tables', UiTable, table, 100.0),
      ('markdown tables', MarkdownAnswerTable, markdown, 300.0),
    ]) {
      testWidgets('keeps the bar for $name in a gutter below the content', (
        tester,
      ) async {
        await pump(tester, build(), desktop: true, width: width);
        expect(scrollbar(owner), findsOneWidget);
        expect(
          tester.widget<Scrollbar>(scrollbar(owner)).thumbVisibility,
          isTrue,
        );
        // The window inset must not lift the thumb.
        expect(
          MediaQuery.paddingOf(tester.element(scrollbar(owner))),
          EdgeInsets.zero,
        );
        expect(
          tester.widget<SingleChildScrollView>(scroller(owner)).padding,
          const EdgeInsets.only(bottom: AnswerHorizontalScroll.gutter),
        );
      });
    }

    testWidgets('compare cards end above the thumb', (tester) async {
      await pump(tester, compare(), desktop: true);
      final bar = tester.getRect(scrollbar(UiCompare));
      // Cards are top-aligned, so the tallest one sits nearest the thumb.
      final cards = find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith('compare-card-'),
      );
      final lowest = tester
          .widgetList(cards)
          .map((w) => tester.getRect(find.byWidget(w)).bottom)
          .reduce((a, b) => a > b ? a : b);
      const thumb = 8.0;
      expect(bar.bottom - lowest, greaterThanOrEqualTo(thumb));
    });

    testWidgets('content that fits keeps no bar and no gutter', (tester) async {
      await pump(tester, compare(), desktop: true, width: 900);
      expect(
        tester.widget<Scrollbar>(scrollbar(UiCompare)).thumbVisibility,
        isFalse,
      );
      expect(
        tester.widget<SingleChildScrollView>(scroller(UiCompare)).padding,
        const EdgeInsets.only(bottom: 0),
      );
    });
  });
}
