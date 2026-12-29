// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar_rail.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_projects_screen.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/fake_workspace_file_store.dart';
import '../projects/runtime_projects_test_support.dart';

ConversationListItem item(Conversation c) => ConversationListItem(
  localConversationId: c.id,
  kind: c.kind,
  title: c.title,
  engineLabel: '',
  activityAt: c.updatedAt,
  createdAt: c.updatedAt,
  preview: null,
  unread: false,
  archived: false,
  availability: ConversationListAvailability.available,
  origin: null,
  pendingMutation: null,
);

void main() {
  setUp(initTestPreferences);
  for (final surface in ['rail', 'desktop empty title', 'Projects notice']) {
    testWidgets('$surface excludes empty agent rows', (tester) async {
      tester.view.physicalSize = const Size(800, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final setup = createTestOverrides();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(setup.db.close);
      });
      final hidden = buildTestConversation(id: 100, title: 'Empty agent')
          .copyWith(
            kind: ConversationKind.hermesRelay,
            folderId: const Value(5),
            projectId: const Value(2),
          );
      final visible = List.generate(
        10,
        (i) => buildTestConversation(id: i + 1, title: 'Visible chat ${i + 1}'),
      );
      final rows = surface == 'rail' ? visible : <Conversation>[];
      Widget child;
      if (surface == 'rail') {
        child = SizedBox(
          width: 72,
          height: 800,
          child: ChatSidebarRail(
            selectedConversationId: null,
            onSelectConversation: (_) {},
            onNewChat: () {},
            onOpenSearch: () {},
            onOpenSettings: () {},
            onExpand: () {},
          ),
        );
      } else if (surface == 'desktop empty title') {
        child = SizedBox(
          width: 280,
          height: 800,
          child: ChatSidebar(
            selectedConversationId: null,
            filter: const SidebarAllChats(),
            onSelectConversation: (_) {},
            onNewChat: () {},
            onOpenSearch: () {},
            onOpenSettings: () {},
            onOpenSyncSettings: () {},
            onFilterChanged: (_) {},
          ),
        );
      } else {
        child = const RuntimeProjectsScreen();
      }
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...setup.overrides,
            chatEngineCatalogProvider.overrideWith(
              (_) => Stream.value(const ChatEngineCatalog(agents: [])),
            ),
            if (surface != 'Projects notice')
              ...streamOverrides(conversations: [hidden, ...rows]).where(
                (override) =>
                    override.origin != visibleConversationListViewProvider,
              ),
            if (surface == 'Projects notice')
              conversationsProvider.overrideWith((_) => Stream.value([hidden])),
            if (surface == 'Projects notice')
              ...runtimeProjectOverrides(
                store: FakeWorkspaceFileStore(),
                projects: [
                  testProject(1, 'Trip', legacyFolderId: 5),
                  testProject(2, 'Work'),
                ],
                conversations: [],
              ).where(
                (override) =>
                    override.origin != conversationsProvider &&
                    override.origin != visibleConversationListViewProvider,
              ),
            visibleConversationListViewProvider.overrideWith(
              (_) => AsyncData(rows.map(item).toList()),
            ),
          ],
          child: child,
        ),
      );
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      if (surface == 'rail') {
        expect(find.byTooltip('Empty agent'), findsNothing);
        for (var i = 1; i <= 9; i++) {
          expect(find.byTooltip('Visible chat $i'), findsOneWidget);
        }
        expect(find.byTooltip('Visible chat 10'), findsNothing);
      } else if (surface == 'desktop empty title') {
        expect(find.text('No conversations yet'), findsOneWidget);
        expect(find.text('No recent conversations'), findsNothing);
      } else {
        expect(find.text('Folders are now projects'), findsNothing);
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(setup.db.close);
      await tester.pump(const Duration(seconds: 1));
    });
  }
}
