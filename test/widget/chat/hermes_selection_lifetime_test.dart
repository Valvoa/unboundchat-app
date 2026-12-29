// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart' show Message;
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';

import '../../helpers/reduced_motion_test_app.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  setUp(initTestPreferences);
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.windows,
  ]) {
    testWidgets('$platform selection survives scrolling and row removal', (
      tester,
    ) async {
      final desktop = platform == TargetPlatform.windows;
      PlatformUI.debugIsDesktopOverride = desktop;
      final controller = HermesMessageHistoryController();
      addTearDown(controller.dispose);
      final messages = List<Message>.generate(
        80,
        (index) => buildTestMessage(
          id: index + 1,
          role: MessageRole.assistant,
          content: 'Alpha bravo charlie delta ${index + 1}',
          createdAt: DateTime(2026, 10, 14, 10, index),
        ),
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

      Future<void> pumpHistory() async {
        await tester.pumpWidget(
          createReducedMotionTestApp(
            overrides: const [],
            theme: AppTheme.light.copyWith(platform: platform),
            child: Scaffold(
              body: HermesMessageHistory(
                messages: List.of(messages),
                controller: controller,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      SelectableRegionState regionFor(Finder text) => tester
          .state<SelectionAreaState>(
            find.ancestor(of: text, matching: find.byType(SelectionArea)).first,
          )
          .selectableRegion;

      await pumpHistory();
      final newest = find.text('Alpha bravo charlie delta 80');
      await tester.longPressAt(
        tester.getTopLeft(newest) + const Offset(16, 10),
      );
      await tester.pumpAndSettle();
      regionFor(newest).contextMenuButtonItems
          .singleWhere((item) => item.type == ContextMenuButtonType.copy)
          .onPressed!
          .call();
      await tester.pump();
      expect(copies.last, 'Alpha');
      regionFor(newest).selectAll(SelectionChangedCause.toolbar);
      await tester.pump();
      regionFor(newest).contextMenuButtonItems
          .singleWhere((item) => item.type == ContextMenuButtonType.copy)
          .onPressed!
          .call();
      await tester.pump();
      expect(copies.last, contains('Alpha bravo charlie delta 80'));

      // Long-press dispatch, post-frame sorting, and focus-loss clear are the
      // three paths in the Android reports. Exercise each while rows churn.
      regionFor(newest).selectAll(SelectionChangedCause.toolbar);
      controller.scrollToMessage(
        messageIndex: 0,
        messageCount: messages.length,
        duration: Duration.zero,
      );
      await tester.pumpAndSettle();
      expect(newest, findsNothing);
      final oldest = find.text('Alpha bravo charlie delta 1');
      await tester.longPressAt(
        tester.getTopLeft(oldest) + const Offset(16, 10),
      );
      await tester.pump();
      messages.removeAt(0);
      FocusManager.instance.primaryFocus?.unfocus();
      await pumpHistory();
      expect(tester.takeException(), isNull);

      final scrollables = find.descendant(
        of: find.byType(HermesMessageHistory),
        matching: find.byType(Scrollable),
      );
      expect(scrollables, findsWidgets);
      for (final element in scrollables.evaluate()) {
        expect(
          find.ancestor(
            of: find.byWidget(element.widget),
            matching: find.byType(SelectionArea),
          ),
          desktop ? findsOneWidget : findsNothing,
          reason:
              'Mobile history must not register lazy scrollable children '
              'with a shared selection region.',
        );
      }
      if (!desktop) {
        expect(copies.last, 'Alpha bravo charlie delta 80');
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }
}
