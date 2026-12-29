// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/hermes/presentation/screens/hermes_management_screen.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import '../e2e/migration_removal_test_support.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/e2e/presentation/pairing_screen.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import '../../support/e2e_controller_fixture.dart';
import '../e2e/manual_pairing_test_support.dart'
    show ManualSession, PasteActions;
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart'
    show pendingAgentEngineProfilesProvider;
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_picker_agents.dart';
import 'package:unboundchat/features/tasks/presentation/widgets/agent_nav_row.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/agent_home_fixtures.dart';

void main() {
  testWidgets('Home and picker share the exact two-agent catalog', (
    tester,
  ) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ...streamOverrides(settled: true),
          pendingAgentEngineProfilesProvider.overrideWithValue(false),
          chatEngineCatalogProvider.overrideWith(
            (_) => Stream.value(const ChatEngineCatalog(agents: fixtureAgents)),
          ),
        ],
        child: const Scaffold(
          body: Column(
            children: [
              Expanded(child: ConversationsListScreen()),
              Expanded(
                child: ModelPickerAgents(
                  searchQuery: '',
                  onSelected: _selected,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final agent in fixtureAgents) {
      expect(
        find.byKey(ValueKey('home-agent-${agent.engine.gatewayId}')),
        findsOneWidget,
      );
      expect(
        find.byKey(ValueKey('engine-agent-${agent.engine.gatewayId}')),
        findsOneWidget,
      );
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('legacy Home destination opens Settings at its own agent card', (
    tester,
  ) async {
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...overrides,
          ...migrationManagementOverrides(
            MigrationRemote(),
            access: HermesManagementAccess.signedOut,
          ),
          chatEngineCatalogProvider.overrideWith(
            (_) => Stream.value(const ChatEngineCatalog(agents: fixtureAgents)),
          ),
        ],
        child: Scaffold(body: AgentNavRow(agent: fixtureAgents.last)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('home-agent-claw')));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<HermesManagementScreen>(find.byType(HermesManagementScreen))
          .initialGatewayId,
      'claw',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets(
    'ready Home destination opens an autofocus composer without saving a chat',
    (tester) async {
      await initTestPreferences();
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (_, _) => Scaffold(
              body: Align(
                alignment: Alignment.topCenter,
                child: AgentNavRow(agent: fixtureAgents.first),
              ),
            ),
          ),
          GoRoute(
            path: '/chat/new',
            builder: (_, state) => Text(state.uri.toString()),
          ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: overrides,
          child: MaterialApp.router(
            routerConfig: router,
            theme: AppTheme.light,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(fixtureAgents.first.label));
      await tester.pumpAndSettle();
      expect(
        find.text('/chat/new?gateway=hermes&autofocus=true'),
        findsOneWidget,
      );
      expect(
        await tester.runAsync(() => db.select(db.conversations).get()),
        isEmpty,
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );

  testWidgets(
    'encrypted pairing Start chatting opens the paired binding composer',
    (tester) async {
      final session = ManualSession(
        const ManualPairingPaired('exact-paired-agent'),
      );
      final fixture = E2eControllerFixture<PairingController, PairingState>(
        () => PairingController((_) => PasteActions()),
      );
      final router = GoRouter(
        routes: [
          GoRoute(
            path: '/',
            builder: (_, _) => PairingScreen(
              controllerProvider: fixture.provider,
              manualController: session,
            ),
          ),
          GoRoute(
            path: '/chat/new',
            builder: (_, state) => Text(state.uri.toString()),
          ),
        ],
      );
      addTearDown(router.dispose);
      addTearDown(session.dispose);
      await tester.pumpWidget(
        fixture.scope(
          MaterialApp.router(
            routerConfig: router,
            theme: AppTheme.light,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start chatting'));
      await tester.pumpAndSettle();
      expect(
        find.text('/chat/new?gateway=exact-paired-agent&autofocus=true'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 1));
      fixture.container.dispose();
    },
  );

  testWidgets(
    'unavailable agent context menu disables New chat and retains Agent settings',
    (tester) async {
      await initTestPreferences();
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: Align(
              alignment: Alignment.topCenter,
              child: AgentNavRow(agent: fixtureAgents.last),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.longPress(find.text(fixtureAgents.last.label));
      await tester.pumpAndSettle();
      final disabled = tester.widget<InkWell>(
        find
            .ancestor(of: find.text('New Chat'), matching: find.byType(InkWell))
            .first,
      );
      expect(disabled.onTap, isNull);
      expect(find.text('New Chat'), findsOneWidget);
      expect(find.text('Agent settings'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );
}

void _selected(HermesEngine _) {}
