// SPDX-License-Identifier: MIT
import '../../../hermes/hermes_messenger.dart';

/// Status alone does not invalidate the saved transcript. Delivery controls
/// change only when a per-message value or a saved recovery boundary changes.
bool sameHermesHistoryDelivery(
  HermesConversationDelivery a,
  HermesConversationDelivery b,
) {
  if (a.recoveryReady != b.recoveryReady ||
      a.hasHistoryGap != b.hasHistoryGap ||
      a.deleting != b.deleting ||
      a.messages.length != b.messages.length) {
    return false;
  }
  for (final entry in a.messages.entries) {
    final other = b.messages[entry.key];
    final value = entry.value;
    if (other == null ||
        value.status != other.status ||
        value.recoveryRequestId != other.recoveryRequestId ||
        value.recoveryState != other.recoveryState ||
        value.reasonCode != other.reasonCode ||
        value.canRetry != other.canRetry ||
        value.canCancel != other.canCancel) {
      return false;
    }
  }
  return true;
}
