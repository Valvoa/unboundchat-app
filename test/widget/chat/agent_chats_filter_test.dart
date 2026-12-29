// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/sidebar_collapse_preference.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/navigation/app_routes.dart';
import 'package:unboundchat/core/utils/log_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart'
    show
        AvailableConversationEngine,
        availableConversationEnginesProvider,
        hermesConversationThreadsNegotiatedProvider;
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar_rail.dart';
import 'package:unboundchat/features/chat/presentation/desktop/desktop_chat_shell.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/agent_chats_filter_widgets.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_app_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_list_item_row.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/desktop_settings_shell.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/features/tasks/presentation/widgets/agent_nav_row.dart';
import 'package:unboundchat/services/logging/app_logger.dart' show AppLogger;

import '../../helpers/design_golden_harness.dart';
import '../../helpers/recording_partition_hooks.dart';
import '../../helpers/test_provider_overrides.dart';

const _first = ChatAgentEngine(
  engine: HermesEngine(gatewayId: 'orchard'),
  label: 'Orchard',
  availability: ConversationListAvailability.unavailable,
  canCreateDraft: false,
);
const _second = ChatAgentEngine(
  engine: HermesEngine(gatewayId: 'other-orchard'),
  label: 'Orchard',
  availability: ConversationListAvailability.available,
  canCreateDraft: true,
);

final _savedAt = DateTime.utc(2026, 11, 10);
const _settings = Scaffold(body: AgentChatsSettingsRow(gatewayId: 'orchard'));
final _header = find.byType(AgentChatsHeader);
final _agentRow = find.byKey(
  const ValueKey('home-agent-orchard'),
  skipOffstage: false,
);

ConversationListItem _item(
  int id,
  String gateway,
  String title, {
  bool archived = false,
  ConversationListAvailability availability =
      ConversationListAvailability.available,
}) => ConversationListItem(
  localConversationId: id,
  kind: ConversationKind.hermesRelay,
  title: title,
  engineLabel: 'Orchard',
  agentGatewayId: gateway,
  activityAt: _savedAt.subtract(Duration(minutes: id)),
  createdAt: _savedAt.subtract(Duration(minutes: id)),
  preview: 'Saved orchard notes',
  unread: false,
  archived: archived,
  availability: availability,
  origin: ConversationListOrigin.legacy,
  pendingMutation: null,
);

