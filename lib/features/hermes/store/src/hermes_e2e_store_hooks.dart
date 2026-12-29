// SPDX-License-Identifier: MIT
import '../../../../services/logging/log_event.dart';
import '../../../../services/logging/log_fields.dart';
import '../../hermes_messenger.dart';
import '../../hermes_recovery.dart';
import 'hermes_media_store_hooks.dart' show HermesMediaOutboxRecord;

/// Recovery/outbox ownership and the repository's replaceable diagnostic sink.
final class HermesE2eStoreHooks {
  const HermesE2eStoreHooks({
    required this.loadGatewayDeliverySnapshot,
    required this.loadGatewayRecovery,
    required this.adoptRecipient,
    required this.outboxForLocalMessage,
    required this.historyDiagnostics,
  });

  final Future<HermesGatewayDeliverySnapshot?> Function(String)
  loadGatewayDeliverySnapshot;
  final Future<HermesGatewayRecoverySnapshot?> Function(String)
  loadGatewayRecovery;
  final Future<HermesGatewayRecoverySnapshot> Function(HermesRecipientAdoption)
  adoptRecipient;
  final Future<HermesMediaOutboxRecord> Function(int) outboxForLocalMessage;
  final void Function(LogEvent, {required Map<String, LogValue> fields})?
  Function()
  historyDiagnostics;
}
