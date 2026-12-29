// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:drift/drift.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../hermes_recovery.dart';
import '../hermes_store_context.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/performance/ui_work_context.dart';
import '../../../../services/logging/log_events.dart';
import '../../../chat/data/conversation_store_watch.dart';
import '../../hermes_missed_messages.dart';
import 'hermes_store_projections.dart';

/// Notice identities survive coalescing their enclosing unavailable ranges.
final class HermesGapCount {
  const HermesGapCount({
    required this.channelId,
    required this.messageCount,
    required this.noticeId,
    required this.afterMessageId,
    required this.shown,
    required this.fromExclusive,
    required this.throughCursor,
    required this.boundaryCursor,
  });

  factory HermesGapCount.fromJson(Map<String, dynamic> json) => HermesGapCount(
    channelId: json['channelId'] as String,
    messageCount: json['messageCount'] as int,
    noticeId: json['noticeId'] as String,
    afterMessageId: json['afterMessageId'] as int,
    shown: json['shown'] as bool,
    fromExclusive: json['fromExclusive'] as int,
    throughCursor: json['throughCursor'] as int,
    boundaryCursor: json['boundaryCursor'] as int,
  );

  final String channelId;
  final int messageCount;
  final String noticeId;
  final int afterMessageId;
  final bool shown;
  final int fromExclusive;
  final int throughCursor;
  final int boundaryCursor;

  Map<String, Object> toJson({bool? shown}) => {
    'channelId': channelId,
    'messageCount': messageCount,
    'noticeId': noticeId,
    'afterMessageId': afterMessageId,
    'shown': shown ?? this.shown,
    'fromExclusive': fromExclusive,
    'throughCursor': throughCursor,
    'boundaryCursor': boundaryCursor,
  };
}

List<HermesGapCount> readGapCounts(HermesHistoryGap gap) =>
    (jsonDecode(gap.missedMessagesJson) as List<dynamic>)
        .map((row) => HermesGapCount.fromJson(row as Map<String, dynamic>))
        .toList();

Map<String, int> gapCountTotals(HermesHistoryGap gap) {
  final counts = <String, int>{};
  for (final entry in readGapCounts(gap)) {
    counts.update(
      entry.channelId,
      (count) => count + entry.messageCount,
      ifAbsent: () => entry.messageCount,
    );
  }
  return Map.unmodifiable(counts);
}

