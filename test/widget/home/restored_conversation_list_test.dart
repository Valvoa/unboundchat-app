// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_list_item_row.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_icon.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

ConversationListItem saved(
  int id, {
  bool archived = false,
  String? preview =
      'Saved preview with enough words to need ellipsis on a narrow row',
}) => ConversationListItem(
  localConversationId: id,
  kind: ConversationKind.local,
  title: 'Saved conversation $id with a long title that stays on one line',
  engineLabel: 'Hidden engine label',
  activityAt: DateTime(2026, 10, 22),
  createdAt: DateTime(2026, 10, 22),
  preview: preview,
  unread: true,
  archived: archived,
  availability: ConversationListAvailability.available,
  origin: null,
  pendingMutation: null,
);

void main() {
  for (final desktop in [false, true]) {
    testWidgets(
      'archive filter follows saved count and recovers when empty: desktop=$desktop',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = Size(desktop ? 280 : 412, 892);
        addTearDown(tester.view.reset);
        await initTestPreferences();
        final setup = createTestOverrides();
        addTearDown(setup.db.close);
        var rows = [saved(1, preview: null)];
        SidebarFilter sidebarFilter = const SidebarAllChats();
        late StateSetter rebuild;
        await tester.pumpWidget(
          createTestApp(
            overrides: [...setup.overrides, ...streamOverrides(settled: true)],
            child: StatefulBuilder(
              builder: (context, setState) {
                rebuild = setState;
                return ProviderScope(
                  overrides: [
                    visibleConversationListViewProvider.overrideWithValue(
                      AsyncData(rows),
                    ),
                  ],
                  child: Scaffold(
                    body: desktop
                        ? ChatSidebar(
                            selectedConversationId: null,
                            filter: sidebarFilter,
                            onSelectConversation: (_) {},
                            onNewChat: () {},
                            onOpenSearch: () {},
                            onOpenSettings: () {},
                            onOpenSyncSettings: () {},
                            onFilterChanged: (value) =>
                                setState(() => sidebarFilter = value),
                          )
                        : const ConversationsListScreen(),
                  ),
                );
              },
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Archived'), findsNothing);
        final compactRow = find.byType(ConversationListItemRow);
        expect(tester.getSize(compactRow).height, desktop ? 51 : 65);
        final title = tester.widget<Text>(find.text(rows.first.title));
        expect(title.maxLines, 1);
        expect(find.text('Hidden engine label'), findsNothing);
        expect(find.text(saved(1).preview!), findsNothing);
        rebuild(() => rows = [saved(1)]);
        await tester.pumpAndSettle();
        final preview = tester.widget<Text>(find.text(rows.first.preview!));
        expect(preview.maxLines, 1);
        expect(preview.overflow, TextOverflow.ellipsis);
        expect(preview.style!.fontSize, desktop ? 11.5 : 12.5);
        expect(preview.style!.height, 1.3);
        expect(
          tester.getTopLeft(find.text(rows.first.preview!)).dy -
              tester.getBottomLeft(find.text(rows.first.title)).dy,
          closeTo(2, 0.001),
        );
        expect(find.byIcon(AppIcons.moreVert), findsNothing);
        final avatarDot = find.descendant(
          of: find.byType(Stack),
          matching: find.byType(PositionedDirectional),
        );
        expect(avatarDot, findsWidgets);
        expect(find.byType(ConversationIconTile), findsOneWidget);

        rebuild(() => rows = [saved(1), saved(2, archived: true)]);
        await tester.pumpAndSettle();
        expect(find.text('Archived'), findsOneWidget);
        await tester.tap(find.text('Archived'));
        await tester.pumpAndSettle();
        expect(find.text(rows[1].title), findsOneWidget);
        expect(find.text(rows[0].title), findsNothing);

        rebuild(() => rows = [saved(1), saved(2)]);
        await tester.pumpAndSettle();
        expect(find.text('Archived'), findsNothing);
        expect(find.text(rows[0].title), findsOneWidget);
        expect(find.text(rows[1].title), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(milliseconds: 1));
        await tester.runAsync(setup.db.close);
        await tester.pump(const Duration(milliseconds: 1));
      },
    );
  }
}
