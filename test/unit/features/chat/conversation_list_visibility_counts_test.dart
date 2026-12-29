// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart'
    as data;
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_filter.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_filter_row.dart';
import 'package:unboundchat/features/chat/presentation/widgets/projected_conversation_row.dart';
import 'package:unboundchat/features/hermes/agent_display_name_provider.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_previews.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../helpers/test_app.dart';
import '../../../helpers/test_provider_overrides.dart';

void main() {
  test(
    'bookkeeping retains empty agents in All favorites archive and folder',
    _counts,
  );
  testWidgets(
    'Home badges match each selected visible list with empty agents',
    _homeCounts,
  );
}

Future<int> _seed(AppDatabase db, ConversationListProjection projection) async {
  final folder = await db
      .into(db.folders)
      .insert(FoldersCompanion.insert(name: 'Folder'));
  for (final archived in [false, true]) {
    for (final hasMessage in [false, true]) {
      for (final kind in ConversationKind.values) {
        final id = await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: 'Saved',
                kind: Value(kind),
                isBookmarked: Value(
                  !hasMessage || kind == ConversationKind.hermesRelay,
                ),
                folderId: Value(
                  hasMessage || kind == ConversationKind.hermesRelay
                      ? folder
                      : null,
                ),
              ),
            );
        if (hasMessage) {
          await db
              .into(db.messages)
              .insert(
                MessagesCompanion.insert(
                  conversationId: id,
                  role: MessageRole.assistant,
                  content: 'Reply',
                  status: MessageStatus.sent,
                ),
              );
        }
        if (archived) await projection.setArchived(id, archived: true);
      }
    }
  }
  return folder;
}

Future<void> _counts() async {
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  addTearDown(db.close);
  final scope = ProviderContainer(
    overrides: [
      databaseProvider.overrideWithValue(db),
      allModelsProvider.overrideWithValue(const []),
      agentDisplayNamesProvider.overrideWithValue(const {}),
      hermesConversationPreviewsProvider.overrideWith(
        (_) => Stream.value(const {}),
      ),
    ],
  );
  addTearDown(scope.dispose);
  Future<List<ConversationListItem>> filtered(
    data.ConversationListFilter filter,
  ) {
    final provider = data.filteredConversationListItemsProvider(filter);
    final subscription = scope.listen(provider, (_, _) {});
    addTearDown(subscription.close);
    return scope.read(provider.future);
  }

  final projection = ConversationListProjection(db);
  final folder = await _seed(db, projection);
  expect(await projection.watch(includeArchived: true).first, hasLength(8));
  expect(await projection.watch().first, hasLength(4));
  expect(await projection.watch(favoritesOnly: true).first, hasLength(3));
  expect(await projection.watch(archived: true).first, hasLength(4));
  expect(await projection.watch(folderId: folder).first, hasLength(3));
  final visible = [
    ...await filtered(const data.ConversationListFilter()),
    ...await filtered(const data.ConversationListFilter(archived: true)),
  ];
  final metadata = await db.select(db.conversations).get();
  final filters = [
    const AllChats(),
    const Favorites(),
    const ArchivedChats(),
    FolderFilter(folder),
  ];
  final counts = [
    visibleConversationItems(visible).length,
    const Favorites().applyItems(visible, metadata).length,
    visibleConversationItems(visible, archived: true).length,
    FolderFilter(folder).applyItems(visible, metadata).length,
  ];
  for (var i = 0; i < filters.length; i++) {
    final list = filters[i].applyItems(visible, metadata);
    expect(list, hasLength([3, 2, 3, 2][i]));
    expect(counts[i], list.length);
  }
  expect(
    await filtered(const data.ConversationListFilter(favoritesOnly: true)),
    hasLength(counts[1]),
  );
  expect(
    await filtered(const data.ConversationListFilter(archived: true)),
    hasLength(counts[2]),
  );
  expect(
    await filtered(data.ConversationListFilter(folderId: folder)),
    hasLength(counts[3]),
  );
}

Future<void> _homeCounts(WidgetTester tester) async {
  tester.view.physicalSize = const Size(412, 1100);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await initTestPreferences();
  final setup = createTestOverrides();
  addTearDown(setup.db.close);
  await _seed(setup.db, ConversationListProjection(setup.db));
  await tester.pumpWidget(
    createTestApp(
      overrides: [
        ...setup.overrides,
        agentDisplayNamesProvider.overrideWithValue(const {}),
        hermesConversationPreviewsProvider.overrideWith(
          (_) => Stream.value(const {}),
        ),
        chatEngineCatalogProvider.overrideWith(
          (_) => Stream.value(const ChatEngineCatalog(agents: [])),
        ),
      ],
      child: const ConversationsListScreen(),
    ),
  );
  final scope = ProviderScope.containerOf(
    tester.element(find.byType(ConversationsListScreen)),
  );
  scope
      .read(localDataIdentityProvider.notifier)
      .setForTesting(LocalDataIdentity.authenticated('count-owner'));
  for (var i = 0; i < 20; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
  final l10n = AppLocalizations.of(
    tester.element(find.byType(ConversationsListScreen)),
  )!;
  final selectors = [
    find.widgetWithText(FilterRow, l10n.allChats),
    find.widgetWithText(FilterRow, l10n.favorites),
    find.widgetWithText(FilterRow, l10n.conversationListArchived),
    find.byType(FolderFilterRow),
  ];
  const expected = [3, 2, 3, 2];
  for (var i = 0; i < 3; i++) {
    expect(tester.widget<FilterRow>(selectors[i]).count, expected[i]);
  }
  // Folder badge eligibility has its own regression in
  // folder_badge_visibility_test.dart; selection still checks the folder rows.
  for (var i = 0; i < selectors.length; i++) {
    await tester.ensureVisible(selectors[i]);
    await tester.tap(selectors[i]);
    for (var frame = 0; frame < 10; frame++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(ProjectedConversationRow), findsNWidgets(expected[i]));
  }
  expect(tester.takeException(), isNull);
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(milliseconds: 1));
  await tester.runAsync(setup.db.close);
  await tester.pump(const Duration(milliseconds: 1));
}