/// Durable gap notices on the same database as recovery.
final class HermesMissedMessagesStore
    implements HermesMissedMessagesRepository {
  HermesMissedMessagesStore(this._context);
  final HermesStoreContext _context;
  AppDatabase get _db => _context.db;
  Future<List<HermesGapCount>> newGapCounts(
    HermesGatewayAccount gateway,
    HermesRecoveryGapPage page,
    List<HermesHistoryGap> epochGaps,
  ) async {
    if (page.missed.isEmpty) return const [];
    final savedReceipts = epochGaps.expand(readGapCounts).toList();
    final allGaps =
        await (_db.select(_db.hermesHistoryGaps)..where(
              (table) =>
                  table.gatewayAccountId.equals(gateway.id) &
                  table.recipientId.equals(page.fence.recipientId),
            ))
            .get();
    final pending = <String, HermesGapCount>{};
    for (final gap in allGaps) {
      for (final receipt in readGapCounts(gap)) {
        if (!receipt.shown) pending[receipt.channelId] = receipt;
      }
    }
    final counts = <HermesGapCount>[];
    for (final entry in page.missed.entries) {
      final overlapping = savedReceipts
          .where(
            (receipt) =>
                receipt.channelId == entry.key &&
                receipt.fromExclusive < page.throughCursor &&
                receipt.throughCursor > page.fromExclusive,
          )
          .toList();
      // Exact replay contributes nothing. A containing range can contribute
      // its total minus the already credited, contained receipts. Crossing
      // ranges cannot be split from counts alone, so retain the known proof.
      if (overlapping.any(
            (receipt) =>
                receipt.fromExclusive == page.fromExclusive &&
                receipt.throughCursor == page.throughCursor,
          ) ||
          overlapping.any(
            (receipt) =>
                receipt.fromExclusive < page.fromExclusive ||
                receipt.throughCursor > page.throughCursor,
          )) {
        continue;
      }
      final alreadyCounted = overlapping.fold<int>(
        0,
        (sum, receipt) => sum + receipt.messageCount,
      );
      final messageCount = entry.value - alreadyCounted;
      if (messageCount <= 0) continue;
      final existing = pending[entry.key];
      var afterMessageId = existing?.afterMessageId ?? 0;
      if (existing == null) {
        final channels = _db.hermesChannelBindings;
        final bindings = _db.hermesMessageBindings;
        final messages = _db.messages;
        final query =
            _db.select(messages).join([
                innerJoin(
                  bindings,
                  bindings.localMessageId.equalsExp(messages.id),
                ),
                innerJoin(
                  channels,
                  channels.id.equalsExp(bindings.channelBindingId),
                ),
              ])
              ..where(
                channels.gatewayAccountId.equals(gateway.id) &
                    channels.channelId.equals(entry.key) &
                    messages.isDeleted.equals(false) &
                    messages.role.isIn([
                      MessageRole.user.name,
                      MessageRole.assistant.name,
                    ]) &
                    bindings.sequence.isSmallerOrEqualValue(page.throughCursor),
              )
              ..orderBy(
                hermesTranscriptOrder(
                  messages,
                  bindings,
                  mode: OrderingMode.desc,
                ),
              )
              ..limit(1);
        afterMessageId =
            (await query.getSingleOrNull())?.readTable(messages).id ?? 0;
      }
      counts.add(
        HermesGapCount(
          channelId: entry.key,
          messageCount: messageCount,
          noticeId:
              existing?.noticeId ??
              jsonEncode([
                page.fence.recipientId,
                page.fence.deviceGeneration,
                page.fromExclusive,
                page.throughCursor,
                entry.key,
              ]),
          afterMessageId: afterMessageId,
          shown: false,
          fromExclusive: page.fromExclusive,
          throughCursor: page.throughCursor,
          boundaryCursor: existing?.boundaryCursor ?? page.throughCursor,
        ),
      );
    }
    return counts;
  }

  @override
  Stream<List<HermesMissedMessagesNotice>> watchMissedMessages(
    int conversationId,
  ) {
    final channels = _db.hermesChannelBindings;
    final gaps = _db.hermesHistoryGaps;
    final gateways = _db.hermesGatewayAccounts;
    final messages = _db.messages;
    final liveMessages = _db.selectOnly(messages)
      ..addColumns([messages.id])
      ..where(messages.conversationId.equals(conversationId));
    final query =
        _db.select(gaps).join([
            innerJoin(gateways, gateways.id.equalsExp(gaps.gatewayAccountId)),
            innerJoin(
              channels,
              channels.gatewayAccountId.equalsExp(gaps.gatewayAccountId),
            ),
          ])
          ..addColumns([existsQuery(liveMessages)])
          ..where(
            channels.conversationId.equals(conversationId) &
                gaps.recipientId.equalsExp(gateways.localDeviceId),
          )
          ..orderBy([OrderingTerm.asc(gaps.id)]);
    Future<List<HermesMissedMessagesNotice>> read() async {
      final rows = await query.get();
      final boundaries = <String, int>{};
      final notices = <String, HermesMissedMessagesNotice>{};
      for (final row in rows) {
        final channel = row.readTable(channels);
        for (final entry in readGapCounts(row.readTable(gaps))) {
          if (entry.channelId != channel.channelId) continue;
          boundaries[entry.noticeId] = entry.boundaryCursor;
          final previous = notices[entry.noticeId];
          notices[entry.noticeId] = HermesMissedMessagesNotice(
            id: entry.noticeId,
            messageCount: (previous?.messageCount ?? 0) + entry.messageCount,
            afterMessageId: entry.afterMessageId,
          );
        }
      }
      return List.unmodifiable(
        await Future.wait([
          for (final notice in notices.values)
            _resolveMissedNoticeAnchor(
              conversationId,
              notice,
              boundaries[notice.id]!,
            ),
        ]),
      );
    }

    return watchConversationStore(
      _db,
      TableUpdateQuery.onAllTables([gaps, gateways, channels, messages]),
      read,
      equivalent: (previous, next) {
        if (previous.length != next.length) return false;
        for (var i = 0; i < previous.length; i++) {
          if (previous[i].id != next[i].id ||
              previous[i].messageCount != next[i].messageCount ||
              previous[i].afterMessageId != next[i].afterMessageId) {
            return false;
          }
        }
        return true;
      },
      failureEvent: LogEvents.chatHermesTranscriptFailed,
      failureCode: AppErrorCode.asyncReadFailed,
      workKind: UiWorkKind.transcriptQuery,
    );
  }

  Future<HermesMissedMessagesNotice> _resolveMissedNoticeAnchor(
    int conversationId,
    HermesMissedMessagesNotice notice,
    int boundaryCursor,
  ) async {
    if (notice.afterMessageId == 0) return notice;
    final messages = _db.messages;
    final original =
        await (_db.selectOnly(messages)
              ..addColumns([messages.id])
              ..where(
                messages.id.equals(notice.afterMessageId) &
                    messages.conversationId.equals(conversationId) &
                    messages.isDeleted.equals(false),
              ))
            .getSingleOrNull();
    if (original != null) return notice;
    final bindings = _db.hermesMessageBindings;
    final query =
        _db.select(messages).join([
            innerJoin(bindings, bindings.localMessageId.equalsExp(messages.id)),
          ])
          ..where(
            messages.conversationId.equals(conversationId) &
                messages.isDeleted.equals(false) &
                messages.role.isIn([
                  MessageRole.user.name,
                  MessageRole.assistant.name,
                ]) &
                bindings.sequence.isSmallerOrEqualValue(boundaryCursor),
          )
          ..orderBy(
            hermesTranscriptOrder(messages, bindings, mode: OrderingMode.desc),
          )
          ..limit(1);
    // Deleting an adjacent message removes the message, never the saved gap.
    final prior = await query.getSingleOrNull();
    return HermesMissedMessagesNotice(
      id: notice.id,
      messageCount: notice.messageCount,
      afterMessageId: prior?.readTable(messages).id ?? 0,
    );
  }

  @override
  Future<void> markMissedMessagesShown(
    int conversationId,
    String noticeId, {
    int? expectedMessageCount,
  }) => _db.transaction(() async {
    final channel =
        await (_db.select(_db.hermesChannelBindings)
              ..where((table) => table.conversationId.equals(conversationId)))
            .getSingleOrNull();
    if (channel == null) return;
    final gaps =
        await (_db.select(_db.hermesHistoryGaps)..where(
              (table) =>
                  table.gatewayAccountId.equals(channel.gatewayAccountId),
            ))
            .get();
    final currentCount = gaps
        .expand(readGapCounts)
        .where(
          (entry) =>
              entry.channelId == channel.channelId &&
              entry.noticeId == noticeId,
        )
        .fold<int>(0, (sum, entry) => sum + entry.messageCount);
    // A new gap may commit between painting and this transaction. Never
    // freeze counts the reader has not yet been given a chance to see.
    if (expectedMessageCount != null && currentCount != expectedMessageCount) {
      return;
    }
    for (final gap in gaps) {
      final receipts = readGapCounts(gap);
      if (!receipts.any(
        (entry) =>
            entry.channelId == channel.channelId &&
            entry.noticeId == noticeId &&
            !entry.shown,
      )) {
        continue;
      }
      await (_db.update(
        _db.hermesHistoryGaps,
      )..where((table) => table.id.equals(gap.id))).write(
        HermesHistoryGapsCompanion(
          missedMessagesJson: Value(
            jsonEncode([
              for (final entry in receipts)
                entry.toJson(
                  shown:
                      entry.channelId == channel.channelId &&
                          entry.noticeId == noticeId
                      ? true
                      : entry.shown,
                ),
            ]),
          ),
        ),
      );
    }
  });
}
