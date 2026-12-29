// SPDX-License-Identifier: MIT
import '../../../features/hermes/hermes_interactive_messenger.dart';
import '../hermes_relay_session.dart' show HermesRelaySession;

/// A provider-safe facade that never waits for relay startup to complete.
final class HermesRelayInteractions implements HermesInteractiveMessenger {
  const HermesRelayInteractions({required this.currentSession});

  final HermesRelaySession? Function() currentSession;

  @override
  Future<HermesPromptAnswerActionResult> answerPrompt({
    required int promptLocalMessageId,
    required String optionId,
  }) {
    final session = currentSession();
    if (session == null) {
      return Future.value(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.notAttempted,
          reason: 'readiness_not_ready',
        ),
      );
    }
    return session.answerPrompt(
      promptLocalMessageId: promptLocalMessageId,
      optionId: optionId,
    );
  }

  @override
  Future<HermesLiveStopResult> requestLiveStop({required int conversationId}) {
    final session = currentSession();
    if (session == null) {
      return Future.value(
        const HermesLiveStopResult(
          state: HermesLiveStopState.unavailable,
          clientActionId: null,
        ),
      );
    }
    return session.requestLiveStop(conversationId: conversationId);
  }
}
