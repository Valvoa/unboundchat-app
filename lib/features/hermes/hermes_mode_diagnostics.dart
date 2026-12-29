// SPDX-License-Identifier: MIT
import '../../services/logging/log_events.dart';
import '../../services/logging/log_events_hermes_management.dart';
import '../../services/logging/log_fields.dart';
import '../../core/errors/exceptions.dart';

/// The existing agent status/notice reports protected-state exhaustion directly.
void recordHermesProtocolStateFailure(Object error) {
  recordHermesManagementEvent(
    LogEvents.apiHermesConnectDegraded,
    fields: {
      'stage': LogValue.token('protocol_state_status'),
      'errorRuntimeType': LogValue.errorType(error),
      'errorCode': LogValue.errorCode(AppErrorCode.e2eProtocolStateFull),
    },
  );
}

/// Exported mode diagnostics contain only actions and counts, never agent names.
void recordHermesSimpleChoice(bool open, String reason) {
  recordHermesManagementEvent(
    LogEvents.uiHermesSimpleChoiceObserved,
    fields: {
      'action': LogValue.token(open ? 'open' : 'close'),
      'reason': LogValue.token(reason),
    },
  );
}

/// Records only card counts after asynchronous topology changes settle.
void recordHermesModeCards(int simple, int encrypted) {
  recordHermesManagementEvent(
    LogEvents.uiHermesModeCardsObserved,
    fields: {
      'simple': LogValue.count(simple),
      'encrypted': LogValue.count(encrypted),
    },
  );
}