Future<ProviderContainer> _mount(
  WidgetTester tester, {
  required bool desktop,
  Stream<ChatEngineCatalog> Function()? catalog,
  Stream<List<AvailableConversationEngine>>? engines,
  GoRouter? router,
  AppDatabase? Function()? replacementDatabase,
  bool tablet = false,
  bool unnamedFilter = false,
  StateProvider<AsyncValue<List<ConversationListItem>>>? visibleItems,
}) async {
  final device = desktop
      ? DesignGoldenFormFactor.desktop
      : DesignGoldenFormFactor.mobile;
  prepareDesignGoldenViewport(tester, device);
  if (tablet) tester.view.physicalSize = const Size(1600, 2560);
  AppLayoutClass.debugOverride = desktop
      ? AppLayoutClass.desktop
      : tablet
      ? AppLayoutClass.splitTouch
      : AppLayoutClass.phone;
  addTearDown(() => AppLayoutClass.debugOverride = null);
  final (:overrides, :db) = createTestOverrides();
  addTearDown(db.close);
  if (replacementDatabase != null) {
    await _saveFixtureGateway(db);
    overrides.removeWhere((override) => override.origin == databaseProvider);
  }
  await pumpDesignGolden(
    tester,
    tickerModeEnabled: true,
    brightness: Brightness.light,
    formFactor: device,
    overrides: [
      ...overrides,
      if (replacementDatabase != null) ...[
        databaseProvider.overrideWith((_) => replacementDatabase() ?? db),
        localDataPartitionHooksProvider.overrideWith(
          (ref) => RecordingPartitionHooks(
            ref,
            observe: (stage) {
              if (stage == 'rebuild:entered') ref.invalidate(databaseProvider);
            },
          ),
        ),
      ],
      ...streamOverrides(
        conversations: const [],
        conversationsWithoutFolder: const [],
        settled: true,
        visibleItems: () => [
          _item(
            1,
            'orchard',
            'Newest grove',
            availability: ConversationListAvailability.missing,
          ),
          _item(2, 'other-orchard', 'Other orchard'),
          _item(3, 'orchard', 'Older grove'),
          _item(4, 'orchard', 'Archived grove', archived: true),
          for (var i = 5; i < 18; i++) _item(i, 'orchard', 'Grove $i'),
        ],
      ).where(
        (override) =>
            visibleItems == null ||
            override.origin != visibleConversationListViewProvider,
      ),
      if (visibleItems != null)
        visibleConversationListViewProvider.overrideWith(
          (ref) => ref.watch(visibleItems),
        ),
      if (catalog != null)
        chatEngineCatalogProvider.overrideWith((_) => catalog()),
      if (engines != null) ...[
        availableConversationEnginesProvider.overrideWith((_) => engines),
        hermesConversationThreadsNegotiatedProvider.overrideWithValue(true),
        e2eUsableGatewayIdsProvider.overrideWithValue(const {}),
      ],
      cachedAgentProfilesProvider.overrideWithValue(const {}),
    ],
    home: router != null
        ? Builder(
            builder: (context) => MaterialApp.router(
              routerConfig: router,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              theme: Theme.of(context),
            ),
          )
        : unnamedFilter
        ? const _UnnamedFilterSidebar()
        : desktop || tablet
        ? DesktopChatShell(
            location: Uri.parse('/chat/2'),
            selectedConversationId: 2,
            child: tablet
                ? ChatAppBar(onSearchPressed: () {})
                : const SizedBox(),
          )
        : const ConversationsListScreen(),
  );
  final type = unnamedFilter
      ? ChatSidebar
      : desktop || tablet
      ? DesktopChatShell
      : ConversationsListScreen;
  return ProviderScope.containerOf(tester.element(find.byType(type)));
}

Stream<ChatEngineCatalog> _catalog() =>
    Stream.value(const ChatEngineCatalog(agents: [_first, _second]));

NavigatorState _nav(WidgetTester tester) =>
    tester.state<NavigatorState>(find.byType(Navigator).first);

PageRoute<void> _instantPage(WidgetBuilder builder) => PageRouteBuilder<void>(
  pageBuilder: (context, _, _) => builder(context),
  transitionDuration: Duration.zero,
  reverseTransitionDuration: Duration.zero,
);

