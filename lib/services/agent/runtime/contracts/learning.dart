// SPDX-License-Identifier: MIT
import '../../../../features/agent/domain/runtime/learning_receipt.dart';
import 'prompt_types.dart';
import 'turn_types.dart';

enum LearningJobKind {
  memoryReview,
  skillReview,
  combinedReview,
  refine,
  curatorDeterministic,
  curatorLlm,
}

abstract interface class LearningCoordinator {
  Future<void> onTurnFinished({
    required RuntimeTurnScope turn,
    required TurnOutcome outcome,
    required FrozenPrompt prompt,
  });
  Future<void> cancelForConversation(int conversationId);
  Future<void> resumePendingJobs();
  Future<LearningReceipt> refine({required int conversationId, String? focus});
  Future<void> maybeRunCurator({required DateTime now});
  Stream<List<LearningReceipt>> watchReceipts(int conversationId);
  Future<void> undo(LearningReceipt receipt, LearningAction action);
  Future<void> approveProposal(LearningReceipt receipt, LearningAction action);
}
