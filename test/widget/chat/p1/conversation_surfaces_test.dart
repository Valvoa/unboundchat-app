// SPDX-License-Identifier: MIT
import 'package:drift/native.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_picker_agents.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_list_item_row.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_icon.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_row.dart';
import 'package:unboundchat/features/chat/presentation/widgets/projected_conversation_row.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';

import '../../../helpers/conversation_list_port.dart';
import '../../../helpers/test_app.dart';
import '../../../helpers/test_provider_overrides.dart';

export '../../../helpers/conversation_list_port.dart' show item, ListPort;

Widget listHarness() => Consumer(
  builder: (context, ref, _) => Scaffold(
    body: ListView(
      children: [
        for (final row in visibleConversationItems(
          ref.watch(conversationListViewProvider).value ?? [],
        ))
          ProjectedConversationRow(
            item: row,
            now: DateTime(2026, 10, 20),
            onTap: () {},
          ),
      ],
    ),
  ),
);

Future<void> frames(WidgetTester tester) async {
  for (var i = 0; i < 15; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

late AppDatabase _deleteInfoDb;
Widget createSurfaceTestApp({
  Locale locale = const Locale('en'),
  ThemeData? theme,
  required List<Override> overrides,
  required Widget child,
}) => createTestApp(
  locale: locale,
  theme: theme,
  overrides: [
    for (final fallback in [
      databaseProvider.overrideWithValue(_deleteInfoDb),
      chatEngineCatalogProvider.overrideWith(
        (_) => Stream.value(const ChatEngineCatalog(agents: [])),
      ),
    ])
      if (!overrides.any((o) => o.origin == fallback.origin)) fallback,
    ...overrides,
  ],
  child: child,
);

void main() {
  setUp(() {
    _deleteInfoDb = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(_deleteInfoDb.close);
  });
  testWidgets(
    'confirmed agent deletion reports success after its row unmounts',
    (tester) async {
      final port = ListPort()
        ..deleting = Completer<ConversationMutationOutcome>();
      await tester.pumpWidget(
        createSurfaceTestApp(
          overrides: [conversationListPortProvider.overrideWithValue(port)],
          child: listHarness(),
        ),
      );
      await frames(tester);
      await tester.longPress(find.text('Saved chat 1'));
      await frames(tester);
      await tester.tap(find.text('Delete'));
      await frames(tester);
      await tester.tap(find.widgetWithText(AppDialogButton, 'Delete'));
      await frames(tester);
      port.rows = [item(2)];
      port.updates.add(port.rows);
      await frames(tester);
      expect(find.text('Saved chat 1'), findsNothing);
      port.deleting!.complete(ConversationMutationOutcome.confirmed);
      await frames(tester);
      expect(
        find.text(AppLocalizationsEn().agentChatDeleted('My server 1')),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await frames(tester);
      await port.updates.close();
    },
  );

  testWidgets('project Hermes row keeps its stored icon', (tester) async {
    await initTestPreferences();
    final setup = createTestOverrides();
    final id = await setup.db
        .into(setup.db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: 'Saved Hermes chat',
            kind: const Value(ConversationKind.hermesRelay),
            emoji: const Value('phosphor:image@amber'),
          ),
        );
    final conversation = await (setup.db.select(
      setup.db.conversations,
    )..where((row) => row.id.equals(id))).getSingle();
    await tester.pumpWidget(
      createSurfaceTestApp(
        overrides: [...setup.overrides, ...streamOverrides()],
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
    await frames(tester);
    expect(
      tester
          .widget<ConversationIconTile>(find.byType(ConversationIconTile))
          .raw,
      'phosphor:image@amber',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await frames(tester);
    await setup.db.close();
  });

  testWidgets('row label owns tap, long press and swipe semantics', (
    tester,
  ) async {
    var taps = 0;
    var menus = 0;
    var bookmarks = 0;
    var deletes = 0;
    await tester.pumpWidget(
      createSurfaceTestApp(
        overrides: const [],
        child: Scaffold(
          body: ConversationListItemRow(
            item: item(1),
            now: DateTime(2026, 10, 20),
            selected: true,
            onTap: () => taps++,
            onActions: () => menus++,
            onBookmark: () async {
              bookmarks++;
            },
            onDelete: () async {
              deletes++;
            },
          ),
        ),
      ),
    );
    await frames(tester);
    final root = tester.getSemantics(find.byType(ConversationListItemRow));
    final owner = root.owner!;
    final nodes = <SemanticsNode>[];
    void collect(SemanticsNode node) {
      nodes.add(node);
      node.visitChildren((child) {
        collect(child);
        return true;
      });
    }

    collect(root);
    final row = nodes.singleWhere(
      (node) => node.getSemanticsData().hasAction(SemanticsAction.longPress),
    );
    final data = row.getSemanticsData();
    expect(data.label, contains('Saved chat 1'));
    expect(data.label, contains(AppLocalizationsEn().hermesUnreadDivider));
    expect(find.text('My server 1'), findsNothing);
    expect(
      nodes.map((node) => node.label).join('\n'),
      isNot(contains('Saved private words')),
    );
    expect(data.flagsCollection.isSelected, Tristate.isTrue);
    expect(data.flagsCollection.isButton, isTrue);
    expect(data.flagsCollection.isEnabled, Tristate.isTrue);
    expect(data.hasAction(SemanticsAction.tap), isTrue);
    final actions = {
      for (final id in data.customSemanticsActionIds!)
        CustomSemanticsAction.getAction(id)!.label: id,
    };
    expect(
      actions.keys,
      unorderedEquals(['Delete', AppLocalizationsEn().addBookmark]),
    );
    owner.performAction(row.id, SemanticsAction.tap);
    owner.performAction(row.id, SemanticsAction.longPress);
    for (final id in actions.values) {
      owner.performAction(row.id, SemanticsAction.customAction, id);
    }
    await frames(tester);
    expect([taps, menus, bookmarks, deletes], [1, 1, 1, 1]);
    expect(find.byIcon(Icons.more_vert), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final pending in ConversationListPendingMutation.values) {
    testWidgets('pending $pending keeps status and disables mutation actions', (
      tester,
    ) async {
      await tester.pumpWidget(
        createSurfaceTestApp(
          overrides: const [],
          child: Scaffold(
            body: ConversationListItemRow(
              item: item(1, pending: pending),
              now: DateTime(2026, 10, 20),
              onTap: () {},
              onActions: () => fail('Pending actions must stay disabled'),
              onBookmark: () async =>
                  fail('Pending bookmark must stay disabled'),
              onDelete: () async => fail('Pending delete must stay disabled'),
            ),
          ),
        ),
      );
      await frames(tester);
      final label = pending == ConversationListPendingMutation.delete
          ? AppLocalizationsEn().conversationListDeleting
          : AppLocalizationsEn().conversationListRenaming;
      final row = tester.getSemantics(
        find
            .byWidgetPredicate(
              (widget) =>
                  widget is Semantics &&
                  (widget.properties.label?.startsWith('Saved chat 1') ??
                      false),
            )
            .first,
      );
      final data = row.getSemanticsData();
      expect(data.label, contains(label));
      expect(data.flagsCollection.isSelected, Tristate.isFalse);
      expect(data.hasAction(SemanticsAction.tap), isTrue);
      expect(data.hasAction(SemanticsAction.longPress), isFalse);
      expect(data.customSemanticsActionIds, isEmpty);
      final liveStatus = find.byWidgetPredicate(
        (widget) => widget is Semantics && widget.properties.liveRegion == true,
      );
      expect(liveStatus, findsOneWidget);
      expect(tester.getSemantics(liveStatus).label, contains(label));
      expect(find.text(label), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final action in ['Rename', 'Delete']) {
    testWidgets('open $action dialog retires after same-account data reload', (
      tester,
    ) async {
      final port = ListPort()
        ..deleting = (Completer<ConversationMutationOutcome>()
          ..complete(ConversationMutationOutcome.confirmed));
      await tester.pumpWidget(
        createSurfaceTestApp(
          overrides: [conversationListPortProvider.overrideWithValue(port)],
          child: listHarness(),
        ),
      );
      await frames(tester);
      final scope = ProviderScope.containerOf(
        tester.element(find.byType(Scaffold)),
      );
      final barrier = scope.read(localDataWorkAdmissionBarrierProvider);
      final identity = scope.read(localDataIdentityProvider);
      await tester.longPress(find.text('Saved chat 1'));
      await frames(tester);
      await tester.tap(find.text(action));
      await frames(tester);
      if (action == 'Rename') {
        await tester.enterText(find.byType(TextFormField), 'New title');
      }
      await barrier.closeAndWait();
      barrier.open(identity);
      await tester.tap(
        find.widgetWithText(
          AppDialogButton,
          action == 'Rename' ? 'Save' : 'Delete',
        ),
      );
      await frames(tester);
      expect(port.renameCalls, 0);
      expect(port.deleteCalls, 0);
      await tester.pumpWidget(const SizedBox());
      await frames(tester);
      await port.updates.close();
    });
  }

  testWidgets(
    'Hermes delete says its scope, blocks sends, rejection restores row',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final port = ListPort()
        ..deleting = Completer<ConversationMutationOutcome>();
      await tester.pumpWidget(
        createSurfaceTestApp(
          overrides: [conversationListPortProvider.overrideWithValue(port)],
          child: listHarness(),
        ),
      );
      await frames(tester);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(Scaffold)),
      );
      await tester.longPress(find.text('Saved chat 1'));
      await frames(tester);
      await tester.tap(find.text('Delete'));
      await frames(tester);
      expect(
        find.text(
          AppLocalizationsEn().agentDeleteChatKeepsAgent("My server 1"),
        ),
        findsOneWidget,
      );
      await tester.tap(find.widgetWithText(AppDialogButton, 'Delete'));
      await frames(tester);
      expect(find.bySemanticsLabel(RegExp('Deleting…')), findsWidgets);
      expect(find.text('Deleting…'), findsNothing);
      expect(container.read(conversationListSendBlockedProvider(1)), true);
      expect(find.text('Saved chat 1'), findsOneWidget);
      port.deleting!.complete(ConversationMutationOutcome.rejected);
      await frames(tester);
      expect(
        find.text(AppLocalizationsEn().failedToDeleteConversations),
        findsNothing,
      );
      expect(
        find.text(
          AppLocalizationsEn().failedToSave(AppLocalizationsEn().unknownError),
        ),
        findsOneWidget,
      );
      expect(logs.join(), contains('chat.conversation_delete.failed'));
      expect(
        logs.join(),
        contains('errorCode=hermes_delete_remote_unavailable'),
      );
      expect(find.text('Deleting…'), findsNothing);
      expect(container.read(conversationListSendBlockedProvider(1)), false);
      expect(find.text('Saved chat 1'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await port.updates.close();
    },
  );

  for (final pending in ConversationListPendingMutation.values) {
    testWidgets('saved pending ${pending.name} still permits local delete', (
      tester,
    ) async {
      final port = ListPort()
        ..rows = [item(1, pending: pending)]
        ..deleting = Completer<ConversationMutationOutcome>();
      await tester.pumpWidget(
        createSurfaceTestApp(
          overrides: [conversationListPortProvider.overrideWithValue(port)],
          child: listHarness(),
        ),
      );
      await frames(tester);
      await tester.longPress(find.text('Saved chat 1'));
      await frames(tester);
      expect(find.text('Delete'), findsOneWidget);
      expect(find.text('Rename'), findsNothing);
      await tester.tap(find.text('Delete'));
      await frames(tester);
      await tester.tap(find.widgetWithText(AppDialogButton, 'Delete'));
      await frames(tester);
      expect(port.deleteCalls, 1);
      port.deleting!.complete(ConversationMutationOutcome.confirmed);
      port.rows = [];
      port.updates.add([]);
      await frames(tester);
      expect(find.text('Saved chat 1'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await port.updates.close();
    });
  }

  for (final failure in ['throw', 'timeout', 'unavailable']) {
    testWidgets('delete $failure reports a precise message and event', (
      tester,
    ) async {
      final port = ListPort()
        ..deleting = Completer<ConversationMutationOutcome>();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await tester.pumpWidget(
        createSurfaceTestApp(
          overrides: [
            conversationListPortProvider.overrideWithValue(
              failure == 'unavailable' ? null : port,
            ),
          ],
          child: Scaffold(
            body: ProjectedConversationRow(
              item: item(1),
              now: DateTime(2026, 10, 20),
              onTap: () {},
            ),
          ),
        ),
      );
      await frames(tester);
      await tester.longPress(find.text('Saved chat 1'));
      await frames(tester);
      await tester.tap(find.text('Delete'));
      await frames(tester);
      await tester.tap(find.widgetWithText(AppDialogButton, 'Delete'));
      await frames(tester);
      if (failure != 'unavailable') {
        port.deleting!.completeError(
          failure == 'timeout'
              ? TimeoutException('private-canary')
              : StateError('private-canary'),
        );
        await frames(tester);
      }
      final l10n = AppLocalizationsEn();
      expect(
        find.text(
          failure == 'throw'
              ? l10n.failedToDeleteConversations
              : failure == 'timeout'
              ? l10n.conversationListNotConfirmed
              : l10n.enginePickerUnavailable,
        ),
        findsOneWidget,
      );
      expect(find.text(l10n.failedToSave(l10n.unknownError)), findsNothing);
      expect(
        logs.join(),
        contains(
          failure == 'timeout'
              ? 'performance.bounded_operation.timed_out'
              : 'chat.conversation_delete.failed',
        ),
      );
      expect(logs.join(), contains('errorCode='));
      if (failure == 'timeout') {
        expect(
          logs.join(),
          contains('errorCode=remote_operation_outcome_unknown_unclassified'),
        );
      }
      if (failure == 'throw') {
        final container = ProviderScope.containerOf(
          tester.element(find.byType(Scaffold)),
        );
        expect(container.read(conversationListSendBlockedProvider(1)), isFalse);
      }
      expect(logs.join(), isNot(contains('private-canary')));
      await tester.pumpWidget(const SizedBox.shrink());
      await port.updates.close();
    });
  }

  for (final archived in [false, true]) {
    testWidgets(
      'Hermes row menu has no Archive or Unarchive archived=$archived',
      (tester) async {
        final port = ListPort();
        await tester.pumpWidget(
          createSurfaceTestApp(
            overrides: [conversationListPortProvider.overrideWithValue(port)],
            child: Scaffold(
              body: ProjectedConversationRow(
                item: item(1, archived: archived),
                now: DateTime(2026, 10, 20),
                onTap: () {},
              ),
            ),
          ),
        );
        await frames(tester);
        await tester.longPress(find.text('Saved chat 1'));
        await frames(tester);
        expect(find.text('Archive'), findsNothing);
        expect(find.text('Unarchive'), findsNothing);
        expect(find.text('Delete'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await port.updates.close();
      },
    );
  }

  testWidgets('native archive menu hides from main and retains archived data', (
    tester,
  ) async {
    final port = ListPort();
    await tester.pumpWidget(
      createSurfaceTestApp(
        overrides: [conversationListPortProvider.overrideWithValue(port)],
        child: listHarness(),
      ),
    );
    await frames(tester);
    await tester.longPress(find.text('Saved chat 2'));
    await frames(tester);
    await tester.tap(find.text('Archive'));
    await frames(tester);
    expect(find.text('Saved chat 2'), findsNothing);
    expect(
      visibleConversationItems(
        port.rows,
        archived: true,
      ).single.localConversationId,
      2,
    );
    await tester.pumpWidget(
      createSurfaceTestApp(
        overrides: [conversationListPortProvider.overrideWithValue(port)],
        child: Scaffold(
          body: ProjectedConversationRow(
            item: port.rows.last,
            now: DateTime(2026, 10, 20),
            onTap: () {},
          ),
        ),
      ),
    );
    await frames(tester);
    expect(find.text('Saved chat 2'), findsOneWidget);
    await tester.longPress(find.text('Saved chat 2'));
    await frames(tester);
    expect(find.text('Unarchive'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await port.updates.close();
  });

  testWidgets(
    'local search finds saved text of both engines, labels archived hits',
    (tester) async {
      await initTestPreferences();
      final setup = createTestOverrides();
      for (var id = 1; id <= 2; id++) {
        await setup.db
            .into(setup.db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: 'Saved chat $id',
                emoji: const Value('phosphor:image@amber'),
                kind: Value(
                  id == 1
                      ? ConversationKind.hermesRelay
                      : ConversationKind.local,
                ),
              ),
            );
        await setup.db
            .into(setup.db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: id,
                content: 'Private needle $id',
                role: MessageRole.assistant,
                status: MessageStatus.sent,
              ),
            );
      }
      await tester.pumpWidget(
        createSurfaceTestApp(
          overrides: [
            ...setup.overrides,
            visibleConversationListViewProvider.overrideWithValue(
              AsyncData([item(1, archived: true), item(2)]),
            ),
          ],
          child: const SearchScreen(),
        ),
      );
      await frames(tester);
      await tester.enterText(find.byType(TextField), 'needle');
      await frames(tester);
      expect(find.text('Saved chat 1'), findsOneWidget);
      expect(find.text('Saved chat 2'), findsOneWidget);
      expect(find.text('Archived'), findsOneWidget);
      expect(
        tester
            .widgetList<ConversationIconTile>(find.byType(ConversationIconTile))
            .map((tile) => tile.raw),
        everyElement('phosphor:image@amber'),
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await frames(tester);
      await setup.db.close();
    },
  );

  testWidgets('Hermes filter keeps offline agents visible and disabled', (
    tester,
  ) async {
    await tester.pumpWidget(
      createSurfaceTestApp(
        overrides: [
          chatEngineCatalogProvider.overrideWith(
            (ref) => Stream.value(
              const ChatEngineCatalog(
                agents: [
                  ChatAgentEngine(
                    engine: HermesEngine(gatewayId: 'home'),
                    label: 'My server',
                    availability: ConversationListAvailability.unavailable,
                    canCreateDraft: false,
                  ),
                ],
              ),
            ),
          ),
        ],
        child: Scaffold(
          body: ModelPickerAgents(searchQuery: '', onSelected: (_) {}),
        ),
      ),
    );
    await frames(tester);
    final target = tester.widget<Widget>(
      find.byKey(const ValueKey('engine-agent-home')),
    );
    expect(target, isNotNull);
    expect(find.text('Hermes · Offline'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final size in [
    const Size(320, 720),
    const Size(280, 800),
    const Size(1100, 800),
  ]) {
    for (final dark in [false, true]) {
      testWidgets('list and picker fit $size dark=$dark at 2x text in RTL', (
        tester,
      ) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        tester.platformDispatcher.textScaleFactorTestValue = 2;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await tester.pumpWidget(
          createSurfaceTestApp(
            overrides: [
              chatEngineCatalogProvider.overrideWith(
                (ref) => Stream.value(const ChatEngineCatalog(agents: [])),
              ),
            ],
            locale: const Locale('ar'),
            theme: dark ? AppTheme.dark : AppTheme.light,
            child: Scaffold(
              body: MediaQuery(
                data: MediaQueryData(
                  size: size,
                  textScaler: const TextScaler.linear(2),
                  disableAnimations: true,
                ),
                child: ListView(
                  children: [
                    ConversationListItemRow(
                      item: item(1),
                      now: DateTime(2026, 10, 20),
                      onTap: () {},
                      onActions: () {},
                      onBookmark: () async {},
                      onDelete: () async {},
                    ),
                    SizedBox(
                      height: 240,
                      child: ModelPickerAgents(
                        searchQuery: '',
                        onSelected: (_) {},
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await frames(tester);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  }
}
