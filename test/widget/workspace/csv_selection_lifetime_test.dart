// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/workspace/presentation/widgets/csv_table_view.dart';

import '../../helpers/reduced_motion_test_app.dart';
import '../../helpers/test_app.dart';

void main() {
  setUp(initTestPreferences);
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.windows,
  ]) {
    testWidgets('$platform CSV selection stays with live rows', (tester) async {
      final desktop = platform == TargetPlatform.windows;
      PlatformUI.debugIsDesktopOverride = desktop;
      final rows = [
        ['Name', 'Count'],
        for (var index = 0; index < 300; index++)
          ['Alpha bravo $index', '$index'],
      ];
      final copies = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copies.add((call.arguments as Map)['text'] as String);
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      Future<void> pumpRows() async {
        await tester.pumpWidget(
          createReducedMotionTestApp(
            overrides: const [],
            theme: AppTheme.light.copyWith(platform: platform),
            child: Scaffold(body: CsvTableView(rows: List.of(rows))),
          ),
        );
        await tester.pumpAndSettle();
      }

      SelectableRegionState regionFor(Finder text) => tester
          .state<SelectionAreaState>(
            find.ancestor(of: text, matching: find.byType(SelectionArea)).first,
          )
          .selectableRegion;

      void copy(SelectableRegionState region) => region.contextMenuButtonItems
          .singleWhere((item) => item.type == ContextMenuButtonType.copy)
          .onPressed!
          .call();

      await pumpRows();
      final first = find.text('Alpha bravo 0');
      await tester.longPressAt(tester.getTopLeft(first) + const Offset(16, 10));
      await tester.pumpAndSettle();
      copy(regionFor(first));
      await tester.pump();
      expect(copies.last, 'Alpha');
      regionFor(first).selectAll(SelectionChangedCause.toolbar);
      await tester.pump();
      copy(regionFor(first));
      await tester.pump();
      expect(copies.last, contains('Alpha bravo 0'));
      if (desktop) expect(copies.last, contains('Alpha bravo 1'));

      regionFor(first).selectAll(SelectionChangedCause.toolbar);
      final vertical = find.descendant(
        of: find.byKey(const ValueKey('runtimeHome.csvRows')),
        matching: find.byType(Scrollable),
      );
      final position = tester.state<ScrollableState>(vertical).position;
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(first, findsNothing);
      final last = find.text('Alpha bravo 299');
      await tester.longPressAt(tester.getTopLeft(last) + const Offset(16, 10));
      await tester.pump();
      rows.removeLast();
      FocusManager.instance.primaryFocus?.unfocus();
      await pumpRows();
      expect(tester.takeException(), isNull);

      // Prevent all three framework races by keeping the lazy vertical list
      // out of mobile selection. The horizontal scroll sits outside it too.
      final scrollables = find.descendant(
        of: find.byType(CsvTableView),
        matching: find.byType(Scrollable),
      );
      for (final element in scrollables.evaluate()) {
        final verticalAxis =
            (element.widget as Scrollable).axisDirection == AxisDirection.down;
        expect(
          find.ancestor(
            of: find.byWidget(element.widget),
            matching: find.byType(SelectionArea),
          ),
          desktop && verticalAxis ? findsOneWidget : findsNothing,
          reason: 'Mobile CSV must not select across lazy rows.',
        );
      }
      if (!desktop) expect(copies.last, isNot(contains('Alpha bravo 1')));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }
}
