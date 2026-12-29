// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'dart:async';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';
import '../../helpers/agent_home_fixtures.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' show ConversationKind;
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/widgets/agent_chats_filter_widgets.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_actions.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_gateway_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../helpers/design_golden_harness.dart';
import '../../helpers/open_rail_golden_harness.dart' show pumpOpenRailGolden;
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));
  _filterGoldens();
  for (final brightness in Brightness.values) {
    for (final device in DesignGoldenFormFactor.values) {
      for (final scene in [
        'home',
        'empty',
        'delete',
        'delete_last',
        'settings',
      ]) {
        testWidgets('$scene ${brightness.name} ${device.name}', (tester) async {
          prepareDesignGoldenViewport(tester, device);
          final (:overrides, :db) = createTestOverrides();
          addTearDown(db.close);
          final now = DateTime(2026, 7, 14, 18);
          final chats = scene == 'empty'
              ? <Conversation>[]
              : List.generate(
                  25,
                  (i) => buildTestConversation(
                    id: i + 1,
                    title:
                        'Conversation ${i + 1} — Research notes and next steps',
                    updatedAt: now.subtract(Duration(minutes: i * 10)),
                  ),
                );
          var dialogShown = false;
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: device,
            tickerModeEnabled: true,
            overrides: [
              ...overrides,
              cachedAgentProfilesProvider.overrideWithValue(const {}),
              ...streamOverrides(
                conversations: chats,
                conversationsWithoutFolder: chats,
                settled: true,
              ),
              chatNowProvider.overrideWithValue(now),
              chatEngineCatalogProvider.overrideWith(
                (_) => Stream.value(
                  ChatEngineCatalog(
                    agents: scene == 'empty'
                        ? fixtureAgents.take(1).toList()
                        : fixtureAgents,
                  ),
                ),
              ),
            ],
            home: Builder(
              builder: (context) {
                final l = AppLocalizations.of(context)!;
                if (scene.startsWith('delete')) {
                  if (!dialogShown) {
                    dialogShown = true;
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      unawaited(
                        showAppDialog<void>(
                          context: context,
                          builder: (_) => AppDialog(
                            title: l.hermesDeleteChatTitle,
                            body: AgentDeleteChatBody(
                              agent: fixtureAgents.first.label,
                              lastWithoutNew: scene == 'delete_last',
                            ),
                            actions: [
                              AppDialogButton(
                                variant: AppDialogButtonVariant.ghost,
                                label: l.cancel,
                                onPressed: () {},
                              ),
                              AppDialogButton(
                                variant: AppDialogButtonVariant.destructive,
                                label: l.delete,
                                onPressed: () {},
                              ),
                            ],
                          ),
                        ),
                      );
                    });
                  }
                  return Scaffold(backgroundColor: context.chroma.canvas);
                }
                if (scene == 'settings') {
                  return Scaffold(
                    backgroundColor: context.chroma.canvas,
                    body: SingleChildScrollView(
                      child: HermesGatewaySection(
                        gateway: HermesManagementGatewayRow(
                          gatewayId: 'hermes',
                          availability:
                              HermesManagementGatewayAvailability.available,
                          connected: true,
                          serverCreatedAt: DateTime.utc(2026, 7, 1),
                          recoveryBlocked: false,
                          channels: const [],
                        ),
                        label: fixtureAgents.first.label,
                        freshness: HermesTopologyFreshness.freshRemote,
                        enabled: true,
                        busy: false,
                        onRevokeGateway: () {},
                      ),
                    ),
                  );
                }
                if (!device.isDesktop) return const ConversationsListScreen();
                return Scaffold(
                  backgroundColor: context.chroma.canvas,
                  body: Row(
                    children: [
                      SizedBox(
                        width: 280,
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
                      ),
                      const Expanded(child: SizedBox()),
                    ],
                  ),
                );
              },
            ),
          );
          await tester.pumpAndSettle();
          if (scene == 'home' || scene == 'empty') {
            expect(find.text(fixtureAgents.first.label), findsOneWidget);
          }
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile(
              'goldens/agents_${scene}_${brightness.name}_${device.name}.png',
            ),
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(milliseconds: 1));
        });
      }
    }
  }
}

