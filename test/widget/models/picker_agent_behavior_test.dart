// SPDX-License-Identifier: MIT
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import 'package:unboundchat/features/chat/data/providers/conversation_list_provider.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_port_bindings.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_gateway_section.dart';
import 'package:unboundchat/features/hermes/agent_display_name_provider.dart';
import 'package:unboundchat/features/models/data/providers/model_settings_provider.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_picker_agents.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/hermes_send_fixture.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
    FlutterSecureStorage.setMockInitialValues({
      'unboundchat.guest.e2e_gateways_v1': jsonEncode({
        'gw-gateway': {
          'mode': 'e2e_v1',
          'url': 'wss://mailbox.example/e2e/v1',
          'routing': 'hosted',
        },
      }),
    });
  });
  testWidgets('paired identity uses the existing picker loading state', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          pendingAgentEngineProfilesProvider.overrideWithValue(true),
          chatEngineCatalogProvider.overrideWith(
            (ref) => Stream.value(
              const ChatEngineCatalog(
                agents: [
                  ChatAgentEngine(
                    engine: HermesEngine(gatewayId: 'gw-gateway'),
                    label: 'Hermes',
                    availability: ConversationListAvailability.available,
                    canCreateDraft: true,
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
    await tester.pump();
    expect(find.byType(ModelPickerAgentRow), findsNothing);
    expect(find.textContaining('Hermes'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.macOS,
    TargetPlatform.linux,
  ]) {
    testWidgets(
      'rename reaches picker, settings, header and list on ${platform.name}',
      (tester) async {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        try {
          final setup = createTestOverrides();
          final db = setup.db;
          addTearDown(db.close);
          final binding = await DriftHermesMessengerRepository(db).bindChannel(
            gatewayId: 'gw-gateway',
            localDeviceId: 'device',
            channelId: 'channel',
            displayName: 'Chat',
          );
          await db
              .into(db.messages)
              .insert(
                MessagesCompanion.insert(
                  conversationId: binding.conversationId,
                  role: MessageRole.assistant,
                  content: 'Saved reply',
                  status: MessageStatus.sent,
                ),
              );
          final scope = ProviderContainer(
            overrides: [
              ...setup.overrides,
              cachedAgentProfilesProvider.overrideWithValue(const {
                'gw-gateway': AgentProfile.hermesDefaults,
              }),
              // Exercise saved labels offline without starting a live runtime.
              e2eUsableGatewayIdsProvider.overrideWithValue(const {}),
              hermesConversationThreadsNegotiatedProvider.overrideWithValue(
                true,
              ),
              hermesRelaySessionProvider.overrideWith((_) async => null),
              hermesAndroidFcmBridgeProvider.overrideWithValue(null),
              hermesIosApnsBridgeProvider.overrideWithValue(null),
            ],
          );
          addTearDown(scope.dispose);
          // Keep the real data catalog and projection. Only backend discovery is
          // replaced by the standard fixture; labels still come from saved rows.
          await scope.read(modelSettingsProvider.notifier).waitForResolution();
          Widget subject() => UncontrolledProviderScope(
            container: scope,
            child: MaterialApp(
              theme: AppTheme.light,
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) {
                    final rows =
                        ref
                            .watch(availableConversationEnginesProvider)
                            .asData
                            ?.value ??
                        [];
                    final catalog = ref
                        .watch(boundChatEngineCatalogProvider)
                        .asData
                        ?.value;
                    final agent = catalog?.agents.firstOrNull;
                    final labels = ref.watch(agentDisplayNamesProvider);
                    final header = ref
                        .watch(
                          hermesConversationEngineLabelProvider(
                            binding.conversationId,
                          ),
                        )
                        .asData
                        ?.value;
                    return Column(
                      children: [
                        if (header != null) Text(header),
                        if (agent != null)
                          ModelPickerAgentRow(
                            agent: agent,
                            enabled: true,
                            onSelected: (_) {},
                          ),
                        if (rows.isNotEmpty)
                          HermesGatewaySection(
                            gateway: HermesManagementGatewayRow(
                              gatewayId: 'gw-gateway',
                              connected: true,
                              serverCreatedAt: null,
                              availability:
                                  HermesManagementGatewayAvailability.available,
                              recoveryBlocked: false,
                              channels: const [],
                            ),
                            label: labels['gw-gateway'] ?? 'Hermes',
                            freshness: HermesTopologyFreshness.freshRemote,
                            enabled: true,
                            busy: false,
                            onRevokeGateway: () {},
                          ),
                      ],
                    );
                  },
                ),
              ),
            ),
          );
          await tester.pumpWidget(subject());
          await settleHermesSend(tester);
          await tester.pumpAndSettle();
          final active = ProviderScope.containerOf(
            tester.element(find.byType(ModelPickerAgentRow)),
          );
          final settings = active.read(modelSettingsProvider.notifier);
          await tester.tap(
            find.byKey(const ValueKey('engine-agent-rename-gw-gateway')),
          );
          await tester.pumpAndSettle();
          await tester.enterText(
            find.byKey(const ValueKey('agent-rename-field')),
            'Private agent',
          );
          await tester.tap(find.text('Save'));
          await tester.pumpAndSettle();
          await settleHermesSend(tester);
          expect(find.text('Private agent'), findsNWidgets(3));
          expect(find.text('PRIVATE AGENT'), findsOneWidget);
          expect(
            (await tester.runAsync(
              () => active.read(availableConversationEnginesProvider.future),
            ))!.first.label,
            'Private agent',
          );
          expect(
            await tester.runAsync(
              () => active.read(
                hermesConversationEngineLabelProvider(
                  binding.conversationId,
                ).future,
              ),
            ),
            'Private agent',
          );
          final rows = (await tester.runAsync(
            () => ConversationListProjection(
              db,
            ).watch(agentLabels: active.read(agentDisplayNamesProvider)).first,
          ))!;
          expect(rows.single.engineLabel, 'Private agent');
          await tester.tap(
            find.byKey(const ValueKey('hermes-gateway-actions-gw-gateway')),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('Rename'));
          await tester.pumpAndSettle();
          await tester.enterText(
            find.byKey(const ValueKey('agent-rename-field')),
            '',
          );
          await tester.tap(find.text('Save'));
          await tester.pumpAndSettle();
          expect(settings.agentPreferences.name('gw-gateway'), isNull);
          expect(find.text('Private agent'), findsNothing);
          await tester.pumpWidget(const SizedBox.shrink());
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  }
}
