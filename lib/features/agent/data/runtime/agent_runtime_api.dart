// SPDX-License-Identifier: MIT
import '../../../../core/database/database.dart' show Conversation;
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/cost/cost_reservation_ledger.dart';
import '../../../../services/privacy/ai_transfer_consent.dart';
import '../../../../services/privacy/ai_transfer_client_admission.dart'
    show AiTransferAdmissionFailure;
import '../../../models/data/repositories/model_repository.dart';
import '../../domain/runtime/runtime_route.dart';
import '../../domain/runtime/turn_event.dart';

class RuntimeAttachmentInput {
  const RuntimeAttachmentInput({
    required this.sourcePath,
    required this.fileName,
    required this.mimeType,
    required this.sizeBytes,
    required this.isImage,
  });
  final String sourcePath;
  final String fileName;
  final String mimeType;
  final int sizeBytes;
  final bool isImage;
}

sealed class RuntimeCommand {
  const RuntimeCommand();
}

final class RuntimeLearnCommand extends RuntimeCommand {
  const RuntimeLearnCommand(this.topicOrUrl);
  final String topicOrUrl;
}

final class RuntimeRefineCommand extends RuntimeCommand {
  const RuntimeRefineCommand(this.focus);
  final String? focus;
}

final class RuntimeSkillCommand extends RuntimeCommand {
  const RuntimeSkillCommand(this.skillName, this.args);
  final String skillName;
  final String args;
}

final class RuntimePersonalityCommand extends RuntimeCommand {
  const RuntimePersonalityCommand(this.name);
  final String? name;
}

class RuntimeSendRequest {
  const RuntimeSendRequest({
    required this.conversationId,
    required this.isNewConversation,
    required this.text,
    this.attachments = const [],
    required this.model,
    required this.identity,
    this.transferOperation,
    this.command,
    this.preloadSkills = const [],
    this.existingUserMessageId,
    this.adoptExistingUserMessage = false,
    this.admissionReservation,
    this.plainWebSearch = false,
  }) : assert(!adoptExistingUserMessage || existingUserMessageId != null);
  final int conversationId;
  final bool isNewConversation;
  final String text;
  final List<RuntimeAttachmentInput> attachments;
  final UnifiedModel model;
  final LocalDataIdentity identity;
  final AiTransferConsentOperation? transferOperation;
  final RuntimeCommand? command;
  final List<String> preloadSkills;
  final int? existingUserMessageId;

  /// A durable audio handoff adopts its saved row without replacing a suffix.
  final bool adoptExistingUserMessage;

  /// Ownership passes to startup, then to the run token on acceptance.
  final GenerationAdmissionReservation? admissionReservation;

  /// Asks a tool-less (plain path) OpenRouter turn to use the legacy
  /// `plugins:[{id:'web'}]` search. Ignored when the turn has tools, which
  /// search through the provider's server tool instead.
  final bool plainWebSearch;
}

enum RuntimeSendStatus {
  started,
  queuedAsSteer,
  blockedBudget,
  blockedConsent,
  unsupportedModel,
  serviceUnavailable,
  persistenceFailed,
}

class RuntimeSendResult {
  const RuntimeSendResult({
    required this.status,
    this.userMessageId,
    this.assistantMessageId,
    this.runSyncId,
    this.admissionFailure,
  });
  final AiTransferAdmissionFailure? admissionFailure;
  final RuntimeSendStatus status;
  final int? userMessageId;
  final int? assistantMessageId;
  final String? runSyncId;
}

class RuntimeTurnState {
  const RuntimeTurnState({
    required this.conversationId,
    required this.active,
    this.runSyncId,
    this.runId,
    this.streamingText,
    this.reasoningText,
    this.activeToolNames = const [],
    this.lastStopReason,
    this.serverToolQueries = const [],
  });
  final int conversationId;
  final bool active;
  final String? runSyncId;
  final int? runId;
  final String? streamingText;
  final String? reasoningText;
  final List<String> activeToolNames;
  final TurnStopReason? lastStopReason;
  final List<String> serverToolQueries;
}

abstract interface class AgentRuntimeFacade {
  RuntimeRoute routeFor({
    required Conversation? conversation,
    required UnifiedModel model,
  });
  Future<RuntimeSendResult> send(RuntimeSendRequest request);
  Future<bool> steer({
    required int conversationId,
    required String text,
    required LocalDataIdentity identity,
    bool plainWebSearch = false,
  });
  Future<void> stop(int conversationId);
  Future<RuntimeSendResult> resumeInterrupted(
    int conversationId, {
    required LocalDataIdentity identity,
    AiTransferConsentOperation? transferOperation,
  });
  bool isTurnActive(int conversationId);
  Stream<RuntimeTurnState> watchTurn(int conversationId);
  Future<void> reconcileAtStartup();
}