const _agent = ChatAgentEngine(
  engine: HermesEngine(gatewayId: 'field'),
  label: 'Hermes',
  availability: ConversationListAvailability.available,
  canCreateDraft: true,
);
const _catalog = [
  _agent,
  ChatAgentEngine(
    engine: HermesEngine(gatewayId: 'starlight'),
    label: 'Starlight',
    availability: ConversationListAvailability.unavailable,
    canCreateDraft: false,
  ),
  ChatAgentEngine(
    engine: HermesEngine(gatewayId: 'linden'),
    label: 'Linden — Almanac and specimen index for the North Garden',
    availability: ConversationListAvailability.available,
    canCreateDraft: true,
  ),
];

List<ConversationListItem> _projectedChats(DateTime now) => [
  for (var i = 0; i < 25; i++)
    ConversationListItem(
      localConversationId: i + 1,
      kind: ConversationKind.hermesRelay,
      title: 'Field journal ${i + 1}',
      engineLabel:
          _catalog[i < 8
                  ? 0
                  : i.isEven
                  ? 1
                  : 2]
              .label,
      agentGatewayId:
          _catalog[i < 8
                  ? 0
                  : i.isEven
                  ? 1
                  : 2]
              .engine
              .gatewayId,
      activityAt: now.subtract(Duration(minutes: i * 10)),
      createdAt: now.subtract(Duration(minutes: i * 10)),
      preview: 'Juniper and pine observations',
      unread: i.isEven,
      archived: false,
      availability: ConversationListAvailability.available,
      origin: ConversationListOrigin.user,
      pendingMutation: null,
    ),
];

void _filterGoldens() {
  for (final brightness in Brightness.values) {
    for (final device in DesignGoldenFormFactor.values) {
      _agentFilterGolden(brightness, device);
      for (final scene in ['eight', 'zero', 'legacy']) {
        _agentFilterGolden(brightness, device, scene: scene);
      }
    }
  }
  _agentFilterGolden(
    Brightness.light,
    DesignGoldenFormFactor.mobile,
    locale: const Locale('ar'),
  );
  _agentFilterGolden(
    Brightness.dark,
    DesignGoldenFormFactor.mobile,
    scene: 'empty',
  );
  _agentFilterGolden(
    Brightness.light,
    DesignGoldenFormFactor.desktop,
    scene: 'menu',
  );
}

