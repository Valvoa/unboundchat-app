// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/navigation/app_router.dart';
import 'package:unboundchat/core/navigation/app_routes.dart';
import 'package:unboundchat/features/byoc/data/agent_setup_policy.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/system_prompt_selector.dart';
import 'package:unboundchat/features/desktop_takeover/application/desktop_viewer_providers.dart';
import 'package:unboundchat/features/hermes/data/hermes_simple_mode_notice_store.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_management_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/api_key_setup_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/desktop_settings_shell.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/free_tier/free_tier_providers.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';
import '../tasks/tasks_test_support.dart';

const _savedAgent = ChatAgentEngine(
  engine: HermesEngine(gatewayId: 'saved-gateway'),
  label: 'Saved agent',
  availability: ConversationListAvailability.available,
  canCreateDraft: true,
);

/// New chat in the split layout (macOS always, wide iPad) follows the same
/// agent-only rule as the phone list: an Apple build never offers a key form.
void main() {
  _testNewChat(
    'Apple New chat without a saved agent opens Agents, not the key form',
    (tester) async {
      final router = await _mount(
        tester,
        agentSetupOffered: false,
        canSend: false,
      );
      await _tapNewChat(tester);

      expect(find.byType(HermesManagementScreen), findsOneWidget);
      expect(find.byType(DesktopSettingsShell), findsNothing);
      expect(find.byType(ApiKeySetupScreen), findsNothing);
      expect(_path(router), isNot(NewChatRoute.path));
    },
  );

  _testNewChat(
    'Apple New chat with a usable key but no saved agent still opens Agents',
    (tester) async {
      final router = await _mount(
        tester,
        agentSetupOffered: false,
        canSend: true,
      );
      await _tapNewChat(tester);

      expect(find.byType(HermesManagementScreen), findsOneWidget);
      expect(find.byType(DesktopSettingsShell), findsNothing);
      expect(_path(router), isNot(NewChatRoute.path));
    },
  );

  _testNewChat('Apple New chat with a saved agent opens a new chat directly', (
    tester,
  ) async {
    final router = await _mount(
      tester,
      agentSetupOffered: false,
      canSend: false,
      agents: const [_savedAgent],
    );
    await _tapNewChat(tester);

    expect(find.byType(HermesManagementScreen), findsNothing);
    expect(find.byType(DesktopSettingsShell), findsNothing);
    expect(find.byType(ApiKeySetupScreen), findsNothing);
    expect(_path(router), NewChatRoute.path);
  });

  _testNewChat(
    'non-Apple New chat without a key or agent keeps the key setup',
    (tester) async {
      final router = await _mount(
        tester,
        agentSetupOffered: true,
        canSend: false,
      );
      await _tapNewChat(tester);

      expect(find.byType(DesktopSettingsShell), findsOneWidget);
      expect(find.byType(ApiKeySetupScreen), findsOneWidget);
      expect(find.byType(HermesManagementScreen), findsNothing);
      expect(_path(router), isNot(NewChatRoute.path));
    },
  );
}

void _testNewChat(String name, WidgetTesterCallback body) {
  testWidgets(name, (tester) async {
    try {
      await body(tester);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    }
  });
}

String _path(GoRouter router) =>
    router.routerDelegate.currentConfiguration.uri.path;

Future<void> _tapNewChat(WidgetTester tester) async {
  final sidebar = find.byType(ChatSidebar);
  final l10n = AppLocalizations.of(tester.element(sidebar))!;
  await tester.tap(
    find.descendant(of: sidebar, matching: find.text(l10n.newChat)),
  );
  await tester.pumpAndSettle();
}

Future<GoRouter> _mount(
  WidgetTester tester, {
  required bool agentSetupOffered,
  required bool canSend,
  List<ChatAgentEngine> agents = const [],
}) async {
  await initTestPreferences(
    values: {
      'sidebar_manual_collapse_v1': false,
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
  final chat = buildTestConversation(id: 42, title: 'Saved chat');
  final router = GoRouter(
    initialLocation: '/chat/${chat.id}',
    routes: startup.routes,
  );
  addTearDown(() async {
    router.dispose();
    configuration.dispose();
    tester.view.reset();
    PlatformUI.debugIsDesktopOverride = null;
    await db.close();
  });
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        ...overrides.where(
          (item) => item.origin != canSendMessagesProvider.origin,
        ),
        agentSetupOfferedProvider.overrideWithValue(agentSetupOffered),
        canSendMessagesProvider.overrideWith((_) async => canSend),
        chatEngineCatalogProvider.overrideWith(
          (_) => Stream.value(ChatEngineCatalog(agents: agents)),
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
      ],
      child: MaterialApp.router(
        routerConfig: router,
        theme: AppTheme.light,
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
