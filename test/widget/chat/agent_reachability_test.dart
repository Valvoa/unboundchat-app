// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_header.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_status_pulse.dart';
import 'package:unboundchat/features/e2e/presentation/widgets/agent_identity_scope.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_gateway_section.dart';
import 'package:unboundchat/features/models/presentation/providers/picker_agent_prefs.dart';
import 'package:unboundchat/features/models/presentation/widgets/model_picker_agents.dart';

import '../../helpers/test_app.dart';

class _Favorites extends PickerFavoriteAgents {
  @override
  Set<String> build() => {};
}

void main() {
  setUp(initTestPreferences);
  for (final state in AgentProfileState.values) {
    testWidgets('$state overrides mailbox status on all three surfaces', (
      tester,
    ) async {
      final profile = AgentProfile(
        engine: AgentEngineKind.openclaw,
        state: state,
        approvalRequestId: state == AgentProfileState.approvalRequired
            ? 'req'
            : null,
        capabilities: AgentCapabilities.openclaw,
      );
      final connection = ValueNotifier<({bool? connected, bool catchingUp})>((
        connected: true,
        catchingUp: false,
      ));
      addTearDown(connection.dispose);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            agentProfileProvider('gw-studio').overrideWithValue(profile),
            pickerFavoriteAgentsProvider.overrideWith(_Favorites.new),
          ],
          child: Scaffold(
            body: Column(
              children: [
                AgentIdentityScope(
                  profile: profile,
                  name: 'studio',
                  child: HermesChatHeader(
                    title: 'Chat',
                    connected: true,
                    connectionListenable: connection,
                    availabilityLabel: 'Available',
                  ),
                ),
                HermesGatewayHead(
                  gatewayId: 'gw-studio',
                  profile: profile,
                  connected: true,
                  statusLabel: 'Connected',
                  label: 'studio',
                  freshness: HermesTopologyFreshness.freshRemote,
                  checking: false,
                  canRevoke: false,
                  showActions: false,
                ),
                ModelPickerAgentRow(
                  agent: const ChatAgentEngine(
                    engine: HermesEngine(
                      gatewayId: 'gw-studio',
                      kind: AgentEngineKind.openclaw,
                    ),
                    label: 'studio',
                    availability: ConversationListAvailability.available,
                    canCreateDraft: true,
                  ),
                  enabled: true,
                  onSelected: (_) {},
                ),
              ],
            ),
          ),
        ),
      );
      if (state == AgentProfileState.unreachable) {
        expect(find.text('Not Connected'), findsOneWidget);
        expect(find.text('OpenClaw · Not Connected'), findsOneWidget);
        expect(find.text('OpenClaw · Offline'), findsOneWidget);
        for (final pulse in tester.widgetList<HermesStatusPulse>(
          find.byType(HermesStatusPulse),
        )) {
          expect(pulse.connected, isFalse);
          expect(pulse.pulsing, isFalse);
        }
        connection.value = (connected: true, catchingUp: true);
        await tester.pump();
        expect(find.text('Not Connected'), findsOneWidget);
      } else if (state == AgentProfileState.approvalRequired) {
        expect(find.text('Waiting for your approval'), findsOneWidget);
        expect(
          find.text('OpenClaw · Waiting for your approval'),
          findsNWidgets(2),
        );
      } else {
        expect(find.text('Available'), findsOneWidget);
        expect(find.text('OpenClaw · Connected'), findsOneWidget);
        expect(find.text('OpenClaw · Available'), findsOneWidget);
      }
    });
  }
}
