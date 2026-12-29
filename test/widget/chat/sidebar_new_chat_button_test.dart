// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/open_rail_golden_harness.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final language in [
      'en',
      'de',
      'fi',
      'hu',
      'ru',
      'uk',
      'el',
      'fr',
      'pt',
      'id',
      'ms',
      'vi',
    ]) {
      // There is no application text-scale cap. Include 200% accessibility
      // coverage and Windows' largest accessibility text setting (225%).
      for (final scale in [1.0, 2.0, 2.25]) {
        testWidgets('$language ${brightness.name} ${scale}x new chat fits', (
          tester,
        ) async {
          PlatformUI.debugIsMacOSOverride = false;
          addTearDown(() => PlatformUI.debugIsMacOSOverride = null);
          final (:overrides, :db) = createTestOverrides();
          addTearDown(db.close);
          var taps = 0;

          await pumpOpenRailGolden(
            tester,
            brightness: brightness,
            formFactor: OpenRailFormFactor.desktopCompact,
            overrides: [...overrides, ...streamOverrides(settled: true)],
            home: Scaffold(
              body: Row(
                children: [
                  SizedBox(
                    width: AppLayout.sidebarDesktop,
                    child: ChatSidebar(
                      selectedConversationId: null,
                      filter: const SidebarAllChats(),
                      onSelectConversation: (_) {},
                      onNewChat: () => taps++,
                      onOpenSearch: () {},
                      onOpenSettings: () {},
                      onOpenSyncSettings: () {},
                      onFilterChanged: (_) {},
                    ),
                  ),
                ],
              ),
            ),
          );

          // Exercise the shipped private widget at its actual sidebar width,
          // including the sidebar border, without unrelated sidebar controls
          // affecting the large-text regression.
          final buttonFinder = find.byWidgetPredicate(
            (widget) =>
                widget.runtimeType.toString() == '_SidebarNewChatButton',
          );
          final button = tester.widget(buttonFinder);
          final width = tester.getSize(buttonFinder).width;
          await tester.pumpWidget(const SizedBox.shrink());
          await pumpOpenRailGolden(
            tester,
            brightness: brightness,
            formFactor: OpenRailFormFactor.desktopCompact,
            locale: Locale(language),
            textScale: scale,
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(width: width, child: button),
              ),
            ),
          );

          expect(tester.takeException(), isNull);
          final label = lookupAppLocalizations(Locale(language)).newChat;
          final text = find.text(label);
          final paragraph = tester.renderObject<RenderParagraph>(text);
          expect(paragraph.didExceedMaxLines, isFalse);
          expect(
            paragraph.getBoxesForSelection(
              TextSelection(baseOffset: 0, extentOffset: label.length),
            ),
            isNotEmpty,
          );
          final interactive = find.byWidgetPredicate(
            (widget) =>
                widget is Interactive &&
                widget.style == InteractiveStyle.newChat,
          );
          final bounds = tester.getRect(interactive);
          for (final box in paragraph.getBoxesForSelection(
            TextSelection(baseOffset: 0, extentOffset: label.length),
          )) {
            final rect = box.toRect().shift(tester.getTopLeft(text));
            expect(rect.left, greaterThanOrEqualTo(bounds.left));
            expect(rect.right, lessThanOrEqualTo(bounds.right));
            expect(rect.top, greaterThanOrEqualTo(bounds.top));
            expect(rect.bottom, lessThanOrEqualTo(bounds.bottom));
          }
          expect(bounds.height, greaterThanOrEqualTo(AppLayout.hitTarget));
          expect(bounds.width, greaterThanOrEqualTo(AppLayout.hitTarget));
          final semantics = tester.ensureSemantics();
          try {
            await tester.pump();
            final semanticsData = tester
                .getSemantics(interactive)
                .getSemanticsData();
            expect(semanticsData.label, contains(label));
            expect(semanticsData.flagsCollection.isButton, isTrue);
            expect(
              semanticsData.flagsCollection.isEnabled.toBoolOrNull(),
              isTrue,
            );
            expect(semanticsData.hasAction(SemanticsAction.tap), isTrue);
          } finally {
            semantics.dispose();
          }
          if (language == 'en' && scale == 1) {
            expect(find.text('Ctrl N'), findsOneWidget);
          }
          await tester.tap(interactive);
          await tester.pump();
          expect(taps, 1);
          expect(tester.takeException(), isNull);
        });
      }
    }
  }
}
