// SPDX-License-Identifier: MIT
import '../../../services/e2e/agent_profile.dart' show AgentEngineKind;

export '../../../services/e2e/agent_profile.dart' show AgentEngineKind;

/// The engine that owns a conversation; changing it starts a new conversation.
sealed class EngineRef {
  const EngineRef();
}

/// One enrolled server and Hermes profile, never a model-provider alias.
final class HermesEngine extends EngineRef {
  const HermesEngine({
    required this.gatewayId,
    this.kind = AgentEngineKind.hermes,
  });
  final String gatewayId;
  final AgentEngineKind kind;
  @override
  bool operator ==(Object other) =>
      other is HermesEngine && gatewayId == other.gatewayId;
  @override
  int get hashCode => Object.hash(HermesEngine, gatewayId);
}

/// A model reached through the app's existing bring-your-own-key runtime.
final class ByokEngine extends EngineRef {
  const ByokEngine({required this.providerId, required this.modelId});
  final String providerId;
  final String modelId;
  @override
  bool operator ==(Object other) =>
      other is ByokEngine &&
      providerId == other.providerId &&
      modelId == other.modelId;
  @override
  int get hashCode => Object.hash(ByokEngine, providerId, modelId);
}
