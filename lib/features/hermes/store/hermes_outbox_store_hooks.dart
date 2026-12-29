// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../services/logging/log_event.dart';
import '../../../services/logging/log_fields.dart';
import '../hermes_conversation_address.dart';
import '../hermes_conversation_repository.dart';
import '../hermes_messenger.dart';
import 'hermes_interactive_store.dart';
import 'hermes_media_store.dart';
import 'hermes_topology_store.dart';

/// Typed callbacks to responsibilities that retain repository ownership.
final class HermesOutboxStoreHooks {
  const HermesOutboxStoreHooks({
    required this.validateId,
    required this.mediaStore,
    required this.interactiveStore,
    required this.topologyStore,
    required this.catchingUpGateways,
    required this.catchUpChanges,
    required this.conversationSendBlocked,
    required this.requireConversationSendAllowed,
    required this.loadGatewayDeliverySnapshot,
    required this.loadConversationAddress,
    required this.markOutboxItemAccepted,
    required this.historyDiagnostics,
  });
  final void Function(String) validateId;
  final HermesMediaStore Function() mediaStore;
  final HermesInteractiveStore Function() interactiveStore;
  final HermesTopologyStore Function() topologyStore;
  final Set<String> Function() catchingUpGateways;
  final StreamController<String> Function() catchUpChanges;
  final Future<bool> Function(int) conversationSendBlocked;
  final Future<void> Function(int) requireConversationSendAllowed;
  final Future<HermesGatewayDeliverySnapshot?> Function(String)
  loadGatewayDeliverySnapshot;
  final Future<HermesConversationResult<HermesConversationAddress>> Function(
    int,
  )
  loadConversationAddress;
  final Future<void> Function({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String relayMessageId,
    required String eventId,
    required int sequence,
  })
  markOutboxItemAccepted;
  final void Function(LogEvent, {required Map<String, LogValue> fields})?
  Function()
  historyDiagnostics;
}
