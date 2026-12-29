// SPDX-License-Identifier: MIT
import '../../../../services/logging/log_event.dart';
import '../../../../services/logging/log_fields.dart';
import '../../hermes_messenger.dart';

/// Repository-owned binding lookup, queue admission and replaceable diagnostics.
final class HermesConversationStoreHooks {
  const HermesConversationStoreHooks({
    required this.validateDisplayName,
    required this.queueLocalMessage,
    required this.historyDiagnostics,
  });

  final void Function(String) validateDisplayName;
  final Future<HermesQueuedText> Function({
    required int conversationId,
    required String text,
    String? stableClientMessageId,
  })
  queueLocalMessage;
  final void Function(LogEvent, {required Map<String, LogValue> fields})?
  Function()
  historyDiagnostics;
}
