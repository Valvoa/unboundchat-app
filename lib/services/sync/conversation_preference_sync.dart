// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:drift/drift.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../core/database/conversation_preferences_store.dart';
import '../../core/database/database.dart';
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'bounded_postgrest.dart';
import 'sync_edit_order.dart';
import 'sync_types.dart';
import 'sync_encryption_service.dart';
import 'sync_identity_guard.dart';
import 'sync_pipeline/cursor_manager.dart';
import 'sync_remote_pager.dart';

/// Independent of conversation revisions and safe across legacy-client writes.
class ConversationPreferenceSync {
  ConversationPreferenceSync({
    required this.db,
    required this.encryption,
    required this.supabase,
    required this.guard,
    this.timeouts = const SyncTimeouts(),
  });
  final AppDatabase db;
  final SyncEncryptionService encryption;
  final SupabaseClient supabase;
  final SyncIdentityGuard guard;
  final SyncTimeouts timeouts;
  static const table = 'sync_conversation_preferences';
  static const type = ConversationPreferencesStore.entityType;
  String owner() => guard.requireOwnedAuthenticatedPartition();
  ConversationPreferencesStore get store => ConversationPreferencesStore(db);

  Map<String, Object?> payload(ConversationPreference row) => {
    'identity': row.identity,
    'is_bookmarked': row.isBookmarked,
    if (row.readCursorJson != null) 'read_cursor': row.readCursorJson,
    'updated_at': DateTime.fromMicrosecondsSinceEpoch(
      row.editedAtMicros,
      isUtc: true,
    ).toIso8601String(),
  };

  Future<Map<String, dynamic>> decrypt(Map<String, dynamic> remote) =>
      encryption.decryptJson(
        EncryptedSyncData(
          encryptedContent: remote['encrypted_data'] as String,
          nonce: remote['nonce'] as String,
        ),
        context: SyncCiphertextContext(
          ownerUserId: owner(),
          recordType: table,
          recordId: remote['sync_id'] as String,
          revision: remote['revision'] as int,
        ),
      );

  Future<T> read<T>(Future<T> operation) => boundedRemote(
    operation,
    event: LogEvents.syncPullTimedOut,
    within: timeouts.read,
    fields: {'entityType': LogValue.token(type)},
  );

