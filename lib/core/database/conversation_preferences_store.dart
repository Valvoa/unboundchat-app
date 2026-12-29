// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import 'database.dart';
import 'conversation_read_cursor_store.dart';
import '../errors/exceptions.dart';
import 'tables.dart';

/// Owns the durable preference and its conversation-list projection together.
/// No FK: preferences may arrive before their conversation or Hermes binding.
class ConversationPreferencesStore {
  ConversationPreferencesStore(this.db);
  final AppDatabase db;
  static const entityType = 'conversation_preference';

  static String syncIdFor(String identity) => const Uuid().v5(
    Namespace.url.value,
    'unboundchat:conversation-preferences:v1:$identity',
  );

  Future<String?> identityFor(Conversation conversation) async {
    if (conversation.kind == ConversationKind.local) {
      final syncId = conversation.syncId;
      return syncId == null ? null : jsonEncode(['conversation', syncId]);
    }
    final binding =
        await (db.select(db.hermesChannelBindings)
              ..where((t) => t.conversationId.equals(conversation.id)))
            .getSingleOrNull();
    if (binding == null) return null;
    final gateway = await (db.select(
      db.hermesGatewayAccounts,
    )..where((t) => t.id.equals(binding.gatewayAccountId))).getSingle();
    // channelId is the remote conversation ID, including for v3 threads.
    // Device IDs, receive generations, and local row IDs are not shared.
    return jsonEncode(['hermes', gateway.gatewayId, binding.channelId]);
  }

  Future<void> backfill(Conversation conversation) async {
    final identity = await identityFor(conversation);
    if (identity == null) return;
    final existing = await find(identity);
    if (existing == null) {
      await db.transaction(() async {
        await db
            .into(db.conversationPreferences)
            .insert(
              ConversationPreferencesCompanion.insert(
                identity: identity,
                syncId: syncIdFor(identity),
                isBookmarked: conversation.isBookmarked,
                editedAtMicros: 0,
                pendingSync: const Value(true),
              ),
              mode: InsertMode.insertOrIgnore,
            );
        final inserted = await db
            .customSelect('SELECT changes() AS n')
            .getSingle();
        if (inserted.read<int>('n') == 1) {
          await _enqueue((await find(identity))!);
        }
      });
    }
  }

  Future<ConversationPreference?> find(String identity) => (db.select(
    db.conversationPreferences,
  )..where((t) => t.identity.equals(identity))).getSingleOrNull();

  Future<bool> bookmarkFor(String syncId, bool legacy) async {
    final preference = await find(jsonEncode(['conversation', syncId]));
    return preference == null
        ? legacy
        : !preference.isDeleted && preference.isBookmarked;
  }

