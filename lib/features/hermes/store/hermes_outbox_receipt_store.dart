// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../../../services/logging/log_event.dart';
import '../../../services/logging/log_fields.dart';
import '../hermes_messenger.dart';
import 'hermes_outbox_action_diagnostics.dart';

/// Validates and settles one exact authenticated outbox acceptance receipt.
final class HermesOutboxReceiptStore {
  HermesOutboxReceiptStore(
    this._db, {
    required DateTime Function() now,
    required void Function(String) validateId,
    required this.historyDiagnostics,
  }) : _now = now,
       _validateId = validateId;

  final AppDatabase _db;
  final DateTime Function() _now;
  final void Function(String) _validateId;
  final void Function(LogEvent, {required Map<String, LogValue> fields})?
  historyDiagnostics;

  Future<void> markAccepted({
    required String gatewayId,
    required String channelId,
    required String clientMessageId,
    required String relayMessageId,
    required String eventId,
    required int sequence,
  }) {
    _validateId(gatewayId);
    _validateId(channelId);
    _validateId(clientMessageId);
    _validateId(relayMessageId);
    _validateId(eventId);
    if (sequence <= 0) {
      throw const HermesMessengerException(
        HermesMessengerFailure.invalidCursor,
      );
    }

    return withHermesOutboxCommit(
      _db,
      () => _db.transaction(() async {
        final bindings = _db.hermesMessageBindings;
        final channels = _db.hermesChannelBindings;
        final gateways = _db.hermesGatewayAccounts;
        final messages = _db.messages;
        final matches =
            await (_db.select(bindings).join([
                  innerJoin(
                    channels,
                    channels.id.equalsExp(bindings.channelBindingId),
                  ),
                  innerJoin(
                    gateways,
                    gateways.id.equalsExp(channels.gatewayAccountId),
                  ),
                  innerJoin(
                    messages,
                    messages.id.equalsExp(bindings.localMessageId),
                  ),
                ])..where(
                  gateways.gatewayId.equals(gatewayId) &
                      channels.channelId.equals(channelId) &
                      bindings.clientMessageId.equals(clientMessageId),
                ))
                .getSingleOrNull();
        if (matches == null) {
          throw const HermesMessengerException(
            HermesMessengerFailure.outboxItemNotFound,
          );
        }
        final binding = matches.readTable(bindings);
        final channel = matches.readTable(channels);
        final message = matches.readTable(messages);
        if (binding.author != HermesMessageAuthor.user ||
            binding.direction != HermesMessageDirection.outbound ||
            message.conversationId != channel.conversationId ||
            message.role != MessageRole.user) {
          throw const HermesMessengerException(
            HermesMessengerFailure.inconsistentRemoteEvent,
          );
        }
        final outbox =
            await (_db.select(_db.hermesOutboxItems)
                  ..where((table) => table.messageBindingId.equals(binding.id)))
                .getSingleOrNull();
        final isSameAcceptance =
            binding.relayMessageId == relayMessageId &&
            binding.eventId == eventId &&
            binding.sequence == sequence;
        final hasAcceptance =
            binding.relayMessageId != null ||
            binding.eventId != null ||
            binding.sequence != null;
        if (hasAcceptance && !isSameAcceptance) {
          throw const HermesMessengerException(
            HermesMessengerFailure.inconsistentRemoteEvent,
          );
        }
        if (outbox == null) {
          if (isSameAcceptance) return;
          throw const HermesMessengerException(
            HermesMessengerFailure.outboxItemNotFound,
          );
        }

        final now = _now();
        await (_db.update(
          _db.hermesMessageBindings,
        )..where((table) => table.id.equals(binding.id))).write(
          HermesMessageBindingsCompanion(
            relayMessageId: Value(relayMessageId),
            eventId: Value(eventId),
            sequence: Value(sequence),
            updatedAt: Value(now),
          ),
        );
        await (_db.update(
          _db.messages,
        )..where((table) => table.id.equals(binding.localMessageId))).write(
          const MessagesCompanion(
            status: Value(MessageStatus.sent),
            pendingSync: Value(false),
          ),
        );
        final removed = await (_db.delete(
          _db.hermesOutboxItems,
        )..where((table) => table.id.equals(outbox.id))).go();
        if (removed > 0) {
          HermesOutboxActionDiagnostics(
            _db,
            historyDiagnostics,
          ).accepted(outbox);
        }
      }),
    );
  }
}
