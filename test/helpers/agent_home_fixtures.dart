// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';

const fixtureAgents = [
  ChatAgentEngine(
    engine: HermesEngine(gatewayId: 'hermes'),
    label: 'Hermes — Research and weekly planning assistant',
    availability: ConversationListAvailability.available,
    canCreateDraft: true,
  ),
  ChatAgentEngine(
    engine: HermesEngine(gatewayId: 'claw', kind: AgentEngineKind.openclaw),
    label: 'OpenClaw — Studio operations and reminders',
    availability: ConversationListAvailability.unavailable,
    canCreateDraft: false,
  ),
];
