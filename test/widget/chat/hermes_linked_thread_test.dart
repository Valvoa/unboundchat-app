// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';

import 'package:flutter/material.dart';
import 'package:drift/drift.dart' show Value;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import '../../helpers/test_data_builders.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_thread_parent_link.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../helpers/test_app.dart';
import 'helpers/hermes_rich_interaction_fixture.dart';
import 'helpers/hermes_rich_message_fixture.dart';

Widget _app(HermesThreadParentLink link) => createTestApp(
  overrides: const [],
  child: Scaffold(
    body: Center(child: SizedBox(width: 280, child: link)),
  ),
);

HermesCachedManagementTopology _linkedTopology({
  required int childConversationId,
  required int? parentConversationId,
  HermesManagementGatewayAvailability gatewayAvailability =
      HermesManagementGatewayAvailability.available,
  int? parentRowConversationId,
}) => HermesCachedManagementTopology([
  HermesCachedManagementGateway(
    gatewayId: 'rich-gateway',
    availability: gatewayAvailability,
    recoveryBlocked: false,
    channels: [
      HermesCachedManagementChannel(
        gatewayId: 'rich-gateway',
        channelId: 'parent-channel',
        displayName: 'Parent channel',
        availability: HermesManagementChannelAvailability.available,
        localConversationId: parentRowConversationId ?? parentConversationId,
        parent: const HermesCachedManagementParent.root(),
      ),
      HermesCachedManagementChannel(
        gatewayId: 'rich-gateway',
        channelId: 'rich-channel',
        displayName: 'Child channel',
        availability: HermesManagementChannelAvailability.available,
        localConversationId: childConversationId,
        parent: HermesCachedManagementParent.child(
          remoteChannelId: 'parent-channel',
          localConversationId: parentConversationId,
        ),
      ),
    ],
  ),
]);

Future<GoRouter> _pumpLinkedRoute({
  required WidgetTester tester,
  required HermesRichTestFixture fixture,
  required ControlledHermesRepository repository,
  required Stream<HermesCachedManagementTopology> topology,
  int? conversationId,
  double textScale = 1,
  EdgeInsets viewInsets = EdgeInsets.zero,
}) async {
  final scope = hermesChatScope(repository, repository, fixture.transientStore);
  final router = GoRouter(
    initialLocation: '/child',
    routes: [
      GoRoute(
        path: '/child',
        builder: (_, _) => AppCanvas(
          child: ChatScreen(
            conversationId: conversationId ?? fixture.conversation.id,
          ),
        ),
      ),
      GoRoute(
        path: '/chat/:cid',
        builder: (_, state) =>
            Scaffold(body: Text('navigated-${state.pathParameters['cid']}')),
      ),
    ],
  );
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        ...hermesRichOverrides(
          fixture,
          repository,
          repository,
          chatScope: scope,
        ),
        hermesCachedManagementTopologyProvider.overrideWith((_) => topology),
      ],
      child: MaterialApp.router(
        routerConfig: router,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: AppTheme.light,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            viewInsets: viewInsets,
          ),
          child: child!,
        ),
      ),
    ),
  );
  await pumpHermesFrames(tester);
  return router;
}

Future<void> _disposeLinkedRoute(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 1));
}