  Future<void> setBookmarked(int conversationId, bool bookmarked) async {
    final elapsed = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.syncPreferenceEditStarted,
      fields: {'count': LogValue.count(1)},
    );
    try {
      final synced = await _setBookmarked(conversationId, bookmarked);
      AppLogger.instance.event(
        LogEvents.syncPreferenceEditOk,
        fields: {
          'count': LogValue.count(1),
          'duration': LogValue.elapsed(elapsed.elapsed),
          'scope': LogValue.token(synced ? 'synced' : 'device_local'),
        },
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.syncPreferenceEditFailed,
        fields: {
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.syncPreferenceFailed),
          'duration': LogValue.elapsed(elapsed.elapsed),
        },
      );
      rethrow;
    }
  }

  Future<bool> _setBookmarked(int conversationId, bool bookmarked) =>
      db.transaction(() async {
        var conversation = await (db.select(
          db.conversations,
        )..where((t) => t.id.equals(conversationId))).getSingle();
        if (conversation.isDeleted) return false;
        if (conversation.kind == ConversationKind.local &&
            conversation.syncId == null) {
          final syncId = const Uuid().v4();
          await (db.update(db.conversations)
                ..where((t) => t.id.equals(conversationId)))
              .write(ConversationsCompanion(syncId: Value(syncId)));
          conversation = conversation.copyWith(syncId: Value(syncId));
        }
        final identity = await identityFor(conversation);
        if (identity == null) {
          // An agent chat without a shared identity yet (no gateway mapping)
          // keeps a device-local favorite instead of refusing the tap. It
          // cannot sync until both devices can name the same conversation.
          await (db.update(db.conversations)
                ..where((t) => t.id.equals(conversationId)))
              .write(ConversationsCompanion(isBookmarked: Value(bookmarked)));
          return false;
        }
        final previous = await find(identity);
        final now = DateTime.now().toUtc().microsecondsSinceEpoch;
        final editedAt = previous != null && now <= previous.editedAtMicros
            ? previous.editedAtMicros + 1
            : now;
        await _write(identity, bookmarked, editedAt);
        await apply(conversationId);
        return true;
      });

  Future<void> _write(String identity, bool bookmarked, int editedAt) async {
    final previous = await find(identity);
    await db
        .into(db.conversationPreferences)
        .insertOnConflictUpdate(
          ConversationPreferencesCompanion.insert(
            id: previous == null ? const Value.absent() : Value(previous.id),
            identity: identity,
            syncId: previous?.syncId ?? syncIdFor(identity),
            isBookmarked: bookmarked,
            readCursorJson: Value(previous?.readCursorJson),
            editedAtMicros: editedAt,
            pendingSync: const Value(true),
            isDeleted: const Value(false),
          ),
        );
    await _enqueue((await find(identity))!);
  }

  Future<void> _enqueue(ConversationPreference row) async {
    // Invalidating a claimed hint leaves a concurrent toggle queued. The
    // preference's edit time is also checked before accepting an upload ACK.
    final hints =
        await (db.select(db.syncQueue)..where(
              (t) =>
                  t.entityType.equals(entityType) & t.entityId.equals(row.id),
            ))
            .get();
    if (hints.isEmpty) {
      await db
          .into(db.syncQueue)
          .insert(
            SyncQueueCompanion.insert(
              entityType: entityType,
              entityId: row.id,
              syncId: Value(row.syncId),
              operation: SyncOperation.update,
              baseRevision: Value(
                row.serverRevision > 0 ? row.serverRevision : null,
              ),
            ),
          );
    } else {
      await (db.update(
        db.syncQueue,
      )..where((t) => t.id.isIn(hints.map((h) => h.id)))).write(
        const SyncQueueCompanion(
          lastAttempt: Value(null),
          retryCount: Value(0),
          errorMessage: Value(null),
        ),
      );
    }
  }

  /// Cursor endpoints form a monotone union, independently of bookmark LWW.
  /// Equal-second endpoints are resolved against each device's message IDs.
  static String? mergeCursorJson(String? a, String? b) {
    final values = <String, int>{};
    for (final source in [a, b]) {
      if (source == null) continue;
      final decoded = (jsonDecode(source) as Map).cast<String, int>();
      for (final entry in decoded.entries) {
        final previous = values[entry.key];
        if (previous == null || previous < entry.value) {
          values[entry.key] = entry.value;
        }
      }
    }
    if (values.isEmpty) return null;
    final newest = values.values.reduce((a, b) => a > b ? a : b);
    values.removeWhere((_, at) => at < newest);
    final keys = values.keys.toList()..sort();
    return jsonEncode({for (final key in keys) key: values[key]});
  }

  Future<void> saveReadCursor(
    int conversationId,
    String messageIdentity,
    int createdAt,
  ) async {
    final conversation = await (db.select(
      db.conversations,
    )..where((r) => r.id.equals(conversationId))).getSingle();
    final identity = await identityFor(conversation);
    if (identity == null) return;
    await backfill(conversation);
    final previous = (await find(identity))!;
    final seen = await db
        .customSelect(
          'SELECT COALESCE(m.sync_id,b.relay_message_id) AS identity FROM messages m '
          'LEFT JOIN hermes_message_bindings b ON b.local_message_id=m.id '
          'WHERE m.conversation_id=? AND m.created_at=? AND m.id<=( '
          'SELECT id FROM messages WHERE conversation_id=? AND (sync_id=? OR id IN ('
          'SELECT local_message_id FROM hermes_message_bindings WHERE relay_message_id=?)) LIMIT 1)',
          variables: [
            Variable(conversationId),
            Variable(createdAt),
            Variable(conversationId),
            Variable(messageIdentity),
            Variable(messageIdentity),
          ],
        )
        .get();
    final merged = mergeCursorJson(
      previous.readCursorJson,
      jsonEncode({
        for (final row in seen)
          if (row.readNullable<String>('identity') case final String identity)
            identity: createdAt,
      }),
    );
    if (merged == previous.readCursorJson) return;
    await (db.update(
      db.conversationPreferences,
    )..where((r) => r.id.equals(previous.id))).write(
      ConversationPreferencesCompanion(
        readCursorJson: Value(merged),
        pendingSync: const Value(true),
      ),
    );
    await _enqueue((await find(identity))!);
  }

  Future<void> apply(int conversationId) async {
    final conversation = await (db.select(
      db.conversations,
    )..where((t) => t.id.equals(conversationId))).getSingleOrNull();
    if (conversation == null) return;
    final identity = await identityFor(conversation);
    if (identity == null) return;
    final preference = await find(identity);
    if (preference == null) return;
    await ConversationReadCursorStore(
      db,
    ).resolve(conversationId, preference.readCursorJson);
    await (db.update(
      db.conversations,
    )..where((t) => t.id.equals(conversationId))).write(
      ConversationsCompanion(
        isBookmarked: Value(!preference.isDeleted && preference.isBookmarked),
      ),
    );
    AppLogger.instance.event(
      LogEvents.syncPreferenceApplyOk,
      fields: {'count': LogValue.count(1)},
    );
  }

  Future<void> applyIdentity(String identity) async {
    final parts = (jsonDecode(identity) as List).cast<String>();
    if (parts.first == 'conversation') {
      for (final conversation
          in await (db.select(db.conversations)..where(
                (t) =>
                    t.syncId.equals(parts[1]) &
                    t.kind.equalsValue(ConversationKind.local),
              ))
              .get()) {
        await apply(conversation.id);
      }
    } else {
      final bindings =
          db.select(db.hermesChannelBindings).join([
            innerJoin(
              db.hermesGatewayAccounts,
              db.hermesGatewayAccounts.id.equalsExp(
                db.hermesChannelBindings.gatewayAccountId,
              ),
            ),
          ])..where(
            db.hermesGatewayAccounts.gatewayId.equals(parts[1]) &
                db.hermesChannelBindings.channelId.equals(parts[2]),
          );
      for (final row in await bindings.get()) {
        await apply(row.readTable(db.hermesChannelBindings).conversationId);
      }
    }
  }

  Future<void> applyAll() async {
    for (final preference
        in await db.select(db.conversationPreferences).get()) {
      await applyIdentity(preference.identity);
    }
  }
}
