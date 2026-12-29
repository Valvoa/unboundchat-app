// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData;
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:unboundchat/core/database/database.dart' show Conversation;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/providers/agent_browser_live_state_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_child_permission_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/runtime/learning_receipt.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_route.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_learning_receipts.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';

/// Provider overrides for rendering one v2 run (id 41, conversation 7).
List<Override> runtimeActivityOverrides({
  required List<SessionMessage> rows,
  RuntimeTurnState? turn,
  RuntimeLearningReceiptSource? receiptSource,
  String? resumable,
  AgentRuntimeFacade? facade,
  AgentRunPermissionActions? permissionActions,
  AgentTraceReader? traceReader,
}) => [
  agentTraceReaderProvider.overrideWithValue(
    traceReader ?? const EmptyAgentTraceReader(),
  ),
  // The shared v2Timeline fixture is not a persisted parent. Delegated SQLite
  // coverage supplies actual runs separately in runtime_child_permission_test.
  agentChildPermissionProvider('run-41').overrideWithValue(const AsyncData([])),
  sessionRunMessagesProvider((
    conversationId: 7,
    runId: 41,
  )).overrideWithValue(AsyncData(rows)),
  runtimeTurnStateProvider(7).overrideWithValue(
    AsyncData(turn ?? const RuntimeTurnState(conversationId: 7, active: false)),
  ),
  runtimeLearningReceiptSourceProvider.overrideWithValue(
    receiptSource ?? FakeReceiptSource(receipts: const []),
  ),
  runtimeResumableRunSyncIdProvider(7).overrideWithValue(AsyncData(resumable)),
  agentRuntimeFacadeProvider.overrideWithValue(facade ?? FakeRuntimeFacade()),
  agentBrowserLiveStateProvider(41).overrideWithValue(const AsyncData(null)),
  agentRunPermissionActionsProvider.overrideWithValue(
    permissionActions ?? NoopPermissionActions(),
  ),
];

class FakeReceiptSource implements RuntimeLearningReceiptSource {
  FakeReceiptSource({required this.receipts, this.change});

  final List<LearningReceipt> receipts;
  final RuntimeLearningChange? change;
  final undone = <String>[];
  final approved = <String>[];

  @override
  Stream<List<LearningReceipt>> watchReceipts(int conversationId) =>
      Stream.value(receipts);

  @override
  Future<RuntimeLearningChange?> loadChange(
    LearningReceipt receipt,
    LearningAction action,
  ) async => change;

  @override
  Future<void> undo(LearningReceipt receipt, LearningAction action) async {
    undone.add('${receipt.jobUuid}#${receipt.actions.indexOf(action)}');
  }

  @override
  Future<void> approveProposal(
    LearningReceipt receipt,
    LearningAction action,
  ) async {
    approved.add('${receipt.jobUuid}#${receipt.actions.indexOf(action)}');
  }
}

class UnwiredReceiptSource extends UnavailableRuntimeLearningReceiptSource {
  const UnwiredReceiptSource(this.receipts);

  final List<LearningReceipt> receipts;

  @override
  Stream<List<LearningReceipt>> watchReceipts(int conversationId) =>
      Stream.value(receipts);
}

class FakeRuntimeFacade implements AgentRuntimeFacade {
  FakeRuntimeFacade({this.status = RuntimeSendStatus.started});

  final RuntimeSendStatus status;
  final resumed = <int>[];

  @override
  Future<RuntimeSendResult> resumeInterrupted(
    int conversationId, {
    required LocalDataIdentity identity,
    AiTransferConsentOperation? transferOperation,
  }) async {
    resumed.add(conversationId);
    return RuntimeSendResult(status: status);
  }

  @override
  bool isTurnActive(int conversationId) => false;

  @override
  Future<void> reconcileAtStartup() async {}

  @override
  RuntimeRoute routeFor({
    required Conversation? conversation,
    required UnifiedModel model,
  }) => RuntimeRoute.v2Agent;

  @override
  Future<RuntimeSendResult> send(RuntimeSendRequest request) async =>
      const RuntimeSendResult(status: RuntimeSendStatus.started);

  @override
  Future<bool> steer({
    required int conversationId,
    required String text,
    required LocalDataIdentity identity,
    bool plainWebSearch = false,
  }) async => false;

  @override
  Future<void> stop(int conversationId) async {}

  @override
  Stream<RuntimeTurnState> watchTurn(int conversationId) => Stream.value(
    RuntimeTurnState(conversationId: conversationId, active: false),
  );
}

class NoopPermissionActions implements AgentRunPermissionActions {
  @override
  Future<bool> resolveDelegatedRequest({
    required int runId,
    required int parentRunId,
    required AgentPermissionRequest request,
    required bool allow,
  }) async => false;

  @override
  Future<void> allowOnceForRun({
    required int runId,
    required AgentPermissionCategory category,
    String? scope,
  }) async {}

  @override
  Future<void> allowSshTargetForChat({
    required int runId,
    required int conversationId,
    required String scope,
  }) async {}

  @override
  Future<void> denyForRun({
    required int runId,
    required AgentPermissionCategory category,
    String? scope,
  }) async {}
}
