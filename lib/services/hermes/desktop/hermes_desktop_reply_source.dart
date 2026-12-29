// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart';

import '../../../core/database/database.dart';
import '../../../features/hermes/hermes_messenger.dart';

/// Only identities cross the watcher. Content is read for changed events only.
final class HermesDesktopReply {
  const HermesDesktopReply({
    required this.bindingId,
    required this.conversationId,
    required this.eventId,
    required this.gatewayId,
    required this.channelId,
    this.deliverySequence,
  });

  final int bindingId;
  final int conversationId;
  final String eventId;
  final String gatewayId;
  final String channelId;
  final int? deliverySequence;
}

/// A baseline suppresses saved history; subsequent batches contain only changes.
final class HermesDesktopReplyBatch {
  const HermesDesktopReplyBatch({
    required this.replies,
    required this.liveChats,
    this.baseline = false,
  });

  final List<HermesDesktopReply> replies;
  final Set<int> liveChats;
  final bool baseline;
}

/// Both Simple and Encrypted mode commit through these same local tables.
Stream<HermesDesktopReplyBatch> watchHermesDesktopReplies(
  AppDatabase db,
) => Stream.multi((controller) {
  final through = <int, int>{};
  var baseline = true;
  var active = true;
  var dirty = false;
  var reading = false;
  Future<void> pending = Future.value();

  Future<void> readChanges() async {
    // Each scalar lookup uses idx_hermes_channel_sequence. No retained message
    // bodies or full binding snapshots cross the database boundary.
    final channels = await db.customSelect('''
      SELECT c.id, c.conversation_id, c.channel_id, g.gateway_id,
        (SELECT MAX(b.sequence) FROM hermes_message_bindings b
         WHERE b.channel_binding_id = c.id AND b.sequence IS NOT NULL) AS through,
        EXISTS(SELECT 1 FROM hermes_message_bindings b
          JOIN messages m ON m.id = b.local_message_id
          WHERE b.channel_binding_id = c.id AND b.sequence IS NOT NULL
            AND m.is_deleted = 0) AS live
      FROM hermes_channel_bindings c
      JOIN hermes_gateway_accounts g ON g.id = c.gateway_account_id
      JOIN conversations chat ON chat.id = c.conversation_id
      WHERE chat.is_deleted = 0
    ''').get();
    if (!active) return;
    final liveChats = {
      for (final c in channels)
        if (c.read<bool>('live')) c.read<int>('conversation_id'),
    };
    through.removeWhere(
      (id, _) => !channels.any((c) => c.read<int>('id') == id),
    );
    if (baseline) {
      for (final c in channels) {
        through[c.read<int>('id')] = c.readNullable<int>('through') ?? 0;
      }
      baseline = false;
      controller.add(
        HermesDesktopReplyBatch(
          replies: const [],
          liveChats: liveChats,
          baseline: true,
        ),
      );
      return;
    }
    // Reconcile deletions even when no new delivery sequence was committed.
    controller.add(
      HermesDesktopReplyBatch(replies: const [], liveChats: liveChats),
    );
    for (final c in channels) {
      final channel = c.read<int>('id');
      final end = c.readNullable<int>('through') ?? 0;
      var cursor = through[channel] ?? 0;
      while (active && cursor < end) {
        final rows = await db
            .customSelect(
              '''
          SELECT b.id AS binding_id, b.event_id, m.is_deleted,
            b.sequence AS delivery_sequence
          FROM hermes_message_bindings b
          JOIN messages m ON m.id = b.local_message_id
          WHERE b.channel_binding_id = ?1 AND b.sequence > ?2 AND b.sequence <= ?3
            AND b.desktop_notification_sequence IS NULL
          UNION ALL
          SELECT b.id AS binding_id, b.event_id, m.is_deleted,
            b.desktop_notification_sequence AS delivery_sequence
          FROM hermes_message_bindings b
          JOIN messages m ON m.id = b.local_message_id
          WHERE b.channel_binding_id = ?1 AND b.desktop_notification_sequence > 0
            AND b.sequence IS NOT NULL
            AND b.desktop_notification_sequence > ?2
            AND b.desktop_notification_sequence <= ?3
          ORDER BY delivery_sequence, binding_id LIMIT 128
        ''',
              variables: [Variable(channel), Variable(cursor), Variable(end)],
            )
            .get();
        if (!active) return;
        if (rows.isEmpty) break;
        cursor = rows.last.read<int>('delivery_sequence');
        through[channel] = cursor;
        controller.add(
          HermesDesktopReplyBatch(
            replies: [
              for (final row in rows)
                if (!row.read<bool>('is_deleted') &&
                    row.readNullable<String>('event_id') != null)
                  HermesDesktopReply(
                    bindingId: row.read<int>('binding_id'),
                    conversationId: c.read<int>('conversation_id'),
                    eventId: row.read<String>('event_id'),
                    deliverySequence: row.read<int>('delivery_sequence'),
                    gatewayId: c.read<String>('gateway_id'),
                    channelId: c.read<String>('channel_id'),
                  ),
            ],
            liveChats: liveChats,
          ),
        );
      }
      through[channel] = end;
    }
  }

  // Coalesce invalidations while a bounded delivery page is being read.
  void refresh() {
    dirty = true;
    if (reading || !active) return;
    reading = true;
    pending =
        (() async {
          while (active && dirty) {
            dirty = false;
            await readChanges();
          }
        })().then<void>(
          (_) {
            reading = false;
            if (dirty && active) refresh();
          },
          onError: (Object error, StackTrace stack) {
            reading = false;
            // The notification service's watch boundary owns diagnostic reporting.
            controller.addError(error, stack);
          },
        );
  }

  // Subscribe before the baseline; cancellation does not await another update.
  final subscription = db
      .tableUpdates(
        TableUpdateQuery.onAllTables([
          db.hermesMessageBindings,
          db.hermesChannelBindings,
          db.hermesGatewayAccounts,
          db.conversations,
          db.messages,
        ]),
      )
      .listen(
        (_) => refresh(),
        onError: controller.addError,
        onDone: controller.close,
      );
  controller.onCancel = () async {
    active = false;
    await subscription.cancel();
    await pending;
  };
  refresh();
});

Future<HermesNotificationMessage?> readHermesDesktopReply(
  HermesConversationBindingLookup repository,
  HermesDesktopReply reply,
) {
  final sequence = reply.deliverySequence;
  return repository.findNotificationMessage(
    gatewayId: reply.gatewayId,
    channelId: reply.channelId,
    eventId: reply.eventId,
    desktopDelivery: sequence == null
        ? null
        : (bindingId: reply.bindingId, sequence: sequence),
  );
}
