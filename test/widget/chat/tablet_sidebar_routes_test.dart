// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/page_transitions.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/navigation/app_router.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/desktop/sidebar_toggle.dart';
import 'package:unboundchat/features/chat/presentation/desktop/workspace_expand_strip.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/image_gallery_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/search_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_app_bar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_header.dart';
import 'package:unboundchat/features/chat/presentation/widgets/system_prompt_selector.dart';
import 'package:unboundchat/features/desktop_takeover/application/desktop_viewer_providers.dart';
import 'package:unboundchat/features/desktop_takeover/presentation/desktop_viewer_screen.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/features/e2e/data/add_code_provider.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_page.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_scanner.dart';
import 'package:unboundchat/features/hermes/data/hermes_simple_mode_notice_store.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_management_screen.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import 'package:unboundchat/features/projects/presentation/screens/projects_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/chat_section.dart';
import 'package:unboundchat/features/tasks/presentation/screens/tasks_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../support/add_code_actions.dart';
import '../e2e/migration_removal_test_support.dart';
import '../tasks/tasks_test_support.dart';
import 'helpers/hermes_rich_message_fixture.dart';

void main() {
  for (final (path, screen) in [
    ('/', ChatScreen),
    ('/chat/new', ChatScreen),
    ('/chat/42', ChatScreen),
  ]) {
    _testRoute('tablet $path offers Expand in the chat header', (tester) async {
      await _mount(tester, path);
      expect(find.byType(screen), findsOneWidget);
      final expand = find.byTooltip('Expand sidebar');
      expect(
        find.descendant(of: find.byType(ChatAppBar), matching: expand),
        findsOneWidget,
      );
      await tester.tap(expand);
      await tester.pump();
      final collapse = find.byTooltip('Collapse sidebar');
      expect(collapse, findsOneWidget);
      await tester.tap(collapse);
      await tester.pump();
      expect(expand, findsOneWidget);
    });
  }

  _testRoute('tablet Projects omits the sidebar for either choice', (
    tester,
  ) async {
    final router = await _mount(tester, '/projects');
    _expectProjectsWithoutSidebar();
    router.go('/');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Expand sidebar'));
    await tester.pump();
    expect(find.byTooltip('Collapse sidebar'), findsOneWidget);
    router.go('/projects');
    await tester.pumpAndSettle();
    _expectProjectsWithoutSidebar();
  });

  for (final (locale, direction) in [
    (const Locale('en'), TextDirection.ltr),
    (const Locale('ar'), TextDirection.rtl),
  ]) {
    _testRoute('tablet pushed Agents leaves its one Expand to the strip in '
        '${direction.name}', (tester) async {
      final hermes = await HermesRichTestFixture.create();
      addTearDown(hermes.dispose);
      await _mount(
        tester,
        '/chat/${hermes.conversation.id}',
        locale: locale,
        hermes: hermes,
      );
      final chatHeader = find.byType(HermesChatHeader);
      final l10n = AppLocalizations.of(tester.element(chatHeader))!;
      expect(find.bySemanticsLabel(l10n.hermesAgents), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: chatHeader,
          matching: find.text(hermes.conversation.title),
        ),
      );
      await tester.pumpAndSettle();

      final agents = find.byType(HermesManagementScreen);
      final header = find.descendant(of: agents, matching: find.byType(AppBar));
      expect(header, findsOneWidget);
      final expand = find.byTooltip(l10n.expandSidebar);
      final back = find.descendant(
        of: header,
        matching: find.byType(BackButton),
      );
      expect(expand, findsOneWidget);
      expect(_expandToggles, findsOneWidget);
      expect(find.descendant(of: _strip, matching: expand), findsOneWidget);
      expect(find.descendant(of: header, matching: expand), findsNothing);
      expect(back, findsOneWidget);
      final expandRect = tester.getRect(expand);
      final backRect = tester.getRect(back);
      final title = tester.getRect(
        find.descendant(of: header, matching: find.text(l10n.hermesAgents)),
      );
      expect(backRect.center.dy, closeTo(expandRect.center.dy, 2));
      expect(
        direction == TextDirection.ltr
            ? expandRect.right <= backRect.left && backRect.right <= title.left
            : expandRect.left >= backRect.right && backRect.left >= title.right,
        isTrue,
        reason: 'Expand, Back, and title must follow reading order',
      );

      await tester.tap(expand);
      await tester.pumpAndSettle();
      expect(expand, findsNothing);
      expect(find.byTooltip(l10n.collapseSidebar), findsOneWidget);
      await tester.tap(back);
      await tester.pumpAndSettle();
      expect(agents, findsNothing);
      expect(chatHeader, findsOneWidget);
    });
    _testRoute(
      'tablet Tasks puts Back after leading Expand in ${direction.name}',
      (tester) async {
        await _mount(tester, '/tasks', locale: locale);
        final tasks = find.byType(TasksScreen);
        final l10n = AppLocalizations.of(tester.element(tasks))!;
        final header = find.descendant(
          of: tasks,
          matching: find.byType(AppBar),
        );
        final expand = tester.getRect(find.byTooltip(l10n.expandSidebar));
        final back = tester.getRect(
          find.descendant(of: header, matching: find.byType(BackButton)),
        );
        final title = tester.getRect(find.text(l10n.runtimeTasksTitle));
        expect(back.center.dy, closeTo(expand.center.dy, 2));
        expect(
          direction == TextDirection.ltr
              ? expand.right <= back.left && back.right <= title.left
              : expand.left >= back.right && back.left >= title.right,
          isTrue,
          reason: 'Expand, Back, and title must follow reading order',
        );
      },
    );
    _testRoute('tablet Tasks actions omit Back in ${direction.name}', (
      tester,
    ) async {
      await _mount(tester, '/tasks', locale: locale);
      final header = find.descendant(
        of: find.byType(TasksScreen),
        matching: find.byType(AppBar),
      );
      final actions = tester.widget<AppBar>(header).actions!;
      expect(actions.whereType<BackButton>(), isEmpty);
    });
  }

  for (final (path, screen) in [
    ('/tasks', TasksScreen),
    ('/desktop-help/test-binding/test-help', DesktopViewerScreen),
    ('/search', SearchScreen),
  ]) {
    for (final (locale, direction) in [
      (const Locale('en'), TextDirection.ltr),
      (const Locale('ar'), TextDirection.rtl),
    ]) {
      _testRoute(
        'tablet $path offers a leading accessible toggle in ${direction.name}',
        (tester) async {
          await _mount(tester, path, locale: locale);

          final surface = find.byType(screen);
          final l10n = AppLocalizations.of(tester.element(surface))!;
          final leadingNeighbor = screen == SearchScreen
              ? find.descendant(of: surface, matching: find.byType(TextField))
              : find.descendant(
                  of: surface,
                  matching: find.text(
                    screen == TasksScreen
                        ? l10n.runtimeTasksTitle
                        : l10n.desktopTakeoverTitle,
                  ),
                );
          final expand = find.byTooltip(l10n.expandSidebar);
          final collapse = find.byTooltip(l10n.collapseSidebar);
          final inScreen = find.descendant(of: surface, matching: expand);

          expect(expand, findsOneWidget);
          expect(inScreen, findsOneWidget);
          expect(collapse, findsNothing);
          final bounds = tester.getRect(expand);
          final neighbor = tester.getRect(leadingNeighbor);
          expect(bounds.size, const Size.square(44));
          expect(bounds.center.dy, closeTo(neighbor.center.dy, 2));
          if (direction == TextDirection.ltr) {
            expect(bounds.right, lessThanOrEqualTo(neighbor.left));
          } else {
            expect(bounds.left, greaterThanOrEqualTo(neighbor.right));
          }

          final node = tester.getSemantics(
            find.bySemanticsLabel(l10n.expandSidebar),
          );
          expect(node.flagsCollection.isExpanded, Tristate.isFalse);
          expect(node.flagsCollection.isButton, isTrue);
          expect(
            node.getSemanticsData().hasAction(SemanticsAction.tap),
            isTrue,
          );
          expect(node.rect.size, const Size.square(44));

          final expandFocus = tester
              .widget<SidebarToggle>(find.byType(SidebarToggle))
              .focusNode!;
          for (var i = 0; i < 24 && !expandFocus.hasPrimaryFocus; i++) {
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
            await tester.pump();
          }
          expect(expandFocus.hasPrimaryFocus, isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pumpAndSettle();
          expect(inScreen, findsNothing);
          expect(expand, findsNothing);
          expect(collapse, findsOneWidget);
          final collapseSemantics = tester.getSemantics(
            find.bySemanticsLabel(l10n.collapseSidebar),
          );
          expect(collapseSemantics.flagsCollection.isExpanded, Tristate.isTrue);
          expect(collapseSemantics.rect.size, const Size.square(44));
          final collapseFocus = tester
              .widget<SidebarToggle>(find.byType(SidebarToggle))
              .focusNode!;
          expect(collapseFocus.hasPrimaryFocus, isTrue);

          await tester.sendKeyEvent(LogicalKeyboardKey.space);
          await tester.pumpAndSettle();
          expect(collapse, findsNothing);
          expect(inScreen, findsOneWidget);
          expect(expandFocus.hasPrimaryFocus, isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.space);
          await tester.pumpAndSettle();
          expect(collapseFocus.hasPrimaryFocus, isTrue);

          await tester.tap(collapse);
          await tester.pumpAndSettle();
          await tester.tapAt(tester.getTopLeft(expand) + const Offset(1, 1));
          await tester.pumpAndSettle();
          expect(inScreen, findsNothing);
          expect(expand, findsNothing);
          expect(collapse, findsOneWidget);

          if (screen != SearchScreen) {
            await tester.tap(collapse);
            await tester.pumpAndSettle();
            final routeBack = find.descendant(
              of: surface,
              matching: find.byType(BackButton),
            );
            expect(routeBack, findsOneWidget);
            await tester.tap(routeBack);
            await tester.pumpAndSettle();
            expect(surface, findsNothing);
            expect(find.byType(ChatScreen), findsOneWidget);
          }
        },
      );
    }
  }

  _testRoute('tablet chat keeps Expand in its header without a strip', (
    tester,
  ) async {
    await _mount(tester, '/');
    expect(tester.getSize(_strip).width, 0);
    expect(_stripToggle, findsNothing);
    expect(_expandToggles, findsOneWidget);
    expect(
      find.descendant(of: find.byType(ChatAppBar), matching: _expandToggles),
      findsOneWidget,
    );
  });

  for (final (name, screen, page) in <(String, Type, Widget)>[
    ('Settings', SettingsScreen, const SettingsScreen()),
    ('Sync', SyncSettingsScreen, const SyncSettingsScreen()),
    ('Projects', ProjectsScreen, const ProjectsScreen()),
    (
      'attachments',
      ImageGalleryScreen,
      const ImageGalleryScreen(conversationId: 42),
    ),
  ]) {
    _testRoute('tablet pushed $name page gets one Expand in the strip', (
      tester,
    ) async {
      await _mount(tester, '/');
      await _push(tester, page);
      expect(find.byType(screen), findsOneWidget);
      expect(_expandToggles, findsOneWidget);
      expect(_stripToggle, findsOneWidget);
      final pane = tester.getRect(find.byType(Scaffold).first);
      expect(
        tester.getRect(_strip),
        Rect.fromLTWH(
          pane.left,
          pane.top,
          WorkspaceExpandStrip.width,
          pane.height,
        ),
      );
      expect(
        tester.getRect(find.byType(screen)).left,
        pane.left + WorkspaceExpandStrip.width,
      );

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(screen), findsNothing);
      expect(find.byType(ChatScreen), findsOneWidget);
      expect(tester.getSize(_strip).width, 0);
      expect(
        find.descendant(of: find.byType(ChatAppBar), matching: _expandToggles),
        findsOneWidget,
      );
    });
  }

  _testRoute('tablet strip Expand shows the sidebar beside the pushed page', (
    tester,
  ) async {
    await _mount(tester, '/');
    await _push(tester, const SyncSettingsScreen());
    await _push(tester, const ProjectsScreen());
    expect(_expandToggles, findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(_stripToggle, findsOneWidget);

    await tester.tap(_stripToggle);
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byType(ChatSidebar)).width,
      AppLayout.sidebarSplit,
    );
    expect(tester.getSize(_strip).width, 0);
    expect(_expandToggles, findsNothing);
    expect(find.byType(SyncSettingsScreen), findsOneWidget);

    await tester.tap(find.byTooltip('Collapse sidebar'));
    await tester.pumpAndSettle();
    expect(_stripToggle, findsOneWidget);
    expect(find.byType(SyncSettingsScreen), findsOneWidget);
  });

  _testRoute('tablet dialog leaves the strip under it', (tester) async {
    await _mount(tester, '/');
    await _push(tester, const SyncSettingsScreen());
    unawaited(
      showDialog<void>(
        context: tester.element(find.byType(SyncSettingsScreen)),
        useRootNavigator: false,
        builder: (_) => const AlertDialog(title: Text('Over the page')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Over the page'), findsOneWidget);
    expect(tester.getSize(_strip).width, WorkspaceExpandStrip.width);
  });

  _testRoute('tablet Model Defaults picker opts out of the strip', (
    tester,
  ) async {
    await _mount(tester, '/');
    await _push(
      tester,
      const Scaffold(body: SingleChildScrollView(child: ChatSection())),
    );
    expect(_stripToggle, findsOneWidget);
    final section = find.byType(ChatSection);
    final l10n = AppLocalizations.of(tester.element(section))!;
    await tester.ensureVisible(find.text(l10n.modelDefaults));
    await tester.tap(find.text(l10n.modelDefaults));
    await tester.pumpAndSettle();
    expect(find.byType(ModelSelectionScreen), findsOneWidget);
    expect(tester.getSize(_strip).width, 0);
    expect(find.byType(SidebarToggle), findsNothing);
  });

  _testRoute('tablet QR scanner opts out of the strip', (tester) async {
    final actions = TestAddCodeActions();
    await _mount(
      tester,
      '/',
      extra: [
        addCodeControllerProvider.overrideWith2(
          (_) => AddCodeController((ref) => actions),
        ),
      ],
    );
    await _push(tester, const AddCodePage());
    expect(_stripToggle, findsOneWidget);
    final page = find.byType(AddCodePage);
    final l10n = AppLocalizations.of(tester.element(page))!;
    await tester.tap(find.text(l10n.addCodeScan));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(AddCodeScanner), findsOneWidget);
    expect(tester.getSize(_strip).width, 0);
    expect(find.byType(SidebarToggle), findsNothing);
    // The scanner bounds its camera start with a timer.
    await tester.pump(const Duration(seconds: 16));
  });

  _testRoute('tablet strip sits at the right edge in rtl', (tester) async {
    await _mount(tester, '/', locale: const Locale('ar'));
    await _push(tester, const SyncSettingsScreen());
    final pane = tester.getRect(find.byType(Scaffold).first);
    final strip = tester.getRect(_strip);
    expect(strip.right, pane.right);
    expect(strip.width, WorkspaceExpandStrip.width);
    expect(tester.getRect(find.byType(SyncSettingsScreen)).right, strip.left);

    final expandFocus = tester.widget<SidebarToggle>(_stripToggle).focusNode!;
    for (var i = 0; i < 24 && !expandFocus.hasPrimaryFocus; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    expect(expandFocus.hasPrimaryFocus, isTrue);
    // Expand precedes the page's own controls in traversal order.
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final back = find.descendant(
      of: find.byType(SyncSettingsScreen),
      matching: find.byType(BackButton),
    );
    expect(
      find.descendant(
        of: back,
        matching: find.byElementPredicate(
          (element) => element == primaryFocus!.context,
        ),
      ),
      findsOneWidget,
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(expandFocus.hasPrimaryFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(_expandToggles, findsNothing);
    final collapse = tester.widget<SidebarToggle>(find.byType(SidebarToggle));
    expect(collapse.expanded, isTrue);
    expect(collapse.focusNode!.hasPrimaryFocus, isTrue);
    expect(find.byType(SyncSettingsScreen), findsOneWidget);
  });
}

final _strip = find.byType(WorkspaceExpandStrip);
final _expandToggles = find.byWidgetPredicate(
  (widget) => widget is SidebarToggle && !widget.expanded,
);
final _stripToggle = find.descendant(of: _strip, matching: _expandToggles);

/// Pushes [page] the way the app's full-page push sites do.
Future<void> _push(WidgetTester tester, Widget page) async {
  final navigator = Navigator.of(
    tester.element(find.byType(ChatScreen, skipOffstage: false).first),
  );
  unawaited(navigator.push<void>(platformPageRoute(builder: (_) => page)));
  await tester.pumpAndSettle();
}

void _testRoute(String name, WidgetTesterCallback body) {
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

void _expectProjectsWithoutSidebar() {
  expect(find.byType(ProjectsScreen), findsOneWidget);
  expect(find.byType(ChatSidebar), findsNothing);
  expect(find.byType(SidebarToggle), findsNothing);
}

Future<GoRouter> _mount(
  WidgetTester tester,
  String path, {
  Locale locale = const Locale('en'),
  HermesRichTestFixture? hermes,
  List<Override> extra = const [],
}) async {
  await initTestPreferences(
    values: {
      'sidebar_manual_collapse_v1': true,
      HermesSimpleModeNoticeStore.storageKey: true,
    },
  );
  FlutterSecureStorage.setMockInitialValues({});
  PlatformUI.debugIsDesktopOverride = false;
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 800);
  final (:db, :overrides) = createTestOverrides();
  final tasks = FakeTasksRepository();
  final configuration = ProviderContainer();
  final startup =
      configuration.read(appRouterProvider).configuration.routes.single
          as ShellRoute;
  final router = GoRouter(initialLocation: path, routes: startup.routes);
  addTearDown(() async {
    router.dispose();
    configuration.dispose();
    tester.view.reset();
    PlatformUI.debugIsDesktopOverride = null;
    await db.close();
  });
  final chat =
      hermes?.conversation ??
      buildTestConversation(id: 42, title: 'Saved chat');
  final hermesProviders = hermes?.overrides.map((item) => item.origin).toSet();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        ...overrides.where(
          (item) => hermesProviders?.contains(item.origin) != true,
        ),
        if (hermes != null) ...[
          ...hermes.overrides,
          ...migrationManagementOverrides(
            MigrationRemote(),
            access: HermesManagementAccess.signedOut,
          ),
          hermesRelaySessionProvider.overrideWith((_) async => null),
          hermesNativeConversationAddressProvider(chat.id).overrideWithValue(
            const AsyncData(
              HermesConversationAddress(
                gatewayId: 'rich-gateway',
                rootChannelId: 'rich-channel',
                remoteConversationId: 'rich-channel',
              ),
            ),
          ),
          conversationAgentProfileProvider((
            chat.id,
            'rich-gateway',
          )).overrideWithValue(
            const AsyncData(
              AgentProfile(
                engine: AgentEngineKind.hermes,
                displayName: 'Hermes',
                state: AgentProfileState.approvalRequired,
                capabilities: AgentCapabilities.hermes,
              ),
            ),
          ),
        ],
        chatEngineCatalogProvider.overrideWith(
          (_) => Stream.value(const ChatEngineCatalog(agents: [])),
        ),
        ...streamOverrides(conversations: [chat], settled: true),
        ...taskOverrides(repository: tasks, now: DateTime(2026, 9, 28)),
        conversationProvider(chat.id).overrideWithValue(AsyncData(chat)),
        liveConversationProvider(chat.id).overrideWithValue(AsyncData(chat)),
        conversationSystemPromptProvider(
          chat.id,
        ).overrideWithValue(const AsyncData(null)),
        paginatedMessagesProvider(chat.id).overrideWithBuild(
          (_, _) => const PaginatedMessagesState(
            messages: [],
            hasMoreMessages: false,
          ),
        ),
        desktopViewerProvider.overrideWith((_, _) => null),
        ...extra,
      ],
      child: MaterialApp.router(
        routerConfig: router,
        theme: AppTheme.light,
        locale: locale,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: child!,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return router;
}
