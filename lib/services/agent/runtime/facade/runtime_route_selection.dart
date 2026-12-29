// SPDX-License-Identifier: MIT
import '../../../../core/database/database.dart' show Conversation;
import '../../../../core/database/tables.dart' show ConversationKind;
import '../../../../features/agent/domain/runtime/runtime_route.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../contracts/model_call.dart';

/// Chooses the visible route from the conversation and installed model surface.
RuntimeRoute selectAgentRuntimeRoute({
  required Conversation? conversation,
  required UnifiedModel model,
  required ModelCapabilityProfile Function() profile,
}) {
  if (conversation?.kind == ConversationKind.hermesRelay) {
    return RuntimeRoute.hermesRelay;
  }
  if (model.supportsImageGeneration) {
    return RuntimeRoute.imageGenerationLegacy;
  }
  return profile().supportsTools ? RuntimeRoute.v2Agent : RuntimeRoute.v2Plain;
}
