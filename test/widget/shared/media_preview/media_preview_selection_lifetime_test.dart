// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_text.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_text_body.dart';

import '../../../helpers/reduced_motion_test_app.dart';
import '../../../helpers/test_app.dart';

void main() {
  setUp(initTestPreferences);
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.windows,
  ]) {
    for (final wrap in [false, true]) {
      testWidgets('$platform wrap=$wrap keeps selection inside live rows', (
        tester,
      ) async {
        final desktop = platform == TargetPlatform.windows;
        PlatformUI.debugIsDesktopOverride = desktop;
        final rows = List.generate(
          300,
          (index) => 'Alpha bravo charlie row $index ${'x' * 80}',
        );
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
              child: Scaffold(
                body: MediaPreviewTextBody(
                  document: MediaPreviewTextDocument(
                    rows: List.of(rows),
                    prettyPrinted: false,
                  ),
                  wrap: wrap,
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
        }

        SelectableRegionState regionFor(Finder text) => tester
            .state<SelectionAreaState>(
              find
                  .ancestor(of: text, matching: find.byType(SelectionArea))
                  .first,
            )
            .selectableRegion;

        void copy(SelectableRegionState region) => region.contextMenuButtonItems
            .singleWhere((item) => item.type == ContextMenuButtonType.copy)
            .onPressed!
            .call();

        await pumpRows();
        final first = find.text(rows.first);
        await tester.longPressAt(
          tester.getTopLeft(first) + const Offset(16, 10),
        );
        await tester.pumpAndSettle();
        copy(regionFor(first));
        await tester.pump();
        expect(copies.last, 'Alpha');
        regionFor(first).selectAll(SelectionChangedCause.toolbar);
        await tester.pump();
        copy(regionFor(first));
        await tester.pump();
        expect(copies.last, contains(rows.first));
        if (desktop) expect(copies.last, contains(rows[1]));

        regionFor(first).selectAll(SelectionChangedCause.toolbar);
        final vertical = find.descendant(
          of: find.byKey(const ValueKey('media-preview-text-rows')),
          matching: find.byType(Scrollable),
        );
        final position = tester.state<ScrollableState>(vertical).position;
        position.jumpTo(position.maxScrollExtent);
        await tester.pumpAndSettle();
        expect(first, findsNothing);
        final last = find.text(rows.last);
        await tester.longPressAt(
          tester.getTopLeft(last) + const Offset(16, 10),
        );
        await tester.pump();
        rows.removeLast();
        FocusManager.instance.primaryFocus?.unfocus();
        await pumpRows();
        expect(tester.takeException(), isNull);

        // These reports depend on release timing. Pin the safe boundary even
        // when the framework race does not throw under the widget tester.
        final scrollables = find.descendant(
          of: find.byType(MediaPreviewTextBody),
          matching: find.byType(Scrollable),
        );
        for (final element in scrollables.evaluate()) {
          expect(
            find.ancestor(
              of: find.byWidget(element.widget),
              matching: find.byType(SelectionArea),
            ),
            desktop ? findsOneWidget : findsNothing,
            reason: 'Mobile text preview must not select across lazy rows.',
          );
        }
        if (!desktop) expect(copies.last, rows.first);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      });
    }
  }
}