void _agentFilterGolden(
  Brightness brightness,
  DesignGoldenFormFactor device, {
  String scene = 'active',
  Locale locale = const Locale('en'),
}) {
  final name =
      'agent_chats_${scene}_${brightness.name}_${device.name}'
      '${locale.languageCode == 'ar' ? '_ar' : ''}';
  testWidgets(name, (tester) async {
    prepareDesignGoldenViewport(tester, device);
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final now = DateTime(2026, 7, 14, 18);
    final full = _projectedChats(now);
    var rows = scene == 'zero' ? full.skip(8).toList() : full;
    final controller = scene == 'legacy'
        ? const ChatAgentEngine(
            engine: HermesEngine(gatewayId: 'field'),
            label: 'Hermes',
            availability: ConversationListAvailability.unavailable,
            canCreateDraft: false,
          )
        : _agent;
    final settings = ['eight', 'zero', 'legacy'].contains(scene);
    SidebarFilter sidebarFilter = const SidebarAllChats();
    final fixtureOverrides = [
      ...overrides,
      cachedAgentProfilesProvider.overrideWithValue(const {}),
      ...streamOverrides(
        conversations: const [],
        conversationsWithoutFolder: const [],
        settled: true,
        visibleItems: () => rows,
      ),
      chatNowProvider.overrideWithValue(now),
      chatEngineCatalogProvider.overrideWith(
        (_) => Stream.value(
          ChatEngineCatalog(agents: [controller, ..._catalog.skip(1)]),
        ),
      ),
    ];
    final home = settings
        ? Builder(
            builder: (context) => Scaffold(
              backgroundColor: context.chroma.canvas,
              body: SingleChildScrollView(
                child: HermesGatewaySection(
                  gateway: HermesManagementGatewayRow(
                    gatewayId: 'field',
                    availability: HermesManagementGatewayAvailability.available,
                    connected: true,
                    serverCreatedAt: DateTime.utc(2026, 7, 1),
                    recoveryBlocked: false,
                    channels: const [],
                  ),
                  label: controller.label,
                  freshness: HermesTopologyFreshness.freshRemote,
                  enabled: true,
                  busy: false,
                  onRevokeGateway: () {},
                ),
              ),
            ),
          )
        : device.isDesktop
        ? StatefulBuilder(
            builder: (context, setState) => Scaffold(
              backgroundColor: context.chroma.canvas,
              body: Align(
                alignment: AlignmentDirectional.centerStart,
                child: SizedBox(
                  width: 280,
                  child: ChatSidebar(
                    selectedConversationId: null,
                    filter: sidebarFilter,
                    onSelectConversation: (_) {},
                    onNewChat: () {},
                    onOpenSearch: () {},
                    onOpenSettings: () {},
                    onOpenSyncSettings: () {},
                    onFilterChanged: (filter) =>
                        setState(() => sidebarFilter = filter),
                  ),
                ),
              ),
            ),
          )
        : const ConversationsListScreen();
    if (locale.languageCode == 'ar') {
      await pumpOpenRailGolden(
        tester,
        home: home,
        brightness: brightness,
        locale: locale,
        textDirection: TextDirection.rtl,
        overrides: fixtureOverrides,
      );
    } else {
      await pumpDesignGolden(
        tester,
        home: home,
        brightness: brightness,
        formFactor: device,
        tickerModeEnabled: true,
        overrides: fixtureOverrides,
      );
    }
    await tester.pumpAndSettle();
    if (settings) {
      final action = tester.widget<SettingsRow>(
        find.byKey(const ValueKey('agent-chats-field')),
      );
      expect(action.enabled, scene != 'zero');
      expect(action.subtitle, scene == 'zero' ? 'No chats yet' : '8 chats');
      if (scene == 'legacy') {
        expect(
          tester
              .widget<SettingsRow>(
                find.byKey(const ValueKey('agent-new-chat-field')),
              )
              .enabled,
          isFalse,
        );
      }
    } else {
      if (device.isDesktop) {
        await tester.tap(
          find.byKey(const ValueKey('home-agent-field')),
          buttons: kSecondaryMouseButton,
        );
      } else {
        await tester.longPress(find.byKey(const ValueKey('home-agent-field')));
      }
      await tester.pumpAndSettle();
      if (scene != 'menu') {
        final strings = AppLocalizations.of(
          tester.element(find.byType(Scaffold).first),
        )!;
        final action = find.text(strings.agentShowChats);
        await tester.tap(action);
        await tester.pumpAndSettle();
        expect(find.byType(AgentChatsHeader), findsOneWidget);
        if (scene == 'active') {
          await tester.ensureVisible(
            find.byKey(const ValueKey('home-agent-field'), skipOffstage: false),
          );
          await tester.pumpAndSettle();
        }
        if (scene == 'empty') {
          final container = ProviderScope.containerOf(
            tester.element(find.byType(ConversationsListScreen)),
          );
          rows = full.skip(8).toList();
          container.invalidate(visibleConversationListViewProvider);
          await tester.pumpAndSettle();
          expect(
            find.text(strings.agentChatsEmpty(_agent.label)),
            findsOneWidget,
          );
        }
      }
    }
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/$name.png'),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });
}
