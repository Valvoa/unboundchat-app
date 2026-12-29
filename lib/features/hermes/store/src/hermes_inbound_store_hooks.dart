// SPDX-License-Identifier: MIT
import '../../../../services/logging/log_event.dart';
import '../../../../services/logging/log_fields.dart';
import 'dart:async';
import '../../../../core/database/database.dart';
import '../../hermes_messenger.dart';
import '../../hermes_conversation_repository.dart';
import '../hermes_media_store.dart';

/// A durable rejection receipt must complete before receive/ACK can advance.
typedef HermesRemoteEventQuarantine =
    Future<void> Function(
      HermesRemoteEvent event,
      HermesMessengerException error,
    );

/// Typed access to operations and RAM state still owned by the repository.
final class HermesInboundStoreHooks {
  const HermesInboundStoreHooks({
    this.historyDiagnostics,
    required this.validateId,
    required this.validateText,
    required this.validateCanonicalUuid,
    required this.validateRecoveryCursor,
    required this.applyConversationDescriptor,
    required this.applyHermesEventProjections,
    required this.findConversationId,
    required this.mediaStore,
    required this.catchingUpGateways,
    required this.catchUpChanges,
  });
  final void Function(LogEvent, {required Map<String, LogValue> fields})?
  Function()?
  historyDiagnostics;
  final void Function(String) validateId;
  final void Function(String) validateText;
  final void Function(String) validateCanonicalUuid;
  final void Function(int, {bool positive}) validateRecoveryCursor;
  final Future<void> Function(
    HermesGatewayAccount,
    HermesConversationSnapshotEntry,
  )
  applyConversationDescriptor;
  final Future<void> Function(int, HermesRemoteEvent)
  applyHermesEventProjections;
  final Future<int?> Function({
    required String gatewayId,
    required String channelId,
  })
  findConversationId;
  final HermesMediaStore Function() mediaStore;
  final Set<String> Function() catchingUpGateways;
  final StreamController<String> Function() catchUpChanges;
}
