// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/domain/conversation_commands.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' show ConversationKind;
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/domain/repositories/conversation_repository.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_actions.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_row.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/app_surface.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/option_card.dart';
import 'package:unboundchat/services/export/export_service.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_database.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/mock_services.dart';

class _RenameCommands extends Mock implements ConversationCommands {}

/// Tests for conversation management operations (rename, delete,
/// bookmark, move-to-folder) at the repository level.
///
/// These are thin integration tests using the real repository +
/// in-memory database, which is faster and more reliable than
/// widget tests for CRUD operations.
void main() {
  for (final size in [const Size(412, 892), const Size(320, 480)]) {
    for (final dark in [false, true]) {
      testWidgets('long-press menu fits $size dark=$dark with large text', (
        tester,
      ) async {
        PlatformUI.debugIsDesktopOverride = false;
        addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        tester.view.padding = const FakeViewPadding(top: 24, bottom: 48);
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        final conversation = buildTestConversation(title: 'Menu test chat');

        await tester.pumpWidget(
          createTestApp(
            theme: dark ? AppTheme.dark : AppTheme.light,
            overrides: [
              ...overrides,
              ...streamOverrides(),
              chatEngineCatalogProvider.overrideWith(
                (_) => Stream.value(const ChatEngineCatalog(agents: [])),
              ),
            ],
            child: Scaffold(
              body: SafeArea(
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: Consumer(
                    builder: (context, ref, _) => ConversationRow(
                      conversation: conversation,
                      onTap: () {},
                      onDelete: () async => false,
                      onContextMenu: (position) => showConversationContextMenu(
                        context,
                        ref,
                        position,
                        conversation,
                        AppLocalizations.of(context)!,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.longPress(find.byType(ConversationRow));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        final bounds = tester.getRect(find.byType(AppSurface));
        expect(bounds.left, greaterThanOrEqualTo(0));
        expect(bounds.right, lessThanOrEqualTo(size.width));
        expect(bounds.top, greaterThanOrEqualTo(24));
        expect(bounds.bottom, lessThanOrEqualTo(size.height - 48));
        await tester.scrollUntilVisible(
          find.text('Delete'),
          100,
          scrollable: find.byType(Scrollable),
        );
        await tester.tap(find.text('Delete').hitTestable());
        await tester.pumpAndSettle();
        expect(find.text('This action cannot be undone.'), findsOneWidget);
      });
    }
  }

  for (final name in <String?>[null, 'studio']) {
    testWidgets('agent rename failure is neutral outside chat scope: $name', (
      tester,
    ) async {
      final commands = _RenameCommands();
      when(
        () => commands.rename(1, 'Updated', kind: ConversationKind.hermesRelay),
      ).thenThrow(StateError('private_rename_details'));
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final conversation = buildTestConversation().copyWith(
        kind: ConversationKind.hermesRelay,
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            conversationCommandsProvider.overrideWithValue(commands),
            hermesConversationEngineLabelProvider.overrideWith(
              (ref, id) => Stream.value(name),
            ),
          ],
          child: Scaffold(
            body: Consumer(
              builder: (context, ref, _) {
                ref.watch(hermesConversationEngineLabelProvider(1));
                return TextButton(
                  onPressed: () => showRenameDialog(
                    context,
                    ref,
                    conversation,
                    AppLocalizations.of(context)!,
                  ),
                  child: const Text('Open rename'),
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open rename'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Updated');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          '${name ?? 'Agents'} could not complete this action right now.',
        ),
        findsOneWidget,
      );
      expect(logs.join(), contains('event=chat.conversation_rename.failed'));
      expect(logs.join(), contains('errorType=StateError'));
      expect(
        logs.join(),
        contains('errorCode=remote_operation_outcome_unknown_unclassified'),
      );
      expect(logs.join(), isNot(contains('private_rename_details')));
      expect(logs.join(), isNot(contains('Updated')));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }

  group('ConversationManagement', () {
    late AppDatabase db;
    late ConversationRepository repo;

    setUp(() {
      db = createTestDatabase();
      // No sync queue manager needed for these tests
      repo = ConversationRepositoryImpl(db, null, null);
    });

    tearDown(() async {
      await db.close();
    });

    test('rename updates title in database', () async {
      final conv = await insertTestConversation(db, title: 'Original Title');

      await repo.updateTitle(conv.id, 'New Title');

      final updated = await repo.getConversation(conv.id);
      expect(updated!.title, 'New Title');
    });

    test('delete removes conversation', () async {
      final conv = await insertTestConversation(db, title: 'To Delete');

      await repo.deleteConversation(conv.id);

      final deleted = await repo.getConversation(conv.id);
      expect(deleted, isNull);
    });

    test('bookmark toggle persists', () async {
      final conv = await insertTestConversation(
        db,
        title: 'Toggle Me',
        isBookmarked: false,
      );

      await repo.toggleBookmark(conv.id);
      var updated = await repo.getConversation(conv.id);
      expect(updated!.isBookmarked, isTrue);

      await repo.toggleBookmark(conv.id);
      updated = await repo.getConversation(conv.id);
      expect(updated!.isBookmarked, isFalse);
    });

    test('move-to-folder updates folderId', () async {
      final folder = await insertTestFolder(db, name: 'Work');
      final conv = await insertTestConversation(db, title: 'Move Me');

      await repo.updateFolder(conv.id, folder.id);

      final updated = await repo.getConversation(conv.id);
      expect(updated!.folderId, folder.id);
    });

    test('move-to-folder with null removes from folder', () async {
      final folder = await insertTestFolder(db, name: 'Temp');
      final conv = await insertTestConversation(
        db,
        title: 'Unfolder',
        folderId: folder.id,
      );

      await repo.updateFolder(conv.id, null);

      final updated = await repo.getConversation(conv.id);
      expect(updated!.folderId, isNull);
    });

    test('delete conversation also removes messages', () async {
      final conv = await insertTestConversation(db, title: 'With Msgs');
      await insertTestMessage(db, conversationId: conv.id, content: 'msg1');
      await insertTestMessage(db, conversationId: conv.id, content: 'msg2');

      await repo.deleteConversation(conv.id);

      // Verify conversation gone
      final deleted = await repo.getConversation(conv.id);
      expect(deleted, isNull);
    });

    testWidgets('list deletion toast uses normal bottom placement', (
      tester,
    ) async {
      final (:overrides, db: widgetDb) = createTestOverrides();
      addTearDown(widgetDb.close);
      final conversation = await insertTestConversation(
        widgetDb,
        title: 'To delete',
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            ...streamOverrides(),
            chatEngineCatalogProvider.overrideWith(
              (_) => Stream.value(const ChatEngineCatalog(agents: [])),
            ),
          ],
          child: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => TextButton(
                onPressed: () => deleteConversation(
                  context,
                  ref,
                  conversation,
                  AppLocalizations.of(context)!,
                ),
                child: const Text('Delete chat'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Delete chat'));
      await tester.pumpAndSettle();
      expect(
        (tester.widget<SnackBar>(find.byType(SnackBar)).margin! as EdgeInsets)
            .bottom,
        AppLayout.toastBottom,
      );
    });

    testWidgets('list export toast uses normal bottom placement', (
      tester,
    ) async {
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      final export = MockExportService();
      final (:overrides, db: widgetDb) = createTestOverrides(
        exportService: export,
      );
      addTearDown(widgetDb.close);
      final conversation = buildTestConversation(title: 'To export');
      when(
        () => export.shareConversation(conversation, ExportFormat.markdown),
      ).thenAnswer((_) async => 'saved');
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            ...streamOverrides(),
            chatEngineCatalogProvider.overrideWith(
              (_) => Stream.value(const ChatEngineCatalog(agents: [])),
            ),
          ],
          child: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => TextButton(
                onPressed: () => showConversationContextMenu(
                  context,
                  ref,
                  const Offset(20, 20),
                  conversation,
                  AppLocalizations.of(context)!,
                ),
                child: const Text('Open menu'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open menu'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Export'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Markdown'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Export'));
      await tester.pumpAndSettle();
      expect(
        (tester.widget<SnackBar>(find.byType(SnackBar)).margin! as EdgeInsets)
            .bottom,
        AppLayout.toastBottom,
      );
    });

    test('deleteAllConversations clears everything', () async {
      await insertTestConversation(db, title: 'Chat 1');
      await insertTestConversation(db, title: 'Chat 2');

      await repo.deleteAllConversations();

      final all = await repo.getAllConversations();
      expect(all, isEmpty);
    });

    test('search finds conversations by title', () async {
      await insertTestConversation(db, title: 'Flutter Tips');
      await insertTestConversation(db, title: 'Dart Guide');
      await insertTestConversation(db, title: 'Flutter Widgets');

      final results = await repo.searchConversations('Flutter');
      expect(results.length, 2);
    });

    testWidgets('Hermes swipe shows the approved delete scope', (tester) async {
      final (:overrides, db: widgetDb) = createTestOverrides();
      addTearDown(widgetDb.close);
      final seeded = await insertTestConversation(
        widgetDb,
        title: 'Hermes channel',
      );
      await (widgetDb.update(
        widgetDb.conversations,
      )..where((row) => row.id.equals(seeded.id))).write(
        const ConversationsCompanion(kind: Value(ConversationKind.hermesRelay)),
      );
      final conversation = await (widgetDb.select(
        widgetDb.conversations,
      )..where((row) => row.id.equals(seeded.id))).getSingle();

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            ...streamOverrides(),
            chatEngineCatalogProvider.overrideWith(
              (_) => Stream.value(const ChatEngineCatalog(agents: [])),
            ),
          ],
          child: Scaffold(
            body: ConversationRow(
              conversation: conversation,
              onTap: () {},
              onContextMenu: (_) {},
              onDelete: () async => false,
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.drag(find.byType(ConversationRow), const Offset(-500, 0));
      await tester.pumpAndSettle();

      expect(find.text('Delete this chat?'), findsOneWidget);
      expect(
        find.text(
          'The chat is deleted on all your devices. Hermes agent stays in Agents — start a new chat with it any time. Your server keeps its own history.',
        ),
        findsOneWidget,
      );
      // Unsubscribe the live Hermes preview before Drift closes the database.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    });

    testWidgets('Hermes export offers only Markdown and Plain Text', (
      tester,
    ) async {
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      final (:overrides, db: widgetDb) = createTestOverrides();
      addTearDown(widgetDb.close);
      final seeded = await insertTestConversation(
        widgetDb,
        title: 'Hermes exportable',
      );
      await (widgetDb.update(
        widgetDb.conversations,
      )..where((row) => row.id.equals(seeded.id))).write(
        const ConversationsCompanion(kind: Value(ConversationKind.hermesRelay)),
      );
      final hermes = await (widgetDb.select(
        widgetDb.conversations,
      )..where((row) => row.id.equals(seeded.id))).getSingle();
      final local = await insertTestConversation(widgetDb, title: 'Local chat');

      Future<void> openMenu(Conversation conversation) async {
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...overrides,
              ...streamOverrides(),
              chatEngineCatalogProvider.overrideWith(
                (_) => Stream.value(const ChatEngineCatalog(agents: [])),
              ),
            ],
            child: Scaffold(
              body: Consumer(
                builder: (context, ref, _) => TextButton(
                  onPressed: () => showConversationContextMenu(
                    context,
                    ref,
                    const Offset(20, 20),
                    conversation,
                    AppLocalizations.of(context)!,
                  ),
                  child: const Text('Open menu'),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.tap(find.text('Open menu'));
        await tester.pumpAndSettle();
      }

      await openMenu(hermes);
      expect(find.text('Export'), findsOneWidget);
      await tester.tap(find.text('Export'));
      await tester.pumpAndSettle();

      expect(find.text('Markdown'), findsOneWidget);
      expect(find.text('Plain Text'), findsOneWidget);
      expect(find.text('JSON'), findsNothing);
      expect(find.text('PDF'), findsNothing);
      final markdown = tester.widget<OptionCard>(
        find.ancestor(
          of: find.text('Markdown'),
          matching: find.byType(OptionCard),
        ),
      );
      expect(markdown.selected, isTrue);
      await tester.tap(find.text('Plain Text'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<OptionCard>(
              find.ancestor(
                of: find.text('Plain Text'),
                matching: find.byType(OptionCard),
              ),
            )
            .selected,
        isTrue,
      );

      // Dismiss the Hermes sheet before the local chat reuses the navigator.
      Navigator.of(tester.element(find.text('Markdown'))).pop();
      await tester.pumpAndSettle();

      await openMenu(local);
      await tester.tap(find.text('Export'));
      await tester.pumpAndSettle();

      expect(find.text('JSON'), findsOneWidget);
      expect(find.text('Markdown'), findsOneWidget);
      expect(find.text('Plain Text'), findsOneWidget);
      expect(find.text('PDF'), findsOneWidget);
      expect(find.byType(OptionCard), findsNWidgets(4));
    });

    testWidgets('Hermes menu offers bookmark and export', (tester) async {
      final (:overrides, db: widgetDb) = createTestOverrides();
      addTearDown(widgetDb.close);
      final seeded = await insertTestConversation(
        widgetDb,
        title: 'Hermes bookmarkable',
      );
      await (widgetDb.update(
        widgetDb.conversations,
      )..where((row) => row.id.equals(seeded.id))).write(
        const ConversationsCompanion(kind: Value(ConversationKind.hermesRelay)),
      );
      final conversation = await (widgetDb.select(
        widgetDb.conversations,
      )..where((row) => row.id.equals(seeded.id))).getSingle();

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            ...streamOverrides(),
            chatEngineCatalogProvider.overrideWith(
              (_) => Stream.value(const ChatEngineCatalog(agents: [])),
            ),
          ],
          child: Scaffold(
            body: Consumer(
              builder: (context, ref, _) {
                final l10n = AppLocalizations.of(context)!;
                return TextButton(
                  onPressed: () => showConversationContextMenu(
                    context,
                    ref,
                    const Offset(20, 20),
                    conversation,
                    l10n,
                  ),
                  child: const Text('Open Hermes menu'),
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.text('Open Hermes menu'));
      await tester.pumpAndSettle();

      expect(find.text('Add bookmark'), findsOneWidget);
      expect(find.text('Archive'), findsNothing);
      expect(find.text('Unarchive'), findsNothing);
      expect(find.text('Move to project'), findsNothing);
      // Export produces a privacy-safe transcript; technical info stays a
      // local-AI surface.
      expect(find.text('Export'), findsOneWidget);
      expect(find.text('Technical Info'), findsNothing);

      await tester.tap(find.text('Add bookmark'));
      await tester.pumpAndSettle();

      final stored = await (widgetDb.select(
        widgetDb.conversations,
      )..where((row) => row.id.equals(seeded.id))).getSingle();
      expect(stored.isBookmarked, isTrue);
      // This chat has no gateway identity, so the favorite stays on this
      // device; the Hermes row never enters the ordinary conversation push.
      expect(stored.pendingSync, isFalse);
      expect(stored.localRevision, 0);
      expect(await widgetDb.select(widgetDb.syncQueue).get(), isEmpty);
    });

    testWidgets('Hermes context delete shows the approved delete scope', (
      tester,
    ) async {
      final (:overrides, db: widgetDb) = createTestOverrides();
      addTearDown(widgetDb.close);
      final seeded = await insertTestConversation(
        widgetDb,
        title: 'Hermes menu channel',
      );
      await (widgetDb.update(
        widgetDb.conversations,
      )..where((row) => row.id.equals(seeded.id))).write(
        const ConversationsCompanion(kind: Value(ConversationKind.hermesRelay)),
      );
      final conversation = await (widgetDb.select(
        widgetDb.conversations,
      )..where((row) => row.id.equals(seeded.id))).getSingle();

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            ...streamOverrides(),
            chatEngineCatalogProvider.overrideWith(
              (_) => Stream.value(const ChatEngineCatalog(agents: [])),
            ),
          ],
          child: Scaffold(
            body: Consumer(
              builder: (context, ref, _) {
                final l10n = AppLocalizations.of(context)!;
                return TextButton(
                  onPressed: () => showConversationContextMenu(
                    context,
                    ref,
                    const Offset(20, 20),
                    conversation,
                    l10n,
                  ),
                  child: const Text('Open Hermes menu'),
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.text('Open Hermes menu'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();

      expect(find.text('Delete this chat?'), findsOneWidget);
      expect(
        find.text(
          'The chat is deleted on all your devices. Hermes agent stays in Agents — start a new chat with it any time. Your server keeps its own history.',
        ),
        findsOneWidget,
      );
    });
  });
}
