// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';

const address = HermesConversationAddress(
  gatewayId: 'gateway',
  rootChannelId: 'root',
  remoteConversationId: 'thread',
);

class FakeConversations implements HermesConversationRepository {
  final names = <String?>[];
  Stream<HermesConversationResult<HermesConversationMutation>?>? mutations;
  final watchedActions = <String>[];
  @override
  Stream<HermesConversationResult<HermesConversationMutation>?>
  watchConversationMutationAction(String actionId) {
    watchedActions.add(actionId);
    return mutations ?? const Stream.empty();
  }

  Completer<void>? routeGate;
  Completer<void>? renameGate;
  Object? renameError;
  HermesConversationOutcome outcome = HermesConversationOutcome.accepted;
  HermesConversationAddress route = address;
  @override
  Future<HermesConversationResult<HermesConversationAddress>>
  loadConversationAddress(int localConversationId) async {
    await routeGate?.future;
    return HermesConversationResult.accepted(route);
  }

  @override
  Future<HermesConversationResult<HermesConversationMutation>>
  renameConversation(int localConversationId, {required String? title}) async {
    names.add(title);
    await renameGate?.future;
    if (renameError case final error?) throw error;
    const mutation = HermesConversationMutation(
      localConversationId: 7,
      clientActionId: 'stable',
      expectedRevision: 1,
    );
    return switch (outcome) {
      HermesConversationOutcome.accepted =>
        const HermesConversationResult.accepted(mutation),
      HermesConversationOutcome.pending =>
        const HermesConversationResult.pending(mutation),
      HermesConversationOutcome.unknown =>
        const HermesConversationResult.unknown(),
      HermesConversationOutcome.rejected =>
        const HermesConversationResult.rejected('refused'),
    };
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