void main() {
  setUpAll(initTestPreferences);
  for (final parentTitle in ['Saved parent', '']) {
    testWidgets('descriptor thread renders saved parent title "$parentTitle"', (
      tester,
    ) async {
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      final fixture = await HermesRichTestFixture.create();
      addTearDown(fixture.dispose);
      final repository = ControlledHermesRepository(fixture.repository);
      addTearDown(repository.dispose);
      final parent = await fixture.repository.bindChannel(
        gatewayId: 'rich-gateway',
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        channelId: 'parent-channel',
        displayName: 'Parent',
      );
      await insertTestMessage(
        fixture.db,
        conversationId: parent.conversationId,
      );
      await fixture.db.customStatement(
        'UPDATE hermes_gateway_accounts SET device_generation=?',
        ['generation'],
      );
      fixture.repository.setConversationAdmission(
        'rich-gateway',
        const HermesConversationGatewayAdmission(
          deviceGeneration: 'generation',
          capabilityRevision: 1,
          rootChannelIds: ['parent-channel'],
        ),
      );
      await fixture.repository.applyConversationSnapshot(
        HermesConversationSnapshot(
          gatewayId: 'rich-gateway',
          deviceGeneration: 'generation',
          capabilityRevision: 1,
          topologyRevision: 1,
          conversations: [
            for (final remote in ['parent-channel', 'descriptor-thread'])
              HermesConversationSnapshotEntry(
                address: HermesConversationAddress(
                  gatewayId: 'rich-gateway',
                  rootChannelId: 'parent-channel',
                  remoteConversationId: remote,
                ),
                threadId: remote == 'parent-channel' ? null : remote,
                legacyChannelId: remote == 'parent-channel' ? remote : null,
                parentConversationId: remote == 'descriptor-thread'
                    ? 'parent-channel'
                    : null,
                title: remote == 'descriptor-thread' ? 'Child' : parentTitle,
                origin: HermesConversationOrigin.agentThread,
                jobId: null,
                deleted: false,
                createdAt: DateTime.utc(2026),
                updatedAt: DateTime.utc(2026),
                revision: 1,
              ),
          ],
        ),
      );
      final child = await (fixture.db.select(
        fixture.db.hermesChannelBindings,
      )..where((t) => t.channelId.equals('descriptor-thread'))).getSingle();
      final router = await _pumpLinkedRoute(
        tester: tester,
        fixture: fixture,
        conversationId: child.conversationId,
        repository: repository,
        topology: fixture.repository.watchManagementTopology(),
      );
      addTearDown(router.dispose);
      addTearDown(() => _disposeLinkedRoute(tester));
      expect(find.byType(HermesThreadParentLink), findsOneWidget);
      expect(
        find.text('Parent: ${parentTitle.isEmpty ? 'Untitled' : parentTitle}'),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('hermes-parent-link')));
      await pumpHermesFrames(tester);
      expect(find.text('navigated-${parent.conversationId}'), findsOneWidget);
      await _disposeLinkedRoute(tester);
    });
  }

  testWidgets('saved parent uses its real wrapping title and a 44px target', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    var opens = 0;
    const title =
        'A very long saved parent title that remains readable on a narrow phone';
    await tester.pumpWidget(
      _app(HermesThreadParentLink(title: title, onOpen: () => opens++)),
    );

    expect(find.text('Parent: $title'), findsOneWidget);
    expect(
      tester.getSize(find.byKey(const ValueKey('hermes-parent-link'))).height,
      greaterThanOrEqualTo(44),
    );
    final semanticNode = tester.getSemantics(
      find.byKey(const ValueKey('hermes-parent-link')),
    );
    expect(
      semanticNode.getSemanticsData().hasAction(SemanticsAction.tap),
      isTrue,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(opens, 1);
    await tester.tap(find.byKey(const ValueKey('hermes-parent-link')));
    await tester.pump();
    expect(opens, 2);
    semanticNode.owner!.performAction(semanticNode.id, SemanticsAction.tap);
    await tester.pump();
    expect(opens, 3);
    semantics.dispose();
  });

  testWidgets('empty saved parent is a readable plain title', (tester) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      _app(const HermesThreadParentLink(title: 'Saved parent')),
    );
    expect(find.text('Parent: Saved parent'), findsOneWidget);
    final node = tester
        .getSemantics(find.byKey(const ValueKey('hermes-parent-link')))
        .getSemanticsData();
    expect(node.label, 'Parent: Saved parent');
    expect(node.flagsCollection.isButton, isFalse);
    expect(node.hasAction(SemanticsAction.tap), isFalse);
    expect(find.byIcon(Icons.chevron_right), findsNothing);
    semantics.dispose();
  });

  testWidgets('missing local parent copy is visibly unavailable', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_app(const HermesThreadParentLink()));

    expect(
      find.text('Parent chat is unavailable on this device.'),
      findsOneWidget,
    );
    final ink = tester.widget<InkWell>(
      find.byKey(const ValueKey('hermes-parent-link')),
    );
    expect(ink.onTap, isNull);
    expect(
      tester
          .getSemantics(find.byKey(const ValueKey('hermes-parent-link')))
          .getSemanticsData()
          .hasAction(SemanticsAction.tap),
      isFalse,
    );
    semantics.dispose();
  });

  testWidgets(
    'whitespace and missing titles disable pointer keyboard and semantics',
    (tester) async {
      final semantics = tester.ensureSemantics();
      var opens = 0;
      for (final title in <String?>[null, '  \n  ']) {
        await tester.pumpWidget(
          _app(HermesThreadParentLink(title: title, onOpen: () => opens++)),
        );
        await tester.pump();
        final link = find.byKey(const ValueKey('hermes-parent-link'));
        expect(tester.widget<InkWell>(link).onTap, isNull);
        final semanticsData = tester.getSemantics(link).getSemanticsData();
        expect(semanticsData.hasAction(SemanticsAction.tap), isFalse);

        await tester.tap(link);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(opens, 0);
      }
      semantics.dispose();
    },
  );

  for (final invokeStaleTap in [false, true]) {
    testWidgets(
      'actual screen updates parent live state and rejects stale tap=$invokeStaleTap',
      (tester) async {
        PlatformUI.debugIsDesktopOverride = false;
        addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
        tester.view.physicalSize = const Size(360, 560);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final fixture = await HermesRichTestFixture.create();
        addTearDown(fixture.dispose);
        final repository = ControlledHermesRepository(fixture.repository);
        addTearDown(repository.dispose);
        final parent = await fixture.repository.bindChannel(
          gatewayId: 'rich-gateway',
          localDeviceId: '11111111-1111-4111-8111-111111111111',
          channelId: 'parent-channel',
          displayName:
              'Saved parent title with enough exact detail to wrap on a narrow phone',
        );
        await insertTestMessage(
          fixture.db,
          conversationId: parent.conversationId,
        );
        final topology = StreamController<HermesCachedManagementTopology>();
        addTearDown(topology.close);
        final router = await _pumpLinkedRoute(
          tester: tester,
          fixture: fixture,
          repository: repository,
          topology: topology.stream,
          textScale: 2,
          viewInsets: const EdgeInsets.only(bottom: 160),
        );
        addTearDown(router.dispose);
        addTearDown(() => _disposeLinkedRoute(tester));
        topology.add(
          _linkedTopology(
            childConversationId: fixture.conversation.id,
            parentConversationId: parent.conversationId,
            gatewayAvailability:
                HermesManagementGatewayAvailability.unavailable,
          ),
        );
        await pumpHermesFrames(tester);
        const initialLabel =
            'Parent: Saved parent title with enough exact detail to wrap on a narrow phone';
        expect(find.text(initialLabel), findsOneWidget);
        final parentLink = find.byKey(const ValueKey('hermes-parent-link'));
        expect(tester.getSize(parentLink).height, greaterThanOrEqualTo(44));
        expect(tester.getSize(parentLink).height, lessThanOrEqualTo(120));
        expect(tester.getSemantics(parentLink).label, initialLabel);
        expect(tester.takeException(), isNull);
        final staleEmptyTap = tester.widget<InkWell>(parentLink).onTap!;
        await (fixture.db.update(fixture.db.messages)
              ..where((m) => m.conversationId.equals(parent.conversationId)))
            .write(const MessagesCompanion(isDeleted: Value(true)));
        if (invokeStaleTap) {
          staleEmptyTap();
          await pumpHermesFrames(tester);
          expect(find.textContaining('navigated-'), findsNothing);
        }
        await pumpHermesFrames(tester);
        expect(tester.widget<InkWell>(parentLink).onTap, isNull);
        expect(find.text(initialLabel), findsOneWidget);
        staleEmptyTap();
        await pumpHermesFrames(tester);
        expect(find.textContaining('navigated-'), findsNothing);
        await insertTestMessage(
          fixture.db,
          conversationId: parent.conversationId,
          role: MessageRole.tool,
        );
        await pumpHermesFrames(tester);
        expect(tester.widget<InkWell>(parentLink).onTap, isNotNull);
        await fixture.repository.renameConversationLocally(
          parent.conversationId,
          'Renamed saved parent',
        );
        await pumpHermesFrames(tester);
        expect(find.text('Parent: Renamed saved parent'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('hermes-parent-link')));
        await pumpHermesFrames(tester);
        expect(find.text('navigated-${parent.conversationId}'), findsOneWidget);
        await _disposeLinkedRoute(tester);
      },
    );
  }

  testWidgets(
    'actual screen rejects missing foreign and stale parent targets',
    (tester) async {
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      final fixture = await HermesRichTestFixture.create();
      addTearDown(fixture.dispose);
      final repository = ControlledHermesRepository(fixture.repository);
      addTearDown(repository.dispose);
      final parent = await fixture.repository.bindChannel(
        gatewayId: 'rich-gateway',
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        channelId: 'parent-channel',
        displayName: 'Current saved parent',
      );
      final foreign = await fixture.repository.bindChannel(
        gatewayId: 'foreign-gateway',
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        channelId: 'foreign-parent',
        displayName: 'Foreign saved parent',
      );
      await insertTestMessage(
        fixture.db,
        conversationId: parent.conversationId,
      );
      final topology = StreamController<HermesCachedManagementTopology>();
      addTearDown(topology.close);
      final router = await _pumpLinkedRoute(
        tester: tester,
        fixture: fixture,
        repository: repository,
        topology: topology.stream,
      );
      addTearDown(router.dispose);
      addTearDown(() => _disposeLinkedRoute(tester));

      topology.add(
        _linkedTopology(
          childConversationId: fixture.conversation.id,
          parentConversationId: null,
        ),
      );
      await pumpHermesFrames(tester);
      expect(
        find.text('Parent chat is unavailable on this device.'),
        findsOneWidget,
      );

      topology.add(
        _linkedTopology(
          childConversationId: fixture.conversation.id,
          parentConversationId: foreign.conversationId,
          parentRowConversationId: parent.conversationId,
        ),
      );
      await pumpHermesFrames(tester);
      expect(find.text('Parent: Foreign saved parent'), findsNothing);
      expect(
        find.text('Parent chat is unavailable on this device.'),
        findsOneWidget,
      );

      topology.add(
        _linkedTopology(
          childConversationId: fixture.conversation.id,
          parentConversationId: parent.conversationId,
        ),
      );
      await pumpHermesFrames(tester);
      final staleTap = tester
          .widget<InkWell>(find.byKey(const ValueKey('hermes-parent-link')))
          .onTap!;
      topology.add(
        _linkedTopology(
          childConversationId: fixture.conversation.id,
          parentConversationId: null,
        ),
      );
      await pumpHermesFrames(tester);
      staleTap();
      await pumpHermesFrames(tester);
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(find.textContaining('navigated-'), findsNothing);

      topology.add(
        _linkedTopology(
          childConversationId: fixture.conversation.id,
          parentConversationId: parent.conversationId,
        ),
      );
      await pumpHermesFrames(tester);
      final coveredTap = tester
          .widget<InkWell>(find.byKey(const ValueKey('hermes-parent-link')))
          .onTap!;
      final navigator = Navigator.of(tester.element(find.byType(ChatScreen)));
      unawaited(
        navigator.push<void>(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('covering route')),
          ),
        ),
      );
      coveredTap();
      await tester.pump();
      expect(find.textContaining('navigated-'), findsNothing);
      await tester.pumpAndSettle();
      expect(find.text('covering route'), findsOneWidget);
      expect(find.textContaining('navigated-'), findsNothing);

      navigator.pop();
      await tester.pumpAndSettle();
      coveredTap();
      await pumpHermesFrames(tester);
      expect(find.text('navigated-${parent.conversationId}'), findsOneWidget);
      await _disposeLinkedRoute(tester);
    },
  );
}