  Future<void> push(int id) async {
    final elapsed = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.syncPreferencePushStarted,
      fields: {'count': LogValue.count(1)},
    );
    var completed = false;
    try {
      var local = await (db.select(
        db.conversationPreferences,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
      if (local == null || !local.pendingSync) {
        completed = true;
        return;
      }
      final remote = await read(
        supabase
            .from(table)
            .select()
            .eq('user_id', owner())
            .eq('sync_id', local.syncId)
            .maybeSingle(),
      );
      owner();
      if (remote != null) {
        await merge(remote, await decrypt(remote));
        local = await (db.select(
          db.conversationPreferences,
        )..where((t) => t.id.equals(id))).getSingle();
        if (!local.pendingSync) {
          completed = true;
          return;
        }
        // Tombstones cannot be revived on the server. A newer explicit edit
        // gets a new envelope; its encrypted stable identity stays unchanged.
        if (remote['is_deleted'] == true) {
          owner();
          await (db.update(
            db.conversationPreferences,
          )..where((t) => t.id.equals(id))).write(
            ConversationPreferencesCompanion(
              syncId: Value(const Uuid().v4()),
              serverRevision: const Value(0),
            ),
          );
          local = await (db.select(
            db.conversationPreferences,
          )..where((t) => t.id.equals(id))).getSingle();
        }
      }
      final snapshot = local;
      // Zero is the local unacknowledged state. Use the shared create sentinel
      // on the wire, just as runtime-v2 does when no remote revision exists.
      final remoteRevision = snapshot.serverRevision > 0
          ? snapshot.serverRevision
          : null;
      final revision = (remoteRevision ?? 0) + 1;
      final encrypted = await encryption.encryptJson(
        payload(snapshot),
        context: SyncCiphertextContext(
          ownerUserId: owner(),
          recordType: table,
          recordId: snapshot.syncId,
          revision: revision,
        ),
      );
      await boundedRemote(
        supabase.from(table).upsert({
          'user_id': owner(),
          'sync_id': snapshot.syncId,
          'encrypted_data': encrypted.encryptedContent,
          'nonce': encrypted.nonce,
          'revision': revision,
          'base_revision': remoteRevision ?? -1,
          'is_deleted': snapshot.isDeleted,
        }, onConflict: 'user_id,sync_id'),
        event: LogEvents.syncPushTimedOut,
        within: timeouts.write,
        fields: {'entityType': LogValue.token(type)},
      );
      // Reconcile the actual ACK, including a competing write or a late retry.
      final ack = await read(
        supabase
            .from(table)
            .select()
            .eq('user_id', owner())
            .eq('sync_id', snapshot.syncId)
            .single(),
      );
      await merge(ack, await decrypt(ack));
      completed = true;
    } on SyncHorizonUnavailableException catch (error) {
      AppLogger.instance.event(
        LogEvents.syncPullBlocked,
        fields: {
          'entityType': LogValue.token(type),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.syncChangeHorizonUnavailable,
          ),
        },
        error: error,
      );
      rethrow;
    } catch (error) {
      if (error is BoundedRemoteTimeout || error is SyncOwnershipException) {
        rethrow;
      }
      AppLogger.instance.event(
        LogEvents.syncPreferencePushFailed,
        fields: {
          ...serverErrorFields(error),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.syncPreferenceFailed),
          'duration': LogValue.elapsed(elapsed.elapsed),
        },
      );
      rethrow;
    } finally {
      elapsed.stop();
      if (completed) {
        AppLogger.instance.event(
          LogEvents.syncPreferencePushOk,
          fields: {
            'count': LogValue.count(1),
            'duration': LogValue.elapsed(elapsed.elapsed),
          },
        );
      }
    }
  }

  Future<void> merge(Map<String, dynamic> remote, Map<String, dynamic> data) =>
      db.transaction(() async {
        owner();
        final identity = data['identity'] as String;
        final parts = jsonDecode(identity);
        if (parts is! List ||
            !(parts.length == 2 && parts[0] == 'conversation' ||
                parts.length == 3 && parts[0] == 'hermes') ||
            parts.any((part) => part is! String || part.isEmpty) ||
            jsonEncode(parts) != identity ||
            data['is_bookmarked'] is! bool) {
          throw const FormatException('Invalid preference payload');
        }
        final editedAt = DateTime.parse(
          data['updated_at'] as String,
        ).toUtc().microsecondsSinceEpoch;
        final deleted = remote['is_deleted'] as bool? ?? false;
        final syncId = remote['sync_id'] as String;
        final revision = remote['revision'] as int;
        final local = await store.find(identity);
        final remoteCursor = data['read_cursor'] as String?;
        final mergedCursor = ConversationPreferencesStore.mergeCursorJson(
          local?.readCursorJson,
          remoteCursor,
        );
        if (local != null && mergedCursor != local.readCursorJson) {
          await (db.update(
            db.conversationPreferences,
          )..where((r) => r.id.equals(local.id))).write(
            ConversationPreferencesCompanion(
              readCursorJson: Value(mergedCursor),
            ),
          );
          await store.applyIdentity(identity);
        }
        if (local != null) {
          final wins = syncLocalEditWins(
            local: Map<String, Object?>.from(payload(local))
              ..remove('read_cursor'),
            localDeleted: local.isDeleted,
            remote: Map<String, Object?>.from(data)..remove('read_cursor'),
            remoteDeleted: deleted,
            remoteUpdatedAt: remote['updated_at'],
          );
          final bookmarkIdentical =
              local.editedAtMicros == editedAt &&
              local.isBookmarked == data['is_bookmarked'] &&
              local.isDeleted == deleted;
          final identical = bookmarkIdentical && mergedCursor == remoteCursor;
          if (!identical && (local.pendingSync || local.syncId != syncId)) {
            AppLogger.instance.event(
              LogEvents.syncPreferenceConflictObserved,
              fields: {
                'count': LogValue.count(1),
                'resolution': LogValue.token(wins ? 'local_won' : 'remote_won'),
              },
            );
          }
          if (wins && !bookmarkIdentical) {
            if (local.syncId == syncId && revision > local.serverRevision) {
              await (db.update(
                db.conversationPreferences,
              )..where((t) => t.id.equals(local.id))).write(
                ConversationPreferencesCompanion(
                  serverRevision: Value(revision),
                  pendingSync: const Value(true),
                ),
              );
            }
            return;
          }
          if (local.syncId == syncId && revision < local.serverRevision) return;
        }
        await db
            .into(db.conversationPreferences)
            .insertOnConflictUpdate(
              ConversationPreferencesCompanion.insert(
                id: local == null ? const Value.absent() : Value(local.id),
                identity: identity,
                syncId: syncId,
                isBookmarked: data['is_bookmarked'] as bool,
                editedAtMicros: editedAt,
                readCursorJson: Value(mergedCursor),
                serverRevision: Value(revision),
                pendingSync: Value(mergedCursor != remoteCursor),
                isDeleted: Value(deleted),
              ),
            );
        owner();
        await store.applyIdentity(identity);
      });

  Future<int> pull(BigInt? horizon) async {
    final elapsed = Stopwatch()..start();
    var count = 0;
    AppLogger.instance.event(
      LogEvents.syncPreferencePullStarted,
      fields: {'count': LogValue.count(0)},
    );
    try {
      final cursors = CursorManager(db);
      final cursor = await cursors.getCursor(type);
      if (horizon == null && cursor.isV2) {
        throw const SyncHorizonUnavailableException();
      }
      await for (final page in SyncRemotePager.pages(
        buildQuery: () {
          var query = supabase.from(table).select().eq('user_id', owner());
          if (horizon != null && cursor.isV2) {
            query = query.gt('change_seq', cursor.changeSeq.toString());
          }
          return query;
        },
        keyset: horizon == null
            ? const SyncRemoteKeyset.timestamp()
            : SyncRemoteKeyset.sequence(upperBound: horizon),
        boundPage: read,
      )) {
        for (final remote in page) {
          await merge(remote, await decrypt(remote));
          count++;
        }
      }
      owner();
      if (horizon != null) await cursors.setChangeSeqCursor(type, horizon);
      await store.applyAll();
      AppLogger.instance.event(
        LogEvents.syncPreferencePullOk,
        fields: {
          'count': LogValue.count(count),
          'duration': LogValue.elapsed(elapsed.elapsed),
        },
      );
      return count;
    } on SyncHorizonUnavailableException catch (error) {
      AppLogger.instance.event(
        LogEvents.syncPullBlocked,
        fields: {
          'entityType': LogValue.token(type),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.syncChangeHorizonUnavailable,
          ),
        },
        error: error,
      );
      rethrow;
    } catch (error) {
      if (error is BoundedRemoteTimeout || error is SyncOwnershipException) {
        rethrow;
      }
      AppLogger.instance.event(
        LogEvents.syncPreferencePullFailed,
        fields: {
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.syncPreferenceFailed),
          'duration': LogValue.elapsed(elapsed.elapsed),
        },
      );
      rethrow;
    }
  }
}
