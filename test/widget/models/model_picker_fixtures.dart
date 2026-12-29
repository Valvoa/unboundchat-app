// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/domain/engine_ref.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_engine_ports.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/presentation/screens/model_selection_screen.dart';
import '../../helpers/test_models.dart';

// Representative fixtures. These do not assert live agent/model availability.
const pickerAgents = ChatEngineCatalog(
  agents: [
    ChatAgentEngine(
      engine: HermesEngine(gatewayId: 'home'),
      label: 'Home agent',
      availability: ConversationListAvailability.available,
      canCreateDraft: true,
    ),
    ChatAgentEngine(
      engine: HermesEngine(gatewayId: 'travel'),
      label: 'Family travel and weekend planning',
      availability: ConversationListAvailability.available,
      canCreateDraft: true,
    ),
    ChatAgentEngine(
      engine: HermesEngine(gatewayId: 'garden'),
      label: 'Garden agent',
      availability: ConversationListAvailability.unavailable,
      canCreateDraft: false,
    ),
  ],
);

final pickerModels = [
  ...testModels,
  for (var i = 0; i < 240; i++)
    UnifiedModel(
      id: 'representative/model-$i',
      name: 'Representative reasoning model ${i + 1}',
      provider: ApiProviderType.openRouter,
      contextLength: 128000,
      supportsTools: true,
      supportsVision: i.isEven,
      supportsReasoning: true,
      promptPricing: .000001,
      completionPricing: .000002,
    ),
];

class PickerLaunch extends StatelessWidget {
  const PickerLaunch({super.key});
  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: context.chroma.canvas,
    body: Center(
      child: TextButton(
        onPressed: () {
          Navigator.of(context).push<Object>(
            PageRouteBuilder(
              opaque: !AppLayoutClass.of(context).isSplit,
              barrierColor: AppLayoutClass.of(context).isSplit
                  ? context.chroma.scrim
                  : null,
              pageBuilder: (_, _, _) =>
                  const ModelSelectionScreen(includeAgents: true),
            ),
          );
        },
        child: const Text('Open picker'),
      ),
    ),
  );
}
