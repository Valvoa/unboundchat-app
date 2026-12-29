// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';

// Representative fixtures, not live catalog availability.
const agents = ChatEngineCatalog(
  agents: [
    ChatAgentEngine(
      engine: HermesEngine(gatewayId: 'hermes-long'),
      label: 'Hermes household research and weekend planning agent',
      availability: ConversationListAvailability.available,
      canCreateDraft: true,
    ),
    ChatAgentEngine(
      engine: HermesEngine(
        gatewayId: 'openclaw-long',
        kind: AgentEngineKind.openclaw,
      ),
      label: 'OpenClaw studio projects and scheduled reminders agent',
      availability: ConversationListAvailability.unavailable,
      canCreateDraft: false,
    ),
  ],
);
