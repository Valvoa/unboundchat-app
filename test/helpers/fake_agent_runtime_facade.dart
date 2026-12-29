// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unboundchat/core/database/database.dart' show Conversation;
import 'package:unboundchat/core/database/tables.dart' show ConversationKind;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_route.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';

/// Records every facade call and replays scripted results and turn states.
class FakeAgentRuntimeFacade implements AgentRuntimeFacade {
  /// The route every non-relay conversation gets.
  RuntimeRoute route = RuntimeRoute.v2Agent;

  /// Result returned by [send]; defaults to a started turn.
  FutureOr<RuntimeSendResult> Function(RuntimeSendRequest request)? sendResult;

  /// Whether [steer] reports the text as queued.
  bool steerResult = true;

  final sends = <RuntimeSendRequest>[];
  final steers = <({int conversationId, String text})>[];
  final stops = <int>[];
  final activeTurns = <int>{};
  final _states = <int, RuntimeTurnState>{};
  final _changes = <int, StreamController<RuntimeTurnState>>{};

  /// Publishes [state] to [watchTurn] listeners and tracks whether it runs.
  void emit(RuntimeTurnState state) {
    _states[state.conversationId] = state;
    if (state.active) {
      activeTurns.add(state.conversationId);
    } else {
      activeTurns.remove(state.conversationId);
    }
    _changes[state.conversationId]?.add(state);
  }

  @override
  RuntimeRoute routeFor({
    required Conversation? conversation,
    required UnifiedModel model,
  }) => conversation?.kind == ConversationKind.hermesRelay
      ? RuntimeRoute.hermesRelay
      : route;

  @override
  Future<RuntimeSendResult> send(RuntimeSendRequest request) async {
    sends.add(request);
    final scripted = sendResult;
    if (scripted != null) return scripted(request);
    return RuntimeSendResult(
      status: RuntimeSendStatus.started,
      userMessageId: request.existingUserMessageId,
      assistantMessageId: 9000 + sends.length,
      runSyncId: 'run-${sends.length}',
    );
  }

  @override
  Future<bool> steer({
    required int conversationId,
    required String text,
    required LocalDataIdentity identity,
    bool plainWebSearch = false,
  }) async {
    steers.add((conversationId: conversationId, text: text));
    return steerResult;
  }

  @override
  Future<void> stop(int conversationId) async => stops.add(conversationId);

  /// Conversations [resumeInterrupted] was asked to continue.
  final resumes = <int>[];

  /// Result returned by [resumeInterrupted]; defaults to a started turn.
  RuntimeSendResult resumeResult = const RuntimeSendResult(
    status: RuntimeSendStatus.started,
  );

  @override
  Future<RuntimeSendResult> resumeInterrupted(
    int conversationId, {
    required LocalDataIdentity identity,
    AiTransferConsentOperation? transferOperation,
  }) async {
    resumes.add(conversationId);
    return resumeResult;
  }

  @override
  bool isTurnActive(int conversationId) => activeTurns.contains(conversationId);

  @override
  Stream<RuntimeTurnState> watchTurn(int conversationId) async* {
    yield _states[conversationId] ??
        RuntimeTurnState(conversationId: conversationId, active: false);
    yield* _changes
        .putIfAbsent(
          conversationId,
          () => StreamController<RuntimeTurnState>.broadcast(),
        )
        .stream;
  }

  @override
  Future<void> reconcileAtStartup() async {}

  /// Closes every turn-state stream. The close futures are not awaited: a
  /// widget test may still hold a subscription until its tree is torn down.
  Future<void> dispose() async {
    for (final controller in _changes.values) {
      unawaited(controller.close());
    }
  }
}
