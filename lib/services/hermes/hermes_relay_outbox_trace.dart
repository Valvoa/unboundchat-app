// SPDX-License-Identifier: MIT
part of 'hermes_relay_session.dart';

extension _HermesLoggedOutbox on HermesRelaySession {
  Future<bool> _finishLoggedOutboxAttempt(
    HermesOutboxAttemptFence attempt,
    HermesOutboxOutcome outcome,
  ) async {
    final applied = await _repository.finishOutboxAttempt(attempt, outcome);
    HermesOutboxTrace.current?.record(outcome, applied);
    return applied;
  }
}
