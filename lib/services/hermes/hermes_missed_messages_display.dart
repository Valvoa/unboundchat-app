// SPDX-License-Identifier: MIT
import '../../core/async/bounded.dart';
import '../../features/hermes/hermes_missed_messages.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Saves display acknowledgment without making a transcript build await I/O.
void markHermesMissedMessagesShown(
  HermesMissedMessagesRepository repository,
  int conversationId,
  HermesMissedMessagesNotice notice,
) => runDetachedAction(
  event: LogEvents.apiProviderDegraded,
  action: () => repository.markMissedMessagesShown(
    conversationId,
    notice.id,
    expectedMessageCount: notice.messageCount,
  ),
  fields: {
    'operation': LogValue.token('hermes_history_gap_shown'),
    'provider': LogValue.token('hermes'),
  },
);
