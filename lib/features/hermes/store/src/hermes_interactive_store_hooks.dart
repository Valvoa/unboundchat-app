// SPDX-License-Identifier: MIT
import '../../../../core/database/database.dart';
import '../../hermes_messenger.dart';

/// Operations retained by the repository's admission, outbox and receive owners.
final class HermesInteractiveStoreHooks {
  const HermesInteractiveStoreHooks({
    required this.validateId,
    required this.validateCanonicalUuid,
    required this.validateText,
    required this.requireConversationSendAllowed,
    required this.touchConversationForLocalQueue,
    required this.validateRemoteEvent,
    required this.applyRemoteEvent,
  });

  final void Function(String) validateId;
  final void Function(String) validateCanonicalUuid;
  final void Function(String) validateText;
  final Future<void> Function(int) requireConversationSendAllowed;
  final Future<void> Function(int, DateTime) touchConversationForLocalQueue;
  final void Function(HermesRemoteEvent) validateRemoteEvent;
  final Future<void> Function(
    HermesGatewayAccount,
    HermesRemoteEvent, {
    bool historicalReplay,
  })
  applyRemoteEvent;
}