Future<void> _showSettings(WidgetTester tester, {bool desktop = false}) async {
  if (!desktop) {
    unawaited(
      _nav(tester).push<void>(
        _instantPage((_) => const Scaffold(body: Text('Settings fixture'))),
      ),
    );
  }
  unawaited(
    _nav(tester).push<void>(
      _instantPage(
        (_) => desktop
            ? DesktopSettingsShell(
                initialCategory: SettingsCategory.ai,
                initialPaneBuilder: (_) => _settings,
              )
            : _settings,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tapSetting(WidgetTester tester) async {
  final setting = find.byKey(const ValueKey('agent-chats-orchard'));
  expect(tester.widget<SettingsRow>(setting).subtitle, '15 chats');
  await tester.tap(setting);
}

GoRouter _projectsRouter() => GoRouter(
  initialLocation: ProjectsRoute.path,
  routes: [
    ShellRoute(
      builder: (_, state, child) => DesktopChatShell(
        location: state.uri,
        selectedConversationId: null,
        child: child,
      ),
      routes: [
        GoRoute(
          path: HomeRoute.path,
          builder: (_, _) => const Text('Chat workspace'),
          routes: [
            GoRoute(
              path: 'projects',
              builder: (_, _) => const Focus(
                autofocus: true,
                child: Text('Projects workspace'),
              ),
            ),
          ],
        ),
      ],
    ),
    GoRoute(
      path: SettingsRoute.path,
      builder: (_, _) => DesktopSettingsShell(
        initialCategory: SettingsCategory.ai,
        initialPaneBuilder: (_) => _settings,
      ),
    ),
  ],
);

Future<void> _openSettingsShortcut(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.comma);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pumpAndSettle();
  expect(find.byType(DesktopSettingsShell), findsOneWidget);
}

Future<void> _saveFixtureGateway(AppDatabase db) async {
  await db
      .into(db.hermesGatewayAccounts)
      .insert(
        HermesGatewayAccountsCompanion.insert(
          gatewayId: _first.engine.gatewayId,
          localDeviceId: 'fixture-device',
        ),
      );
}

class _UnnamedFilterSidebar extends ConsumerWidget {
  const _UnnamedFilterSidebar();

  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
    body: ChatSidebar(
      filter: SidebarAgentFilter(
        'orchard',
        ref.watch(agentChatsScopeProvider)!,
      ),
      selectedConversationId: null,
      onFilterChanged: (_) {},
      onSelectConversation: (_) {},
      onNewChat: () {},
      onOpenSearch: () {},
      onOpenSettings: () {},
      onOpenSyncSettings: () {},
    ),
  );
}

void testFilterWidgets(String name, WidgetTesterCallback body) {
  testWidgets(name, (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      await body(tester);
    } finally {
      semantics.dispose();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    }
  });
}

void main() {
  setUp(
    () => SharedPreferences.setMockInitialValues({
      AnalyticsService.enabledPreferenceKey: true,
      'analytics_enabled_explicit': true,
    }),
  );

  testFilterWidgets('Projects shortcut hands off to expanded chats', (
    tester,
  ) async {
    final router = _projectsRouter();
    addTearDown(router.dispose);
    final container = await _mount(
      tester,
      desktop: true,
      catalog: _catalog,
      router: router,
    );
    await container
        .read(sidebarManualCollapseProvider.notifier)
        .setManual(true);
    await tester.pumpAndSettle();
    expect(find.text('Projects workspace'), findsOneWidget);
    expect(find.byType(ChatSidebar), findsNothing);
    await _openSettingsShortcut(tester);
    await _tapSetting(tester);
    await tester.pumpAndSettle();

    expect(router.state.uri.path, HomeRoute.path);
    expect(find.text('Chat workspace'), findsOneWidget);
    expect(find.byType(ChatSidebarRail), findsNothing);
    expect(_header, findsOneWidget);
    final scroll = find.ancestor(
      of: _header,
      matching: find.byType(CustomScrollView),
    );
    expect(tester.getTopLeft(_header).dy, tester.getTopLeft(scroll).dy);
    expect(container.read(agentChatsRequestProvider), isNull);
  });

  testFilterWidgets('review handoff waits for the first settled catalog', (
    tester,
  ) async {
    final catalog = StreamController<ChatEngineCatalog>();
    addTearDown(catalog.close);
    final container = await _mount(
      tester,
      desktop: false,
      catalog: () => catalog.stream,
    );
    await _showSettings(tester);
    await _tapSetting(tester);
    await tester.pumpAndSettle();
    expect(_header, findsNothing);

    catalog.add(const ChatEngineCatalog(agents: [_first, _second]));
    await tester.pumpAndSettle();

    expect(_header, findsOneWidget);
    expect(find.text('Newest grove'), findsOneWidget);
    expect(container.read(agentChatsRequestProvider), isNull);
  });

  for (final desktop in [false, true]) {
    final layout = desktop ? 'desktop' : 'phone';
    testFilterWidgets('$layout review handoff waits for the chat list', (
      tester,
    ) async {
      final ready = AsyncData([_item(1, 'orchard', 'Newest grove')]);
      final items = StateProvider<AsyncValue<List<ConversationListItem>>>(
        (_) => ready,
      );
      final container = await _mount(
        tester,
        desktop: desktop,
        catalog: _catalog,
        visibleItems: items,
      );
      await _showSettings(tester, desktop: desktop);
      await tester.tap(find.byKey(const ValueKey('agent-chats-orchard')));
      container.read(items.notifier).state = const AsyncLoading();
      await tester.pump();
      expect(_header, findsNothing);
      expect(container.read(agentChatsRequestProvider), isNotNull);

      container.read(items.notifier).state = ready;
      await tester.pumpAndSettle();
      expect(_header, findsOneWidget);
      expect(find.text('Newest grove'), findsOneWidget);
      expect(container.read(agentChatsRequestProvider), isNull);
    });
  }

  testFilterWidgets('review another filter cancels a waiting handoff', (
    tester,
  ) async {
    final catalog = StreamController<ChatEngineCatalog>();
    addTearDown(catalog.close);
    final container = await _mount(
      tester,
      desktop: false,
      catalog: () => catalog.stream,
    );
    await _showSettings(tester);
    await _tapSetting(tester);
    await tester.pumpAndSettle();
    expect(container.read(agentChatsRequestProvider), isNotNull);
    await tester.tap(find.text('Favorites'));
    await tester.pumpAndSettle();
    expect(container.read(agentChatsRequestProvider), isNull);

    catalog.add(const ChatEngineCatalog(agents: [_first, _second]));
    await tester.pumpAndSettle();
    expect(_header, findsNothing);
    expect(find.text('Newest grove'), findsNothing);
  });

  testFilterWidgets('review handoff expires while the catalog keeps loading', (
    tester,
  ) async {
    final catalog = StreamController<ChatEngineCatalog>();
    addTearDown(catalog.close);
    final container = await _mount(
      tester,
      desktop: false,
      catalog: () => catalog.stream,
    );
    await _showSettings(tester);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await _tapSetting(tester);
    await tester.pumpAndSettle();
    expect(container.read(agentChatsRequestProvider), isNotNull);

    await tester.pump(const Duration(minutes: 1));
    expect(container.read(agentChatsRequestProvider), isNull);
    expect(
      logs,
      contains(
        allOf(
          contains('event=ui.pending_identity_action.cancelled'),
          contains('errorCode=pending_identity_action_expired'),
        ),
      ),
    );
    catalog.add(const ChatEngineCatalog(agents: [_first, _second]));
    await tester.pumpAndSettle();
    expect(_header, findsNothing);
    expect(find.text('Other orchard'), findsOneWidget);
  });

  testFilterWidgets('review telemetry omits the gateway and its hash', (
    tester,
  ) async {
    const gateway = 'gw-filter-sentinel-792b';
    final container = await _mount(tester, desktop: false, catalog: _catalog);
    await tester.pumpAndSettle();
    final logs = <String>[];
    final breadcrumbs = <({String event, Map<String, Object?>? data})>[];
    final remote = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      clock: tester.binding.clock.now,
      rpc: (_, parameters) async {
        remote.add(Map<String, dynamic>.of(parameters));
        return 'recorded';
      },
    );
    addTearDown(analytics.dispose);
    await tester.runAsync(analytics.initialize);
    expect(analytics.initializedForTesting, isTrue);
    final logger = AppLogger.instance;
    logger.installSessionSink(logs.add);
    logger.installBreadcrumbSink((event, {category, type, data}) {
      breadcrumbs.add((event: event, data: data));
    });
    logger.installRemoteSink(analytics);
    addTearDown(logger.clearSessionSink);
    addTearDown(logger.clearBreadcrumbSink);
    addTearDown(logger.clearRemoteSink);

    final request = container.read(agentChatsRequestProvider.notifier);
    request.show(gateway);
    await tester.pumpAndSettle();
    request.show('orchard');
    await tester.pumpAndSettle();

    final captured = [logs, breadcrumbs, remote].join(' ');
    expect(captured, isNot(contains(gateway)));
    expect(captured, isNot(contains(LogRef.gateway(gateway).token)));
    final events = breadcrumbs
        .where((entry) => entry.event.startsWith('ui.pending_identity_action.'))
        .toList();
    expect(events.map((entry) => entry.event), [
      'ui.pending_identity_action.started',
      'ui.pending_identity_action.cancelled',
      'ui.pending_identity_action.started',
      'ui.pending_identity_action.ok',
    ]);
    expect(events.map((entry) => entry.data), [
      {'operation': 'agent_chats_filter'},
      {
        'operation': 'agent_chats_filter',
        'errorCode': 'agent_selection_unavailable',
      },
      {'operation': 'agent_chats_filter'},
      {'operation': 'agent_chats_filter'},
    ]);
    final cancellation = remote.singleWhere(
      (entry) => entry['p_event'] == 'ui.pending_identity_action.cancelled',
    );
    expect(cancellation['p_fields']['operation'], 'agent_chats_filter');
    expect(cancellation['p_error_code'], 'agent_selection_unavailable');
  });

  testFilterWidgets(
    'review unavailable handoff cannot apply after navigation',
    (tester) async {
      final router = _projectsRouter();
      addTearDown(router.dispose);
      final catalog = StreamController<ChatEngineCatalog>.broadcast();
      addTearDown(catalog.close);
      final container = await _mount(
        tester,
        desktop: true,
        catalog: () => catalog.stream,
        router: router,
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await tester.pumpAndSettle();
      await _openSettingsShortcut(tester);
      await _tapSetting(tester);
      await tester.pumpAndSettle();

      expect(container.read(agentChatsRequestProvider), isNotNull);
      router.refresh();
      await tester.pumpAndSettle();
      expect(container.read(agentChatsRequestProvider), isNotNull);

      router.go(ProjectsRoute.path);
      await tester.pumpAndSettle();
      expect(container.read(agentChatsRequestProvider), isNull);
      router.go(HomeRoute.path);
      await tester.pumpAndSettle();
      catalog.add(const ChatEngineCatalog(agents: [_first, _second]));
      await tester.pumpAndSettle();

      expect(_header, findsNothing);
      expect(container.read(agentChatsRequestProvider), isNull);
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.pending_identity_action.cancelled'),
            contains('errorCode=pending_identity_action_superseded'),
          ),
        ),
      );
    },
  );

  for (final desktop in [false, true]) {
    final layout = desktop ? 'desktop' : 'phone';
    testFilterWidgets('$layout review keeps filter when runtime is not ready', (
      tester,
    ) async {
      final engines = StreamController<List<AvailableConversationEngine>>();
      addTearDown(engines.close);
      engines.add([
        for (final agent in [_first, _second])
          AvailableConversationEngine(
            engine: agent.engine,
            label: agent.label,
            available: agent.canCreateDraft,
          ),
      ]);
      final container = await _mount(
        tester,
        desktop: desktop,
        engines: engines.stream,
      );
      await _showSettings(tester, desktop: desktop);
      await _tapSetting(tester);
      await tester.pumpAndSettle();
      expect(_header, findsOneWidget);

      engines.addError(
        const HermesRuntimeNotReadyException(
          FormatException('fixture runtime'),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        container.read(chatEngineCatalogProvider).requireValue.state,
        ChatEngineCatalogState.unavailable,
      );
      final header = find.byType(AgentChatsHeader, skipOffstage: false);
      expect(header, findsOneWidget);
      await tester.ensureVisible(header);
      await tester.pumpAndSettle();
      expect(find.text('CHATS WITH ORCHARD'), findsOneWidget);
      expect(find.text('Other orchard'), findsNothing);
      await tester.tap(find.bySemanticsLabel('Show all chats'));
      await tester.pumpAndSettle();
      expect(_header, findsNothing);
    });

    testFilterWidgets(
      '$layout review keeps named empty state on catalog error',
      (tester) async {
        final items = StateProvider<AsyncValue<List<ConversationListItem>>>(
          (_) => AsyncData([_item(1, 'orchard', 'Newest grove')]),
        );
        final catalog = StreamController<ChatEngineCatalog>();
        addTearDown(catalog.close);
        catalog.add(const ChatEngineCatalog(agents: [_first, _second]));
        final container = await _mount(
          tester,
          desktop: desktop,
          catalog: () => catalog.stream,
          visibleItems: items,
        );
        await _showSettings(tester, desktop: desktop);
        await tester.tap(find.byKey(const ValueKey('agent-chats-orchard')));
        await tester.pumpAndSettle();
        expect(_header, findsOneWidget);

        catalog.addError(StateError('fixture catalog failure'));
        container.read(items.notifier).state = const AsyncData([]);
        await tester.pumpAndSettle();

        expect(find.text('No chats with Orchard yet'), findsOneWidget);
        expect(find.text('Tap an agent to start a chat.'), findsOneWidget);
        expect(find.bySemanticsLabel('Show all chats'), findsOneWidget);
      },
    );

    testFilterWidgets('$layout keeps its filter header on catalog error', (
      tester,
    ) async {
      final catalog = StreamController<ChatEngineCatalog>();
      addTearDown(catalog.close);
      catalog.add(const ChatEngineCatalog(agents: [_first, _second]));
      await _mount(tester, desktop: desktop, catalog: () => catalog.stream);
      await _showSettings(tester, desktop: desktop);
      await _tapSetting(tester);
      await tester.pumpAndSettle();
      expect(find.text('CHATS WITH ORCHARD'), findsOneWidget);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      catalog.addError(StateError('fixture catalog failure'));
      await tester.pumpAndSettle();

      // The agent navigation rows disappear on error, moving the header up.
      await tester.ensureVisible(
        find.byType(AgentChatsHeader, skipOffstage: false),
      );
      await tester.pumpAndSettle();
      expect(find.text('CHATS WITH ORCHARD'), findsOneWidget);
      expect(find.text('RECENT'), findsNothing);
      expect(
        logs,
        contains(
          allOf(
            contains('event=model.engine_catalog_load.degraded'),
            contains('errorCode=agent_selection_unavailable'),
          ),
        ),
      );
      await tester.tap(find.bySemanticsLabel('Show all chats'));
      await tester.pumpAndSettle();
      expect(_header, findsNothing);
    });

    testFilterWidgets(
      '$layout clears active and pending filters on replacement',
      (tester) async {
        AppDatabase? replacement;
        final container = await _mount(
          tester,
          desktop: desktop,
          catalog: _catalog,
          replacementDatabase: () => replacement,
        );
        await _showSettings(tester, desktop: desktop);
        await _tapSetting(tester);
        await tester.pumpAndSettle();
        expect(_header, findsOneWidget);

        final identity = container.read(localDataIdentityProvider);
        final previousDatabase = container.read(databaseProvider);
        final newDatabase = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(newDatabase.close);
        await _saveFixtureGateway(newDatabase);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        container.read(agentChatsRequestProvider.notifier).show('orchard');
        final result = await container
            .read(localDataPartitionControllerProvider.notifier)
            .replaceActiveDatabase(
              install: () async => replacement = newDatabase,
              canResumePreviousDatabase: (_) => false,
            );
        await tester.pumpAndSettle();

        expect(result.success, isTrue);
        expect(container.read(localDataIdentityProvider), identity);
        expect(container.read(databaseProvider), isNot(same(previousDatabase)));
        expect(_header, findsNothing);
        expect(container.read(agentChatsRequestProvider), isNull);
        expect(find.text('Other orchard'), findsOneWidget);
        expect(
          logs,
          contains(
            allOf(
              contains('event=ui.pending_identity_action.cancelled'),
              contains('errorCode=pending_identity_action_identity_mismatch'),
            ),
          ),
        );
      },
    );
  }

  testFilterWidgets('unnamed filter uses its Settings label on catalog error', (
    tester,
  ) async {
    final catalog = StreamController<ChatEngineCatalog>();
    addTearDown(catalog.close);
    catalog.addError(StateError('fixture catalog failure'));
    await _mount(
      tester,
      desktop: true,
      catalog: () => catalog.stream,
      unnamedFilter: true,
      visibleItems: StateProvider((_) => const AsyncData([])),
    );
    await tester.pumpAndSettle();

    expect(find.text('CHATS WITH THIS AGENT'), findsOneWidget);
    expect(find.text('No chats yet'), findsOneWidget);
    expect(find.bySemanticsLabel('Show all chats'), findsOneWidget);
  });

  testFilterWidgets('desktop settings reapply focuses the active agent', (
    tester,
  ) async {
    await _mount(tester, desktop: true, catalog: _catalog);
    for (var i = 0; i < 2; i++) {
      await _showSettings(tester, desktop: true);
      await _tapSetting(tester);
      await tester.pumpAndSettle();
      expect(_header, findsOneWidget);
      expect(
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<AgentNavRow>()
            ?.agent,
        _first,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
    }
  });

  testFilterWidgets(
    'phone settings returns to the first route and jumps to the agent header',
    (tester) async {
      await _mount(tester, desktop: false, catalog: _catalog);
      await _showSettings(tester);
      await _tapSetting(tester);
      // Flush the request and header layout without advancing the fake clock.
      await tester.pump();
      await tester.pump();
      await tester.pump();

      expect(_nav(tester).canPop(), isFalse);
      expect(find.text('Settings fixture'), findsNothing);
      expect(_header, findsOneWidget);
      final viewport = find.ancestor(
        of: _header,
        matching: find.byType(CustomScrollView),
      );
      expect(tester.getTopLeft(_header).dy, tester.getTopLeft(viewport).dy);
      final shown = tester.widgetList<ConversationListItemRow>(
        find.byType(ConversationListItemRow),
      );
      expect(shown.map((row) => row.item.title).take(2), [
        'Newest grove',
        'Older grove',
      ]);
      expect(
        shown.first.item.availability,
        ConversationListAvailability.missing,
      );
      expect(
        shown.map((row) => row.item.title),
        isNot(contains('Other orchard')),
      );
      expect(
        shown.map((row) => row.item.title),
        isNot(contains('Archived grove')),
      );

      await tester.tap(find.bySemanticsLabel('Show all chats'));
      await tester.pumpAndSettle();
      expect(_header, findsNothing);
      expect(find.text('Other orchard'), findsOneWidget);
    },
  );

  testFilterWidgets('tablet Agent Settings reveals without saving the choice', (
    tester,
  ) async {
    const key = 'sidebar_manual_collapse_v1';
    SharedPreferences.setMockInitialValues({key: true});
    await _mount(tester, desktop: false, tablet: true, catalog: _catalog);
    expect(find.byTooltip('Expand sidebar'), findsOneWidget);

    unawaited(_nav(tester).push<void>(_instantPage((_) => _settings)));
    await tester.pumpAndSettle();
    await _tapSetting(tester);
    await tester.pumpAndSettle();

    expect(find.byTooltip('Collapse sidebar'), findsOneWidget);
    expect(_header, findsOneWidget);
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    expect(prefs.getBool(key), isTrue);
  });

  testFilterWidgets(
    'desktop settings closes the pane and expands a collapsed sidebar',
    (tester) async {
      final container = await _mount(tester, desktop: true, catalog: _catalog);
      await container
          .read(sidebarManualCollapseProvider.notifier)
          .setManual(true);
      await tester.pumpAndSettle();
      expect(find.byType(ChatSidebarRail), findsOneWidget);

      await _showSettings(tester, desktop: true);
      await _tapSetting(tester);
      await tester.pumpAndSettle();

      expect(find.byType(DesktopSettingsShell), findsNothing);
      expect(find.byType(ChatSidebarRail), findsNothing);
      expect(_header, findsOneWidget);
      expect(
        tester
            .widget<ChatSidebar>(find.byType(ChatSidebar))
            .selectedConversationId,
        2,
      );
      expect(container.read(agentChatsRequestProvider), isNull);
    },
  );

  testFilterWidgets(
    'keyboard menu applies the filter and Tab reaches close then chats',
    (tester) async {
      await _mount(tester, desktop: true, catalog: _catalog);
      await tester.pumpAndSettle();
      final rowControl = find
          .descendant(
            of: _agentRow,
            matching: find.byType(AnimatedContainer, skipOffstage: false),
            skipOffstage: false,
          )
          .first;
      Focus.of(tester.element(rowControl)).requestFocus();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.f10);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(find.text('Show chats'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Show chats'));
      await tester.pumpAndSettle();
      expect(_header, findsOneWidget);
      expect(Focus.of(tester.element(rowControl)).hasFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(_header, findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      final closeControl = find
          .descendant(of: _header, matching: find.byType(AnimatedContainer))
          .first;
      expect(Focus.of(tester.element(closeControl)).hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<ConversationListItemRow>(),
        isNotNull,
      );
      final allChats = find.text('All chats', skipOffstage: false);
      await tester.ensureVisible(allChats);
      await tester.pumpAndSettle();
      await tester.tap(allChats);
      await tester.pumpAndSettle();
      expect(_header, findsNothing);
    },
  );

  testFilterWidgets(
    'custom semantics announces and removal returns to all chats',
    (tester) async {
      final messages = <Map<Object?, Object?>>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockDecodedMessageHandler<dynamic>(
        SystemChannels.accessibility,
        (message) async => messages.add(message as Map<Object?, Object?>),
      );
      addTearDown(
        () => messenger.setMockDecodedMessageHandler<dynamic>(
          SystemChannels.accessibility,
          null,
        ),
      );
      final catalog = StreamController<ChatEngineCatalog>();
      addTearDown(catalog.close);
      catalog.add(const ChatEngineCatalog(agents: [_first, _second]));
      await _mount(tester, desktop: false, catalog: () => catalog.stream);
      await tester.pumpAndSettle();
      final row = tester.getSemantics(_agentRow);
      final action = row.getSemanticsData().customSemanticsActionIds!.single;
      expect(CustomSemanticsAction.getAction(action)?.label, 'Show chats');
      row.owner!.performAction(row.id, SemanticsAction.customAction, action);
      await tester.pumpAndSettle();
      final announced = messages.where(
        (message) => message['type'] == 'announce',
      );
      expect(announced.map((message) => (message['data'] as Map)['message']), [
        'Showing chats with Orchard',
      ]);
      expect(_header, findsOneWidget);
      catalog.add(const ChatEngineCatalog(agents: [_second]));
      await tester.pumpAndSettle();
      expect(_header, findsNothing);
      expect(find.text('Newest grove'), findsOneWidget);
      expect(find.text('Other orchard'), findsOneWidget);
    },
  );

  testFilterWidgets(
    'identity reset clears the filter and cancels a queued request',
    (tester) async {
      final container = await _mount(tester, desktop: false, catalog: _catalog);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final request = container.read(agentChatsRequestProvider.notifier);
      request.show('orchard');
      await tester.pumpAndSettle();
      expect(_header, findsOneWidget);
      request.show('other-orchard');
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated('fixture-owner'));
      await tester.pumpAndSettle();
      expect(container.read(agentChatsRequestProvider), isNull);
      expect(_header, findsNothing);
      expect(
        logs,
        contains(
          allOf(
            contains('event=ui.pending_identity_action.cancelled'),
            contains('operation=agent_chats_filter'),
            contains('errorCode=pending_identity_action_identity_mismatch'),
          ),
        ),
      );
    },
  );
}
