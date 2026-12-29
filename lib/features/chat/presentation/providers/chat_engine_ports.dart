// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../services/logging/log_events.dart';
import '../../domain/conversation_list_item.dart';
import '../../../../core/local_data/local_data_identity.dart';
import 'conversation_port_bindings.dart';
import '../../domain/engine_ref.dart';

/// Creation readiness is separate from cached engine visibility.
enum ChatEngineCatalogState { ready, signedOut, unavailable }

/// A user-labelled server/profile, with explicit draft admission from data.
final class ChatAgentEngine {
  const ChatAgentEngine({
    required this.engine,
    required this.label,
    required this.availability,
    required this.canCreateDraft,
  });
  final HermesEngine engine;
  final String label;
  final ConversationListAvailability availability;
  final bool canCreateDraft;
}

/// Never infer a server/profile label or availability from its opaque ID.
final class ChatEngineCatalog {
  const ChatEngineCatalog({
    required this.agents,
    this.state = ChatEngineCatalogState.ready,
  });
  final List<ChatAgentEngine> agents;
  final ChatEngineCatalogState state;
}

/// A selection is unsaved; only an existing chat supplies a local ID.
final class EngineDraftResult {
  const EngineDraftResult.created(int id)
    : agentEngine = null,
      conversationId = id,
      useNativeModelSelection = false;
  const EngineDraftResult.nativeModel()
    : agentEngine = null,
      conversationId = null,
      useNativeModelSelection = true;
  const EngineDraftResult.unconfirmed()
    : agentEngine = null,
      conversationId = null,
      useNativeModelSelection = false;
  const EngineDraftResult.agent(HermesEngine engine)
    : agentEngine = engine,
      conversationId = null,
      useNativeModelSelection = false;
  final HermesEngine? agentEngine;
  final int? conversationId;
  final bool useNativeModelSelection;
}

/// Bind to the data lane. Every call must recheck account, partition and route
/// admission. Agent selection stays in memory until the first text is saved.
abstract interface class ChatEnginePort {
  Stream<ChatEngineCatalog> watchCatalog();
  Future<EngineRef?> engineForConversation(int id);
  Future<EngineDraftResult> createDraft(EngineRef engine);
}

/// No fake engines or writable in-memory state in the production fallback.
final chatEnginePortProvider = Provider<ChatEnginePort?>((ref) {
  ref.watch(localDataIdentityProvider);
  ref.watch(localDataPartitionAccessProvider);
  return BoundChatEnginePort(ref);
});
final chatEngineCatalogProvider = StreamProvider.autoDispose<ChatEngineCatalog>(
  (ref) =>
      ref.watch(chatEnginePortProvider)?.watchCatalog() ??
      Stream.value(const ChatEngineCatalog(agents: [])),
);

/// Bound the first catalog read without cancelling the live owner on timeout.
final boundedChatEngineCatalogProvider =
    FutureProvider.autoDispose<ChatEngineCatalog>((ref) {
      final cancelled = Completer<ChatEngineCatalog>();
      // Riverpod completes an unresolved provider.future with StateError on
      // disposal. Race the explicit owner signal before that framework error.
      ref.onDispose(
        () => cancelled.completeError(
          const AsyncOperationCancelledException('engine_catalog_disposed'),
        ),
      );
      return bounded(
        Future.any([
          cancelled.future,
          ref.watch(chatEngineCatalogProvider.future),
        ]),
        within: InteractionBudgets.provider,
        onTimeout: LogEvents.modelEngineCatalogLoadTimedOut,
        failureCode: AppErrorCode.asyncReadFailed,
      );
    });

/// Every agent choice opens a fresh unsaved composer, including the current
/// gateway. Ordinary model changes keep their existing transcript behavior.
Future<EngineDraftResult> selectChatEngine(
  ChatEnginePort port,
  EngineRef selected, {
  int? conversationId,
  EngineRef? currentEngine,
}) {
  if (selected is ByokEngine &&
      (conversationId == null || currentEngine is ByokEngine)) {
    return Future.value(const EngineDraftResult.nativeModel());
  }
  return port.createDraft(selected);
}

/// Cold-start New Chat must wait for cached agents before asking for model keys.
/// Saved offline engines still lead to the picker, whose actions recheck scope.
Future<bool> hasSavedChatAgentEngines(WidgetRef ref) async {
  // A read alone lets autoDispose retire a still-loading catalog next frame.
  // Retain it only for this bounded admission check.
  final subscription = ref.listenManual(chatEngineCatalogProvider, (_, _) {});
  try {
    final catalog = await boundedOr<ChatEngineCatalog?>(
      ref.read(chatEngineCatalogProvider.future),
      fallback: null,
      within: InteractionBudgets.provider,
      onFailure: LogEvents.chatNewChatAdmissionDegraded,
    );
    // Unknown route authority belongs in the picker's existing unavailable
    // state. It is not evidence that this user needs a model-provider key.
    return catalog != null &&
        (catalog.agents.isNotEmpty ||
            catalog.state == ChatEngineCatalogState.unavailable);
  } finally {
    subscription.close();
  }
}
