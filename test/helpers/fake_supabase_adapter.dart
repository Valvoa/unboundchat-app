// SPDX-License-Identifier: MIT
// Hand-written SupabaseClient adapter backed by FakeSyncServerClient.
//
// Translates the fluent `_supabase.from(...).select()...` chains and
// peer surfaces (`.auth.*`, `.channel(...)`, `.rpc(...)`,
// `.storage.from(...)`) used by `sync_service.dart`,
// `sync_auth_service.dart`, and `attachment_sync_service.dart` into the
// in-memory FakeSyncServer primitives.
//
// Coverage (only what the target services actually exercise):
//
//   from(table)
//     .select([cols]) [.eq] [.gt] [.lte] [.inFilter] [.order] [.limit]
//                     [.maybeSingle]   → await → List<Map> or Map?
//     .upsert(payload, onConflict:)    → await → empty List
//     .update(patch) [.eq] [.inFilter] [.select(cols)]
//                                       → await → List<Map>
//
//   auth
//     .currentUser            → FakeUser
//     .currentSession         → FakeSession (expiresAt mutable for tests)
//     .onAuthStateChange      → Stream<AuthState>
//     .refreshSession()       → Future<AuthResponse>
//     .signOut({scope})       → Future<void>
//     .signInWithPassword(    → Future<AuthResponse>
//       email:, password:)
//
//   channel(name)
//     .onPostgresChanges(event:, schema:, table:, filter:, callback:)
//     .subscribe(callback)    → registers + invokes callback synchronously
//                               with RealtimeSubscribeStatus.subscribed
//     .unsubscribe()          → Future<String>
//
//   rpc(fn, params:)
//     'increment_sync_version' → FakeSyncServerClient.incrementSyncVersion
//     'get_sync_change_horizon' → FakeSyncServerClient.getSyncChangeHorizon
//     anything else            → throws UnimplementedError
//
//   storage.from(bucket)
//     .list(path:, searchOptions:)        → Future<List<FileObject>>
//     .uploadBinary(path, bytes, fileOptions:)
//                                         → Future<String> (path)
//     .download(path)                     → Future<Uint8List>
//     .remove(paths)                      → Future<List<FileObject>>
//   Storage uses the FakeSyncServer's per-user storage map
//   (uploadAttachment / downloadAttachment / listAttachments /
//   removeAttachments). The fake's bucket is implicit (one per client);
//   `bucketId` is ignored on the read side and only echoed back to
//   `FileObject.bucketId` for inspection.
//
// Extras: upserts into sync_* tables only thread the canonical sync
// columns (sync_id, encrypted_data, nonce, revision,
// is_deleted, parent FK, updated_at) through the EncryptedRow store.
// `sync_attachments` carries additional columns (encrypted_metadata,
// storage_path, file_size) that the adapter records into a per-table
// `(syncId → extras)` map at upsert time and re-merges into the
// projection at select time. This keeps test-only stitching contained
// inside the adapter rather than polluting the shared FakeSyncServer.
//
// Anything outside this surface falls through to mocktail's `Mock` and
// raises `MissingStubError`, which is the desired failure mode: tests
// that hit a gap fail loudly with a clear message rather than silently
// no-op.

// Mocktail's `Mock` is `@immutable`, but the fluent builders need to
// accumulate filter state across method calls. The classes are private,
// test-only, and not shared across isolates, so the warning isn't
// actionable.
// ignore_for_file: must_be_immutable

import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:mocktail/mocktail.dart';
import 'package:uuid/uuid.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide Headers;
import 'package:unboundchat/services/sync/presigned_s3_blob_store.dart';
import 'package:unboundchat/services/sync/remote_blob_store.dart';

import 'fake_sync_server.dart';

/// Canonical column names threaded through the EncryptedRow store. Anything
/// outside this set in an upsert payload is treated as table-specific extra
/// and routed through [FakeSupabaseAdapter._extras] so the projection can
/// echo it back to readers.
const Set<String> _canonicalColumns = {
  'sync_id',
  'user_id',
  'encrypted_data',
  'nonce',
  'revision',
  'base_revision',
  'is_deleted',
  'updated_at',
  'conversation_sync_id',
  'message_sync_id',
};

/// Maps a `sync_*` table name to its [SyncEntityType]. Returns null for
/// non-entity tables (e.g. `user_sync_profiles`) so callers can branch.
SyncEntityType? _tableToType(String table) {
  switch (table) {
    case 'sync_conversation_preferences':
      return SyncEntityType.conversationPreference;
    case 'sync_conversations':
      return SyncEntityType.conversation;
    case 'sync_messages':
      return SyncEntityType.message;
    case 'sync_folders':
      return SyncEntityType.folder;
    case 'sync_tool_data':
      return SyncEntityType.toolData;
    case 'sync_cost_events':
      return SyncEntityType.costEvent;
    case 'sync_attachments':
      return SyncEntityType.attachment;
    case 'sync_agent_memories':
      return SyncEntityType.agentMemory;
    case 'sync_agent_runs':
      return SyncEntityType.agentRun;
    case 'sync_agent_skills':
      return SyncEntityType.agentSkill;
    case 'sync_agent_skill_files':
      return SyncEntityType.agentSkillFile;
    case 'sync_tasks':
      return SyncEntityType.task;
    case 'sync_workspace_files':
      return SyncEntityType.workspaceFile;
  }
  return null;
}

PostgrestException _toPostgrestException(FakePostgrestException error) {
  return PostgrestException(
    message: error.message,
    code: error.code,
    details: error.details,
    hint: error.hint,
  );
}

/// A SupabaseClient stand-in backed by [FakeSyncServerClient]. The
/// adapter is constructed once per test and passed to `SyncService` and
/// `SyncAuthService` via their `supabase` / `supabaseClient` constructor
/// parameters.
class FakeSupabaseAdapter extends Mock implements SupabaseClient {
  FakeSupabaseAdapter(
    this.client, {
    String? userEmail,
    this.serverRowCap,
    this.ciphertextMigrationStatus = 'disabled',
    this.aadCiphertextMigrationStatus = 'disabled',
  }) : _auth = _FakeGoTrueClient(client, userEmail: userEmail) {
    _storage = _FakeStorageClient(this);
    _presignedS3 = _FakePresignedS3Backend(this);
  }

  /// The underlying FakeSyncServerClient. Tests can use this directly to
  /// pre-seed rows or inject failures.
  final FakeSyncServerClient client;

  /// Optional PostgREST response cap used to exercise pagination contracts.
  int? serverRowCap;
  String ciphertextMigrationStatus;
  String aadCiphertextMigrationStatus;
  Map<String, dynamic>? completedCiphertextMigration;
  String? bootstrapCode;
  bool ciphertextBootstrapCalled = false;
  final List<int> attachmentBlobFinalizationBatchSizes = [];
  final Map<String, int> bootstrapInventorySelectCounts = {};

  /// Column set requested by the most recent bootstrap-inventory select per
  /// table. Lets tests assert projections (e.g. sync_cost_events must not
  /// request the nonexistent `is_deleted` column).
  final Map<String, Set<String>> bootstrapInventoryColumns = {};
  final Map<String, int> fullPayloadSelectCounts = {};
  final Map<String, List<Set<String>?>> fullPayloadSelectSyncIdFilters = {};
  final Map<String, List<Set<String>>> fullPayloadReturnedSyncIds = {};
  RealtimeSubscribeStatus realtimeSubscribeStatus =
      RealtimeSubscribeStatus.subscribed;
  Object? realtimeSubscribeError;

  int bootstrapInventorySelectCount(String table) =>
      bootstrapInventorySelectCounts[table] ?? 0;

  int fullPayloadSelectCount(String table) =>
      fullPayloadSelectCounts[table] ?? 0;

  final _FakeGoTrueClient _auth;
  late final _FakeStorageClient _storage;
  late final _FakePresignedS3Backend _presignedS3;
  final Map<String, _FakeRealtimeChannel> _channels = {};

  /// Production-path blob store backed by the same in-memory object map.
  ///
  /// Calls still traverse `PresignedS3BlobStore`'s sign/PUT/download/delete
  /// contract. Only the edge-function and HTTP endpoints are replaced.
  RemoteBlobStore createPresignedS3BlobStore() {
    return _presignedS3.createStore(this);
  }

  /// `table → syncId → extras` for non-canonical columns supplied via
  /// `.upsert(...)`. Read by [_FakeSelectBuilder] when projecting rows
  /// back to callers that requested non-canonical columns
  /// (`encrypted_metadata`, `storage_path`, `file_size`, etc. on
  /// `sync_attachments`).
  final Map<String, Map<String, Map<String, dynamic>>> _extras = {};

  /// Ordered table reads/writes requested through [from].
  final List<String> requestedTables = [];

  /// Optional test hook invoked immediately before an update evaluates its
  /// filters. Tests use this to model a concurrent server write.
  FutureOr<void> Function(String table)? beforeUpdate;

  /// Optional test hook invoked after an update commits on the fake server.
  FutureOr<void> Function(String table)? afterUpdate;

  /// Optional admission hook before a table request or selected blob function sends.
  FutureOr<void> Function(String operation, String table)? beforeDataRequest;

  /// Optional test hook invoked before a table select executes.
  FutureOr<void> Function(String table)? beforeSelect;

  /// Observes the effective read bounds without replacing server behavior.
  void Function(String table, String columns, Set<String>? syncIds, int limit)?
  onSelectQuery;

  /// Optional test hook for malformed or incomplete projected server rows.
  Map<String, dynamic> Function(String table, Map<String, dynamic> row)?
  selectProjectionTransform;

  /// Optional test hook invoked before an upsert reaches the fake server.
  FutureOr<void> Function(String table)? beforeUpsert;

  /// Observes the actual wire payload before server validation.
  FutureOr<void> Function(String table, List<Map<String, dynamic>> rows)?
  onUpsertPayload;

  /// Optional test hook invoked before the cursor-v2 horizon RPC.
  FutureOr<void> Function()? beforeSyncChangeHorizon;

  /// Optional test hook invoked immediately before a v2 select reaches the
  /// fake server. This can model a row committing between bounded pages.
  FutureOr<void> Function(String table)? beforeV2Select;

  /// Optional test hook invoked after an upsert commits on the fake server.
  FutureOr<void> Function(String table)? afterUpsert;

  /// Optional test hook invoked before an RPC reaches the fake server.
  FutureOr<void> Function(String functionName)? beforeRpc;

  /// Optional test hook invoked after an RPC commits on the fake server.
  FutureOr<void> Function(String functionName)? afterRpc;

  /// Optional test hook invoked before a storage operation reaches the fake.
  FutureOr<void> Function(String operationName)? beforeStorageOperation;

  /// Optional test hook invoked immediately before attachment tombstone
  /// storage pointers are finalized by the server-owned RPC.
  FutureOr<void> Function()? beforeAttachmentBlobFinalization;

  /// Records every payload field that isn't part of [_canonicalColumns]
  /// into the per-table extras side store.
  void _recordExtras(
    String table,
    String syncId,
    Map<String, dynamic> payload,
  ) {
    final extras = <String, dynamic>{};
    for (final entry in payload.entries) {
      if (!_canonicalColumns.contains(entry.key)) {
        extras[entry.key] = entry.value;
      }
    }
    if ((table == 'sync_workspace_files' || table == 'sync_attachments') &&
        payload['is_deleted'] != true) {
      _presignedS3.recordPublication(
        payload[table == 'sync_workspace_files' ? 'blob_path' : 'storage_path']
            as String?,
      );
    }
    if (extras.isEmpty) return;
    final tableExtras = _extras.putIfAbsent(table, () => {});
    final existing = tableExtras[syncId];
    if (existing == null) {
      tableExtras[syncId] = extras;
    } else {
      existing.addAll(extras);
    }
  }

  /// Returns the extras recorded for `(table, syncId)`, or null.
  Map<String, dynamic>? _extrasFor(String table, String syncId) {
    return _extras[table]?[syncId];
  }

  @override
  GoTrueClient get auth => _auth;

  @override
  SupabaseStorageClient get storage => _storage;

  @override
  SupabaseQueryBuilder from(String table) {
    requestedTables.add(table);
    return _FakeQueryBuilder(this, client, table);
  }

  @override
  RealtimeChannel channel(
    String name, {
    RealtimeChannelConfig opts = const RealtimeChannelConfig(),
  }) {
    return _channels.putIfAbsent(
      name,
      () => _FakeRealtimeChannel(this, client, name),
    );
  }

  /// Emits a channel lifecycle status and tears down delivery for terminal
  /// statuses, matching a disconnected Supabase channel.
  Future<void> emitRealtimeStatus(
    RealtimeSubscribeStatus status, {
    Object? error,
  }) async {
    for (final channel in _channels.values.toList()) {
      await channel.emitStatus(status, error: error);
    }
  }

  @override
  Future<String> removeChannel(RealtimeChannel ch) async {
    if (ch is _FakeRealtimeChannel) {
      _channels.remove(ch.name);
      await ch._teardown();
    }
    return 'ok';
  }

  @override
  PostgrestFilterBuilder<T> rpc<T>(
    String fn, {
    Map<String, dynamic>? params,
    dynamic get = false,
  }) {
    _FakeRpcBuilder<T> execute(Future<T> Function() operation) {
      return _FakeRpcBuilder<T>(() async {
        await beforeRpc?.call(fn);
        final result = await operation();
        await afterRpc?.call(fn);
        return result;
      });
    }

    if (fn == 'increment_sync_version') {
      return execute(() async {
        await client.incrementSyncVersion();
        return null as T;
      });
    }
    if (fn == 'get_sync_change_horizon') {
      return execute(() async {
        await beforeSyncChangeHorizon?.call();
        // PostgreSQL `RETURNS TABLE` is represented by PostgREST as a list,
        // even though this RPC always returns exactly one horizon row.
        return <Map<String, dynamic>>[await client.getSyncChangeHorizon()] as T;
      });
    }
    if (fn == 'increment_own_failed_decryption_attempts') {
      return execute(() async {
        final profile = await client.readProfile() ?? <String, dynamic>{};
        final current = (profile['failed_decryption_attempts'] as int?) ?? 0;
        final next = (current + 1).clamp(0, 10).toInt();
        await client.writeProfile({'failed_decryption_attempts': next});
        return next as T;
      });
    }
    if (fn == 'reset_own_failed_decryption_attempts') {
      return execute(() async {
        await client.writeProfile({'failed_decryption_attempts': 0});
        return null as T;
      });
    }
    if (fn == 'is_own_sync_encryption_reset_pending') {
      return execute(() async => client.isEncryptionResetPending as T);
    }

    if (fn == 'bootstrap_sync_ciphertext_session' ||
        fn == 'bootstrap_sync_ciphertext_session_v3' ||
        fn == 'bootstrap_sync_ciphertext_session_v4') {
      ciphertextBootstrapCalled = true;
      return execute(() async {
        final admitted =
            ciphertextMigrationStatus != 'wait' &&
            aadCiphertextMigrationStatus != 'wait';
        if (fn == 'bootstrap_sync_ciphertext_session_v4') {
          return (bootstrapCode ?? (admitted ? 'ok' : 'lease_busy')) as T;
        }
        return admitted as T;
      });
    }
    if (fn == 'activate_argon2id_sync_write_capability' ||
        fn == 'activate_argon2id_sync_write_capability_v3') {
      return execute(
        () async =>
            (ciphertextMigrationStatus == 'ready' ||
                    ciphertextMigrationStatus == 'migrate')
                as T,
      );
    }
    if (fn == 'begin_argon2id_sync_ciphertext_migration' ||
        fn == 'begin_argon2id_sync_ciphertext_migration_v3') {
      return execute(
        () async => <String, dynamic>{'status': ciphertextMigrationStatus} as T,
      );
    }
    if (fn == 'begin_aad_sync_ciphertext_migration') {
      return execute(
        () async =>
            <String, dynamic>{'status': aadCiphertextMigrationStatus} as T,
      );
    }
    if (fn == 'activate_aad_sync_write_capability') {
      return execute(
        () async =>
            (aadCiphertextMigrationStatus == 'ready' ||
                    aadCiphertextMigrationStatus == 'migrate')
                as T,
      );
    }
    if (fn == 'rewrite_sync_ciphertext' || fn == 'rewrite_sync_ciphertext_v3') {
      return execute(() async {
        final table = params?['p_table_name'] as String?;
        final syncId = params?['p_sync_id'] as String?;
        final revision = (params?['p_expected_revision'] as num?)?.toInt();
        final ciphertext = params?['p_ciphertext'] as String?;
        final nonce = params?['p_nonce'] as String?;
        final type = table == null ? null : _tableToType(table);
        if (type == null ||
            syncId == null ||
            revision == null ||
            ciphertext == null ||
            nonce == null) {
          throw StateError('Invalid ciphertext rewrite');
        }
        if (table == 'sync_workspace_files' || table == 'sync_attachments') {
          _presignedS3.validatePublication(
            params?['p_storage_path'] as String?,
            deleted: false,
          );
        }
        final rewritten = client.rewriteCiphertext(
          type: type,
          syncId: syncId,
          expectedRevision: revision,
          encryptedContent: ciphertext,
          nonce: nonce,
        );
        if (rewritten && table == 'sync_attachments') {
          _recordExtras(table!, syncId, {
            'encrypted_metadata': ciphertext,
            'storage_path': params?['p_storage_path'],
          });
        }
        if (rewritten && table == 'sync_workspace_files') {
          _recordExtras(table!, syncId, {
            'blob_path': params?['p_storage_path'],
          });
        }
        return rewritten as T;
      });
    }
    if (fn == 'finalize_own_attachment_blob_deletions') {
      return execute(() async {
        await beforeAttachmentBlobFinalization?.call();
        final items = params?['p_items'];
        if (items is! List || items.isEmpty || items.length > 500) {
          throw StateError('Invalid attachment blob finalization');
        }
        attachmentBlobFinalizationBatchSizes.add(items.length);
        final seen = <String>{};
        var finalized = 0;
        for (final value in items) {
          if (value is! Map) {
            throw StateError('Invalid attachment blob finalization');
          }
          final syncId = value['sync_id'] as String?;
          final revision = (value['revision'] as num?)?.toInt();
          final storagePath = value['storage_path'] as String?;
          if (syncId == null ||
              syncId.isEmpty ||
              revision == null ||
              revision < 1 ||
              storagePath == null ||
              !storagePath.startsWith('${client.userId}/') ||
              !seen.add(syncId)) {
            throw StateError('Invalid attachment blob finalization');
          }
          final extras = _extrasFor('sync_attachments', syncId);
          if (extras?['storage_path'] != storagePath ||
              !client.canFinalizeAttachmentBlobDeletion(
                syncId: syncId,
                expectedRevision: revision,
              )) {
            continue;
          }
          extras!['storage_path'] = null;
          finalized++;
        }
        return finalized as T;
      });
    }
    if (fn == 'complete_argon2id_sync_ciphertext_migration') {
      return execute(() async {
        completedCiphertextMigration = Map<String, dynamic>.from(
          params ?? const {},
        );
        ciphertextMigrationStatus = 'ready';
        return true as T;
      });
    }
    if (fn == 'complete_aad_sync_ciphertext_migration') {
      return execute(() async {
        completedCiphertextMigration = Map<String, dynamic>.from(
          params ?? const {},
        );
        aadCiphertextMigrationStatus = 'ready';
        return true as T;
      });
    }
    if (fn == 'initialize_own_sync_encryption_v3') {
      return execute(() async {
        if (params?['p_expected_owner'] != client.userId ||
            auth.currentUser == null) {
          throw const PostgrestException(
            code: '42501',
            message: 'sync_identity_owner_mismatch',
          );
        }
        final expectedGeneration = params?['p_expected_generation'];
        if (expectedGeneration is! int || expectedGeneration < 0) {
          throw const PostgrestException(
            code: '22023',
            message: 'sync_identity_generation_required',
          );
        }
        client.requireEncryptionIdentityGeneration(expectedGeneration);
        final nextSalt = params?['p_encryption_salt'] as String?;
        final verifierCiphertext = params?['p_verifier_ciphertext'] as String?;
        final verifierNonce = params?['p_verifier_nonce'] as String?;
        final resetNonce = params?['p_reset_nonce'] as String?;
        final resetGeneration = (params?['p_reset_generation'] as num?)
            ?.toInt();
        if (nextSalt == null ||
            nextSalt.isEmpty ||
            nextSalt == 'DELETED' ||
            verifierCiphertext == null ||
            verifierCiphertext.isEmpty ||
            verifierNonce == null ||
            verifierNonce.isEmpty) {
          throw StateError('Invalid encryption identity');
        }
        client.validateEncryptionIdentityInitialization(
          resetNonce: resetNonce,
          resetGeneration: resetGeneration,
        );
        final profile = await client.readProfile();
        final existingSalt = profile?['encryption_salt'] as String?;
        final existingVerifierCiphertext =
            profile?['verifier_ciphertext'] as String?;
        final existingVerifierNonce = profile?['verifier_nonce'] as String?;
        final isDeleted = profile?['is_deleted'] == true;
        final existingVerifierUnset =
            (existingVerifierCiphertext == null ||
                existingVerifierCiphertext.isEmpty) &&
            (existingVerifierNonce == null || existingVerifierNonce.isEmpty);
        final exactIdentityRetry =
            existingSalt == nextSalt &&
            existingVerifierCiphertext == verifierCiphertext &&
            existingVerifierNonce == verifierNonce;
        final canInitialize =
            profile == null ||
            (isDeleted && client.isEncryptionResetPending) ||
            (!isDeleted &&
                (existingSalt == null ||
                    existingSalt.isEmpty ||
                    exactIdentityRetry ||
                    (existingSalt == nextSalt && existingVerifierUnset)));
        if (!canInitialize) {
          throw StateError('Existing encryption identity cannot be replaced');
        }
        client.validateEncryptionIdentityInitialization(
          resetNonce: resetNonce,
          resetGeneration: resetGeneration,
        );
        client.requireEncryptionIdentityGeneration(expectedGeneration);
        await client.writeProfile({
          'id': client.userId,
          'encryption_salt': nextSalt,
          'is_deleted': false,
          'failed_decryption_attempts': 0,
          'verifier_ciphertext': verifierCiphertext,
          'verifier_nonce': verifierNonce,
        });
        client.completeEncryptionIdentityInitialization(
          resetNonce: resetNonce,
          resetGeneration: resetGeneration,
        );
        client.throwIfEncryptionIdentityResponseLost();
        if (null is T) return null as T;
        return [
              {
                'encryption_salt': nextSalt,
                'is_deleted': false,
                'reset_generation': expectedGeneration,
              },
            ]
            as T;
      });
    }
    if (fn == 'wipe_own_sync_data') {
      return execute(() async {
        return await client.wipeAllSyncData(
              resetNonce: params?['p_reset_nonce'] as String?,
            )
            as T;
      });
    }
    return execute(() async {
      throw UnimplementedError(
        'FakeSupabaseAdapter: rpc("$fn") not implemented',
      );
    });
  }
}

class _FakePresignedS3Backend {
  _FakePresignedS3Backend(this._adapter);

  final FakeSupabaseAdapter _adapter;
  FakeSyncServerClient get _client => _adapter.client;
  final Map<String, String> _logicalKeys = {};
  final Set<String> _finalized = {};
  final Set<String> _published = {};
  final Set<String> _retired = {};
  final Map<String, Uint8List> _objects = {};
  final Map<String, String> _signedKeys = {};
  var _nextToken = 0;

  RemoteBlobStore createStore(SupabaseClient supabase) {
    final dio = Dio();
    dio.httpClientAdapter = _FakeS3HttpAdapter(_objects, _signedKeys);
    return PresignedS3BlobStore(
      supabase: supabase,
      dio: dio,
      retryDelay: (_) async {},
      retryJitter: () => 0.5,
      invokeFunction: _invoke,
    );
  }

  Future<Map<String, dynamic>> _invoke(
    String action,
    Map<String, dynamic> body,
  ) async {
    switch (action) {
      case 'sign-upload':
        if (_adapter.beforeDataRequest case final beforeRequest?) {
          await beforeRequest('function', action);
        }
        var key = _ownedKey(body['key']);
        final contentLength = body['contentLength'];
        final contentType = body['contentType'];
        if (contentLength is! int ||
            contentLength < 0 ||
            contentType is! String) {
          throw const FunctionException(
            status: 400,
            details: {'error': 'invalid_upload_contract'},
          );
        }
        _requireWriteAccess();
        final generation = body['resetGeneration'];
        if (generation != null) {
          _requireGeneration(generation);
          final logical = key;
          key =
              '${_client.userId}/.sync-generation/$generation/'
              '${const Uuid().v4()}/${key.substring(_client.userId.length + 1)}';
          _logicalKeys[key] = logical;
        } else {
          if (_retired.contains(key)) {
            throw const FunctionException(status: 409);
          }
          _logicalKeys[key] = key;
        }
        return {
          if (generation != null) 'storageKey': key,
          'resetGeneration': ?generation,
          'url': _sign(key),
          'headers': {
            Headers.contentLengthHeader: contentLength.toString(),
            Headers.contentTypeHeader: contentType,
          },
        };
      case 'finalize-upload':
        final key = _ownedKey(body['storageKey']);
        _requireWriteAccess();
        _requireGeneration(body['resetGeneration']);
        if (!_logicalKeys.containsKey(key) ||
            !_objects.containsKey(key) ||
            _retired.contains(key)) {
          throw const FunctionException(status: 409);
        }
        _finalized.add(key);
        return {'storageKey': key, 'resetGeneration': body['resetGeneration']};
      case 'cleanup-status':
        if (_adapter.beforeDataRequest case final beforeRequest?) {
          await beforeRequest('function', action);
        }
        _requireDeleteAccess();
        final current = await _currentKeys();
        return {
          'pending': _logicalKeys.keys
              .where(
                (key) =>
                    !current.contains(key) &&
                    (_retired.contains(key) || !_published.contains(key)),
              )
              .length
              .clamp(0, 4097),
        };
      case 'forget-workspace':
        _requireDeleteAccess();
        final prefix = '${_client.userId}/workspace/${body['syncId']}/';
        final keys = _logicalKeys.entries
            .where((entry) => entry.value.startsWith(prefix))
            .map((entry) => entry.key)
            .toList();
        return _claimAndDelete(keys);
      case 'sign-download':
        final key = _ownedKey(body['key']);
        _requireReadAccess();
        return {'url': _sign(key)};
      case 'delete':
        final keys = body['keys'];
        if (keys is! List) {
          throw const FunctionException(
            status: 400,
            details: {'error': 'invalid_keys'},
          );
        }
        final ownedKeys = keys.map(_ownedKey).toList(growable: false);
        _requireDeleteAccess();
        return _claimAndDelete(ownedKeys);
      case 'list':
        final prefix = _ownedKey(body['prefix']);
        _requireReadAccess();
        final keys =
            _objects.keys
                .where((key) => key.startsWith(prefix))
                .toList(growable: false)
              ..sort();
        return {'keys': keys};
      default:
        throw FunctionException(
          status: 400,
          details: {'error': 'unsupported_action', 'action': action},
        );
    }
  }

  void _requireGeneration(Object? generation) {
    if (generation != '${_client.resetGeneration}') {
      throw const FunctionException(status: 409);
    }
  }

  void validatePublication(String? key, {required bool deleted}) {
    if (key == null || deleted) return;
    if (_retired.contains(key)) {
      throw const PostgrestException(
        code: 'PT409',
        message: 'sync_blob_key_retired',
      );
    }
    if (key.contains('/.sync-generation/')) {
      if (!key.startsWith(
            '${_client.userId}/.sync-generation/${_client.resetGeneration}/',
          ) ||
          !_finalized.contains(key)) {
        throw const PostgrestException(
          code: 'PT409',
          message: 'sync_blob_not_finalized',
        );
      }
    }
  }

  void recordPublication(String? key) {
    if (key != null && !_retired.contains(key)) _published.add(key);
  }

  Future<Set<String>> _currentKeys() async {
    final current = <String>{};
    for (final type in [
      SyncEntityType.workspaceFile,
      SyncEntityType.attachment,
    ]) {
      final rows = await _client.pull(type: type, limit: 100000);
      final table = type == SyncEntityType.workspaceFile
          ? 'sync_workspace_files'
          : 'sync_attachments';
      for (final row in rows.rows.where((row) => !row.isDeleted)) {
        final extras = _adapter._extras[table]?[row.syncId];
        final key =
            extras?[type == SyncEntityType.workspaceFile
                ? 'blob_path'
                : 'storage_path'];
        if (key is String) current.add(key);
      }
    }
    return current;
  }

  Future<Map<String, dynamic>> _claimAndDelete(List<String> keys) async {
    final current = await _currentKeys();
    final claimed = keys.where((key) => !current.contains(key)).toList();
    for (final key in claimed) {
      _retired.add(key);
      _objects.remove(key);
    }
    // Simulated purge leaves the issued-upload settlement unknown, as SQL does.
    return {'deleted': claimed.length, 'pending': claimed.length};
  }

  String _ownedKey(Object? value) {
    if (value is! String ||
        (value != _client.userId && !value.startsWith('${_client.userId}/'))) {
      throw const FunctionException(
        status: 403,
        details: {'error': 'invalid_object_key'},
      );
    }
    return value;
  }

  void _requireWriteAccess() {
    _requireAccess('sync_write_denied', _client.authorizeBlobWrite);
  }

  void _requireReadAccess() {
    _requireAccess('sync_read_denied', _client.authorizeBlobRead);
  }

  void _requireDeleteAccess() {
    _requireAccess('sync_delete_denied', _client.authorizeBlobDelete);
  }

  void _requireAccess(String errorCode, void Function() authorize) {
    try {
      authorize();
    } on Object catch (error) {
      if (error is! FakeAuthException && error is! FakePostgrestException) {
        rethrow;
      }
      throw FunctionException(status: 403, details: {'error': errorCode});
    }
  }

  String _sign(String key) {
    final token = 'signed-${_nextToken++}';
    _signedKeys[token] = key;
    return 'https://fake-s3.invalid/$token';
  }
}

class _FakeS3HttpAdapter implements HttpClientAdapter {
  _FakeS3HttpAdapter(this._objects, this._signedKeys);

  final Map<String, Uint8List> _objects;
  final Map<String, String> _signedKeys;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final token = options.uri.pathSegments.lastOrNull;
    final key = token == null ? null : _signedKeys[token];
    if (key == null) return ResponseBody.fromBytes(const [], 403);

    if (options.method == 'PUT') {
      final builder = BytesBuilder(copy: false);
      if (requestStream != null) {
        await for (final chunk in requestStream) {
          builder.add(chunk);
        }
      }
      _objects[key] = builder.takeBytes();
      return ResponseBody.fromBytes(const [], 200);
    }
    if (options.method == 'GET') {
      final bytes = _objects[key];
      return ResponseBody.fromBytes(
        bytes ?? const [],
        bytes == null ? 404 : 200,
      );
    }
    return ResponseBody.fromBytes(const [], 405);
  }

  @override
  void close({bool force = false}) {}
}

// ─────────────────────────────────────────────────────────────────────
// Query builders
// ─────────────────────────────────────────────────────────────────────

/// Result of `.from(table)`. Returns specialized builders for each verb.
class _FakeQueryBuilder extends Mock implements SupabaseQueryBuilder {
  _FakeQueryBuilder(this._adapter, this._client, this._table);

  final FakeSupabaseAdapter _adapter;
  final FakeSyncServerClient _client;
  final String _table;

  @override
  PostgrestFilterBuilder<PostgrestList> select([String columns = '*']) {
    return _FakeSelectBuilder<PostgrestList>(
      _adapter,
      _client,
      _table,
      columns: columns,
    );
  }

  @override
  PostgrestFilterBuilder<int> count([CountOption option = CountOption.exact]) {
    return _FakeSelectBuilder<int>(
      _adapter,
      _client,
      _table,
      columns: 'sync_id, updated_at',
      countOnly: true,
    );
  }

  @override
  PostgrestFilterBuilder<dynamic> upsert(
    Object values, {
    String? onConflict,
    bool ignoreDuplicates = false,
    bool defaultToNull = true,
  }) {
    return _FakeUpsertBuilder<dynamic>(
      _adapter,
      _client,
      _table,
      values,
      ignoreDuplicates: ignoreDuplicates,
    );
  }

  @override
  PostgrestFilterBuilder<dynamic> update(Map values) {
    return _FakeUpdateBuilder<dynamic>(_adapter, _client, _table, values);
  }
}

/// Common base for the fluent select/update/upsert builders. Holds the
/// accumulated filter state and forwards `Future` methods to an internal
/// `_execute()` so `await builder` runs the request.
abstract class _FakeFluent<T> extends Mock
    implements PostgrestFilterBuilder<T> {
  _FakeFluent(this.adapter, this.client, this.table);

  final FakeSupabaseAdapter adapter;
  final FakeSyncServerClient client;
  final String table;

  final List<({String col, Object val})> eqFilters = [];
  final List<({String col, Object val})> gtFilters = [];
  final List<({String col, Object val})> gteFilters = [];
  final List<({String col, Object val})> lteFilters = [];
  final List<({String col, List vals})> inFilters = [];
  final List<String> orFilters = [];
  int? limitCount;
  String? orderCol;
  bool orderAscending = true;
  bool wantsMaybeSingle = false;

  /// Subclasses execute the accumulated request and return the result.
  Future<T> execute();

  // ── PostgrestFilterBuilder method overrides ──────────────────────────

  @override
  PostgrestFilterBuilder<T> eq(String column, Object value) {
    eqFilters.add((col: column, val: value));
    return this;
  }

  @override
  PostgrestFilterBuilder<T> gt(String column, Object value) {
    gtFilters.add((col: column, val: value));
    return this;
  }

  @override
  PostgrestFilterBuilder<T> gte(String column, Object value) {
    gteFilters.add((col: column, val: value));
    return this;
  }

  @override
  PostgrestFilterBuilder<T> lte(String column, Object value) {
    lteFilters.add((col: column, val: value));
    return this;
  }

  @override
  PostgrestFilterBuilder<T> or(String filters, {String? referencedTable}) {
    if (referencedTable != null) {
      throw UnimplementedError('Referenced-table OR filters are not supported');
    }
    orFilters.add(filters);
    return this;
  }

  @override
  PostgrestFilterBuilder<T> inFilter(String column, List values) {
    inFilters.add((col: column, vals: values));
    return this;
  }

  @override
  PostgrestTransformBuilder<T> order(
    String column, {
    bool ascending = false,
    bool nullsFirst = false,
    String? referencedTable,
  }) {
    orderCol = column;
    orderAscending = ascending;
    return this;
  }

  @override
  PostgrestTransformBuilder<T> limit(int count, {String? referencedTable}) {
    limitCount = count;
    return this;
  }

  // ── Future interface ────────────────────────────────────────────────
  //
  // PostgrestBuilder implements Future<T>. Mocktail's noSuchMethod returns
  // dummy values for then/catchError/etc. — but `await builder` calls
  // `then`, so we must override it ourselves to actually run the request.

  @override
  Future<R> then<R>(
    FutureOr<R> Function(T value) onValue, {
    Function? onError,
  }) => execute().then(onValue, onError: onError);

  @override
  Future<T> catchError(Function onError, {bool Function(Object error)? test}) =>
      execute().catchError(onError, test: test);

  @override
  Future<T> whenComplete(FutureOr<void> Function() action) =>
      execute().whenComplete(action);

  @override
  Future<T> timeout(Duration timeLimit, {FutureOr<T> Function()? onTimeout}) =>
      execute().timeout(timeLimit, onTimeout: onTimeout);

  @override
  Stream<T> asStream() => execute().asStream();
}

/// `select(...).eq(...).gt(...).order(...).limit(...).[maybeSingle()]`.
/// Reads from the fake's per-entity store. The `.select('sync_id')`
/// variant returns only the `sync_id` column to support the count path.
class _FakeSelectBuilder<T> extends _FakeFluent<T> {
  _FakeSelectBuilder(
    super.adapter,
    super.client,
    super.table, {
    required this.columns,
    this.countOnly = false,
  });

  final String columns;
  final bool countOnly;

  @override
  PostgrestFilterBuilder<Map<String, dynamic>?> maybeSingle() {
    wantsMaybeSingle = true;
    // Return self with a different reified T. We cheat by re-typing — the
    // caller awaits this so the runtime cast on the result is what
    // matters.
    return _MaybeSingleAdapter<Map<String, dynamic>?>(this);
  }

  @override
  PostgrestTransformBuilder<Map<String, dynamic>> single() =>
      _SingleAdapter(this);

  /// Computes the response without type-casting to T. Used by
  /// [_MaybeSingleAdapter] which needs to cast to its own (different) T.
  Future<dynamic> _fetch() async {
    if (adapter.beforeDataRequest case final beforeRequest?) {
      await beforeRequest('select', table);
    }
    await adapter.beforeSelect?.call(table);
    // Profile table is special-cased.
    if (table == 'user_sync_profiles') {
      if (adapter.ciphertextMigrationStatus == 'ready' &&
          !adapter.ciphertextBootstrapCalled) {
        return wantsMaybeSingle ? null : <Map<String, dynamic>>[];
      }
      final profile = await client.readProfile();
      if (wantsMaybeSingle) {
        return profile;
      }
      return profile == null ? <Map<String, dynamic>>[] : [profile];
    }

    final type = _tableToType(table);
    if (type == null) {
      throw UnimplementedError(
        'FakeSupabaseAdapter: select from "$table" not implemented',
      );
    }

    // Figure out the cursor (gt('updated_at', iso)) if any. The fake's
    // pull() takes `since: DateTime?` so we translate the string.
    DateTime? since;
    for (final filter in [...gtFilters, ...gteFilters]) {
      if (filter.col == 'updated_at' && filter.val is String) {
        since = DateTime.parse(filter.val as String);
      }
    }
    DateTime? afterUpdatedAt;
    int? afterChangeSeq;
    String? afterSyncId;
    final continuationPattern = RegExp(
      r'^([a-z_]+)\.gt\."([^"]+)",and\(([a-z_]+)\.eq\."([^"]+)",sync_id\.gt\."([^"]+)"\)$',
    );
    for (final filter in orFilters) {
      final match = continuationPattern.firstMatch(filter);
      if (match == null ||
          match.group(1) != match.group(3) ||
          match.group(2) != match.group(4)) {
        throw UnimplementedError(
          'FakeSupabaseAdapter: unsupported OR filter "$filter"',
        );
      }
      final primaryColumn = match.group(1)!;
      final primaryValue = match.group(2)!;
      if (primaryColumn == 'updated_at') {
        afterUpdatedAt = DateTime.parse(primaryValue);
      } else if (primaryColumn == 'change_seq') {
        afterChangeSeq = int.parse(primaryValue);
      } else {
        throw UnimplementedError(
          'FakeSupabaseAdapter: unsupported continuation column '
          '"$primaryColumn"',
        );
      }
      afterSyncId = match.group(5)!;
    }

    // For "fetch parent by sync_id" pattern, do a direct row lookup.
    String? bySyncId;
    for (final filter in eqFilters) {
      if (filter.col == 'sync_id' && filter.val is String) {
        bySyncId = filter.val as String;
      }
    }
    final inFilterSyncIds = inFilters
        .where((f) => f.col == 'sync_id')
        .expand((f) => f.vals.cast<String>())
        .toList();

    bool? isDeleted;
    for (final filter in eqFilters) {
      if (filter.col == 'is_deleted' && filter.val is bool) {
        isDeleted = filter.val as bool;
      }
    }

    final requestedLimit = countOnly ? 0x7fffffff : limitCount ?? 1000;
    final serverRowCap = countOnly ? null : adapter.serverRowCap;
    final pullLimit = serverRowCap == null || requestedLimit <= serverRowCap
        ? requestedLimit
        : serverRowCap;
    final requestedSyncIds = bySyncId != null
        ? {bySyncId}
        : inFilterSyncIds.isNotEmpty
        ? inFilterSyncIds.toSet()
        : null;
    adapter.onSelectQuery?.call(
      table,
      columns,
      requestedSyncIds,
      requestedLimit,
    );
    final isV2Query =
        gtFilters.any((filter) => filter.col == 'change_seq') ||
        lteFilters.any((filter) => filter.col == 'change_seq');
    // A bootstrap metadata request is a metadata-only projection (a subset of
    // the known inventory columns, always including sync_id + change_seq) with
    // an upper bound but no lower bound on change_seq. sync_cost_events omits
    // is_deleted (append-only, no such column), so match the column SET rather
    // than one exact string.
    const knownMetadataColumns = {
      'sync_id',
      'revision',
      'is_deleted',
      'updated_at',
      'change_seq',
    };
    final requestedColumns = columns
        .split(',')
        .map((column) => column.trim())
        .where((column) => column.isNotEmpty)
        .toSet();
    final isBootstrapInventory =
        columns != '*' &&
        requestedColumns.contains('sync_id') &&
        requestedColumns.contains('change_seq') &&
        requestedColumns.every(knownMetadataColumns.contains) &&
        !gtFilters.any((filter) => filter.col == 'change_seq') &&
        lteFilters.any((filter) => filter.col == 'change_seq');
    if (isBootstrapInventory) {
      adapter.bootstrapInventoryColumns[table] = requestedColumns;
      await adapter.beforeV2Select?.call(table);
      final upperInclusive = lteFilters
          .where((filter) => filter.col == 'change_seq')
          .map((filter) => int.parse(filter.val.toString()))
          .first;
      adapter.bootstrapInventorySelectCounts.update(
        table,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
      final inventory = await client.bootstrapInventory(
        type: type,
        upTo: upperInclusive,
        afterChangeSeq: afterChangeSeq,
        afterSyncId: afterSyncId,
        limit: pullLimit,
      );
      final projected = inventory.map((row) => row.toJson()).toList();
      if (wantsMaybeSingle) {
        return projected.isEmpty ? null : projected.first;
      }
      return projected;
    }

    if (columns == '*') {
      adapter.fullPayloadSelectCounts.update(
        table,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
      adapter.fullPayloadSelectSyncIdFilters
          .putIfAbsent(table, () => [])
          .add(
            requestedSyncIds == null
                ? null
                : Set<String>.from(requestedSyncIds),
          );
    }
    late List<StoredRow> rows;
    if (isV2Query) {
      await adapter.beforeV2Select?.call(table);
      final lowerExclusive = gtFilters
          .where((filter) => filter.col == 'change_seq')
          .map((filter) => int.parse(filter.val.toString()))
          .firstOrNull;
      final upperInclusive = lteFilters
          .where((filter) => filter.col == 'change_seq')
          .map((filter) => int.parse(filter.val.toString()))
          .firstOrNull;
      if (upperInclusive == null) {
        throw StateError(
          'FakeSupabaseAdapter: v2 select requires change_seq upper bound',
        );
      }
      final pulled = await client.pullV2(
        type: type,
        lowerExclusive: lowerExclusive ?? 0,
        upperInclusive: upperInclusive,
        afterChangeSeq: afterChangeSeq,
        afterSyncId: afterSyncId,
        syncIds: requestedSyncIds,
        isDeleted: isDeleted,
        limit: pullLimit,
      );
      rows = pulled.rows;
    } else {
      final pulled = await client.pull(
        type: type,
        since: since,
        afterUpdatedAt: afterUpdatedAt,
        afterSyncId: afterSyncId,
        syncIds: requestedSyncIds,
        isDeleted: isDeleted,
        limit: pullLimit,
      );
      rows = pulled.rows;
    }

    if (bySyncId != null) {
      rows = rows.where((r) => r.syncId == bySyncId).toList();
    }
    if (inFilterSyncIds.isNotEmpty) {
      rows = rows.where((r) => inFilterSyncIds.contains(r.syncId)).toList();
    }
    if (isDeleted != null) {
      rows = rows.where((r) => r.isDeleted == isDeleted).toList();
    }
    if (limitCount != null) {
      rows = rows.take(limitCount!).toList();
    }
    if (columns == '*') {
      adapter.fullPayloadReturnedSyncIds
          .putIfAbsent(table, () => [])
          .add(rows.map((row) => row.syncId).toSet());
    }

    // Project rows to Map shape that mirrors production columns. The
    // production code reads `sync_id`, `encrypted_data`, `nonce`,
    // `revision`, `updated_at`, `is_deleted`, `conversation_sync_id`
    // (for messages/tool_data). The fake doesn't track every column,
    // so we project only what we know — plus any extras captured at
    // upsert time (e.g. `encrypted_metadata`, `storage_path`,
    // `file_size` on `sync_attachments`).
    final projected = rows.map((r) {
      final base = <String, dynamic>{
        // Preserve the established wildcard fixture; owner checks must request
        // user_id explicitly rather than relying on a filter to return it.
        if (requestedColumns.contains('user_id')) 'user_id': client.userId,
        'sync_id': r.syncId,
        'encrypted_data': r.encryptedContent,
        'nonce': r.nonce,
        'revision': r.revision,
        'is_deleted': r.isDeleted,
        'updated_at': r.serverUpdatedAt.toUtc().toIso8601String(),
      };
      if (isV2Query) {
        base['change_seq'] = r.changeSeq;
      }
      if (r.parentSyncId != null) {
        if (type == SyncEntityType.message ||
            type == SyncEntityType.toolData ||
            type == SyncEntityType.agentRun) {
          base['conversation_sync_id'] = r.parentSyncId;
        } else if (type == SyncEntityType.attachment) {
          base['message_sync_id'] = r.parentSyncId;
        }
      }
      final extras = adapter._extrasFor(table, r.syncId);
      if (extras != null) base.addAll(extras);
      // If only a subset of columns was selected, narrow the projection
      // (mostly so .select('sync_id') returns only [{sync_id: ...}, ...]
      // as the production count path expects).
      final Map<String, dynamic> projectedRow;
      if (columns != '*' && !columns.contains(',')) {
        projectedRow = <String, dynamic>{columns: base[columns]};
      } else if (columns != '*' && columns.contains(',')) {
        final cols = columns.split(',').map((c) => c.trim()).toList();
        projectedRow = {for (final c in cols) c: base[c]};
      } else {
        projectedRow = base;
      }
      return adapter.selectProjectionTransform?.call(table, projectedRow) ??
          projectedRow;
    }).toList();

    if (wantsMaybeSingle) {
      return projected.isEmpty ? null : projected.first;
    }
    return projected;
  }

  @override
  Future<T> execute() async {
    final result = await _fetch();
    return (countOnly ? (result as List).length : result) as T;
  }
}

/// Adapts an already-built `_FakeSelectBuilder` to return a
/// `maybeSingle`-typed Future (`Map<String,dynamic>?` vs List).
/// Mocktail's type system makes returning a re-typed self awkward, so
/// we wrap.
class _MaybeSingleAdapter<T> extends _FakeFluent<T> {
  _MaybeSingleAdapter(this._inner)
    : super(_inner.adapter, _inner.client, _inner.table);
  final _FakeSelectBuilder _inner;

  @override
  PostgrestFilterBuilder<T> setHeader(String key, String value) => this;

  @override
  Future<T> execute() async {
    _inner.wantsMaybeSingle = true;
    return (await _inner._fetch()) as T;
  }
}

/// A required ACK read must reject an absent or ambiguous row like PostgREST.
class _SingleAdapter extends _FakeFluent<Map<String, dynamic>> {
  _SingleAdapter(this._inner)
    : super(_inner.adapter, _inner.client, _inner.table);
  final _FakeSelectBuilder _inner;

  @override
  Future<Map<String, dynamic>> execute() async {
    _inner.wantsMaybeSingle = false;
    final rows = await _inner._fetch() as List;
    if (rows.length != 1) {
      throw const PostgrestException(
        message: 'Expected exactly one row',
        code: 'PGRST116',
      );
    }
    return Map<String, dynamic>.from(rows.single as Map);
  }
}

/// `upsert(payload, onConflict:)`. Translates the payload into an
/// [EncryptedRow] and calls `client.push()` for the right entity type.
class _FakeUpsertBuilder<T> extends _FakeFluent<T> {
  _FakeUpsertBuilder(
    super.adapter,
    super.client,
    super.table,
    this.payload, {
    required this.ignoreDuplicates,
  });
  final Object payload;
  final bool ignoreDuplicates;

  @override
  Future<T> execute() async {
    if (adapter.beforeDataRequest case final beforeRequest?) {
      await beforeRequest('upsert', table);
    }
    await adapter.beforeUpsert?.call(table);
    final maps = _normalizePayload(payload);
    await adapter.onUpsertPayload?.call(table, maps);
    // user_sync_profiles upserts merge into the profile row.
    if (table == 'user_sync_profiles') {
      try {
        for (final m in maps) {
          await client.writeProfileAsClient(m);
        }
      } on FakePostgrestException catch (error) {
        throw _toPostgrestException(error);
      }
      return <Map<String, dynamic>>[] as T;
    }
    final type = _tableToType(table);
    if (type == null) {
      // upserts on non-entity tables aren't expected; bail clearly.
      throw UnimplementedError(
        'FakeSupabaseAdapter: upsert into "$table" not implemented',
      );
    }
    for (final map in maps) {
      if (table == 'sync_workspace_files' || table == 'sync_attachments') {
        adapter._presignedS3.validatePublication(
          map[table == 'sync_workspace_files' ? 'blob_path' : 'storage_path']
              as String?,
          deleted: map['is_deleted'] == true,
        );
      }
    }
    final rows = maps.map(_mapToEncryptedRow).toList();
    late PushResult result;
    try {
      result = await client.push(
        type: type,
        batch: rows,
        ignoreDuplicates: ignoreDuplicates,
      );
    } on FakePostgrestException catch (error) {
      throw _toPostgrestException(error);
    }
    if (result.rejected.isNotEmpty) {
      final rejection = result.rejected.first;
      final isConflict = rejection.reason == RejectionReason.conflict;
      throw PostgrestException(
        message: isConflict
            ? 'SYNC_REVISION_CONFLICT'
            : 'SYNC_PARENT_NOT_ACTIVE',
        code: isConflict ? 'PT409' : '23503',
        details: isConflict
            ? 'stored_revision=${rejection.serverRevision}'
            : rejection.reason.name,
      );
    }

    // Capture any non-canonical columns supplied in the accepted payload
    // (e.g. encrypted_metadata / storage_path / file_size on
    // sync_attachments) so a later `.select(...)` round-trip can echo
    // them back.
    for (final m in maps) {
      final syncId = m['sync_id'] as String?;
      if (syncId == null) continue;
      adapter._recordExtras(table, syncId, m);
    }
    await adapter.afterUpsert?.call(table);
    return <Map<String, dynamic>>[] as T;
  }
}

/// `update(patch).eq(...).eq(...).[inFilter(...)].[select(cols)]`. The
/// only callers in scope are:
///   1. user_sync_profiles update (sync_version manual bump / last_sync_at)
///   2. sync_messages cascade delete (`is_deleted: true`)
///   3. sync_attachments cascade delete
///   4. sync_tool_data cascade delete
class _FakeUpdateBuilder<T> extends _FakeFluent<T> {
  _FakeUpdateBuilder(super.adapter, super.client, super.table, this.patch);
  final Map patch;
  String? _selectAfter;

  @override
  PostgrestTransformBuilder<PostgrestList> select([String columns = '*']) {
    _selectAfter = columns;
    return _FakeUpdateSelectAdapter(this);
  }

  @override
  Future<T> execute() async {
    if (table == 'user_sync_profiles') {
      await adapter.beforeUpdate?.call(table);
      final existing = await client.readProfile();
      if (existing == null) {
        return <Map<String, dynamic>>[] as T;
      }
      for (final filter in eqFilters) {
        final actual = filter.col.endsWith('_revision')
            ? existing[filter.col] ?? 0
            : existing[filter.col];
        if (filter.col == 'id') {
          if (filter.val != client.userId) {
            return <Map<String, dynamic>>[] as T;
          }
        } else if (actual != filter.val) {
          return <Map<String, dynamic>>[] as T;
        }
      }
      if (patch.containsKey('verifier_ciphertext') ||
          patch.containsKey('verifier_nonce')) {
        final oldCiphertext = existing['verifier_ciphertext'] as String?;
        final oldNonce = existing['verifier_nonce'] as String?;
        final nextCiphertext =
            patch['verifier_ciphertext'] as String? ?? oldCiphertext;
        final nextNonce = patch['verifier_nonce'] as String? ?? oldNonce;
        final oldVerifierUnset =
            (oldCiphertext == null || oldCiphertext.isEmpty) &&
            (oldNonce == null || oldNonce.isEmpty);
        final exactRetry =
            nextCiphertext == oldCiphertext && nextNonce == oldNonce;
        if ((!oldVerifierUnset && !exactRetry) ||
            nextCiphertext == null ||
            nextCiphertext.isEmpty ||
            nextNonce == null ||
            nextNonce.isEmpty) {
          throw StateError('Existing encryption identity cannot be replaced');
        }
      }
      try {
        await client.writeProfileAsClient(Map<String, dynamic>.from(patch));
      } on FakePostgrestException catch (error) {
        throw _toPostgrestException(error);
      }
      await adapter.afterUpdate?.call(table);
      if (_selectAfter != null) {
        final updated = (await client.readProfile())!;
        if (_selectAfter == '*') {
          return [updated] as T;
        }
        final selectedColumns = _selectAfter!
            .split(',')
            .map((column) => column.trim());
        return [
              <String, dynamic>{
                for (final column in selectedColumns) column: updated[column],
              },
            ]
            as T;
      }
      return <Map<String, dynamic>>[] as T;
    }

    final type = _tableToType(table);
    if (type == null) {
      throw UnimplementedError(
        'FakeSupabaseAdapter: update on "$table" not implemented',
      );
    }

    await adapter.beforeUpdate?.call(table);

    // Cascade-delete style update — find every row matching the
    // accumulated filters, then push the soft-delete patch.
    final pulled = await client.pull(type: type, limit: 100000);
    final matching = <StoredRow>[];
    for (final row in pulled.rows) {
      if (!_rowMatchesFilters(row, type)) continue;
      matching.add(row);
    }

    // Apply canonical ciphertext fields when present; partial maintenance
    // updates preserve the stored ciphertext.
    final submittedIsDeleted = patch['is_deleted'] as bool?;
    final submittedCiphertext = patch['encrypted_data'] as String?;
    final submittedNonce = patch['nonce'] as String?;
    final pushedRevision = patch['revision'] as int?;
    final submittedBaseRevision = patch['base_revision'] as int?;
    final pushBatch = matching.map((r) {
      return EncryptedRow(
        syncId: r.syncId,
        encryptedContent: submittedCiphertext ?? r.encryptedContent,
        nonce: submittedNonce ?? r.nonce,
        isDeleted: submittedIsDeleted ?? r.isDeleted,
        revision: pushedRevision ?? r.revision + 1,
        baseRevision: submittedBaseRevision,
        parentSyncId: r.parentSyncId,
      );
    }).toList();
    if (pushBatch.isNotEmpty) {
      try {
        await client.push(type: type, batch: pushBatch);
      } on FakePostgrestException catch (error) {
        throw _toPostgrestException(error);
      }
    }
    for (final row in matching) {
      adapter._recordExtras(
        table,
        row.syncId,
        Map<String, dynamic>.from(patch),
      );
    }
    await adapter.afterUpdate?.call(table);

    if (_selectAfter != null) {
      // Used by the cascade-delete path: it reads back the sync_ids of
      // rows that were marked deleted to apply further cascades.
      return matching
              .map((r) => <String, dynamic>{'sync_id': r.syncId})
              .toList()
          as T;
    }
    return <Map<String, dynamic>>[] as T;
  }

  bool _rowMatchesFilters(StoredRow row, SyncEntityType type) {
    for (final f in eqFilters) {
      switch (f.col) {
        case 'sync_id':
          if (row.syncId != f.val) return false;
          break;
        case 'is_deleted':
          if (row.isDeleted != (f.val == true)) return false;
          break;
        case 'revision':
          if (row.revision != f.val) return false;
          break;
        case 'conversation_sync_id':
          if (type == SyncEntityType.message ||
              type == SyncEntityType.toolData ||
              type == SyncEntityType.agentRun) {
            if (row.parentSyncId != f.val) return false;
          }
          break;
        case 'message_sync_id':
          if (type == SyncEntityType.attachment) {
            if (row.parentSyncId != f.val) return false;
          }
          break;
        case 'user_id':
          // user scope is enforced by the FakeSyncServerClient itself.
          break;
        default:
          // Unknown column — be lenient.
          break;
      }
    }
    for (final f in inFilters) {
      if (f.col == 'message_sync_id' && type == SyncEntityType.attachment) {
        if (!f.vals.contains(row.parentSyncId)) return false;
      }
      if (f.col == 'sync_id') {
        if (!f.vals.contains(row.syncId)) return false;
      }
    }
    return true;
  }
}

class _FakeUpdateSelectAdapter extends _FakeFluent<PostgrestList> {
  _FakeUpdateSelectAdapter(this._inner)
    : super(_inner.adapter, _inner.client, _inner.table);

  final _FakeUpdateBuilder _inner;

  @override
  Future<PostgrestList> execute() async {
    return (await _inner.execute()) as PostgrestList;
  }
}

/// Translates a Map payload (from `.upsert(map)`) into an [EncryptedRow].
EncryptedRow _mapToEncryptedRow(Map<String, dynamic> m) {
  return EncryptedRow(
    syncId: m['sync_id'] as String,
    encryptedContent:
        m['encrypted_data'] as String? ??
        m['encrypted_content'] as String? ??
        '',
    nonce: m['nonce'] as String? ?? '',
    isDeleted: m['is_deleted'] == true,
    revision: m['revision'] as int? ?? 1,
    baseRevision: m['base_revision'] as int?,
    parentSyncId:
        (m['conversation_sync_id'] as String?) ??
        (m['message_sync_id'] as String?),
  );
}

/// Upsert accepts either a single map or a list of maps.
List<Map<String, dynamic>> _normalizePayload(Object payload) {
  if (payload is Map) return [Map<String, dynamic>.from(payload)];
  if (payload is List) {
    return payload.map((e) => Map<String, dynamic>.from(e as Map)).toList();
  }
  throw ArgumentError('Unsupported payload type: ${payload.runtimeType}');
}

// ─────────────────────────────────────────────────────────────────────
// RPC
// ─────────────────────────────────────────────────────────────────────

class _FakeRpcBuilder<T> extends Mock implements PostgrestFilterBuilder<T> {
  _FakeRpcBuilder(this._exec);
  final Future<T> Function() _exec;

  @override
  PostgrestFilterBuilder<T> setHeader(String key, String value) => this;

  @override
  Future<R> then<R>(
    FutureOr<R> Function(T value) onValue, {
    Function? onError,
  }) => _exec().then(onValue, onError: onError);

  @override
  Future<T> catchError(Function onError, {bool Function(Object error)? test}) =>
      _exec().catchError(onError, test: test);

  @override
  Future<T> whenComplete(FutureOr<void> Function() action) =>
      _exec().whenComplete(action);

  @override
  Future<T> timeout(Duration timeLimit, {FutureOr<T> Function()? onTimeout}) =>
      _exec().timeout(timeLimit, onTimeout: onTimeout);

  @override
  Stream<T> asStream() => _exec().asStream();
}

// ─────────────────────────────────────────────────────────────────────
// Auth
// ─────────────────────────────────────────────────────────────────────

class _FakeGoTrueClient extends Mock implements GoTrueClient {
  _FakeGoTrueClient(this._client, {String? userEmail}) {
    _user = _FakeUser(_client.userId, userEmail);
    _session = _FakeSession(_user, _client.userId);

    // Re-emit fake auth events as Supabase AuthState. Note the fake's
    // FakeAuthEventKind.sessionExpired has no direct AuthChangeEvent —
    // we map it to signedOut so subscribers see a transition.
    _stateSub = _client.authStateChanges().listen((evt) {
      late AuthChangeEvent change;
      switch (evt.kind) {
        case FakeAuthEventKind.signedIn:
          change = AuthChangeEvent.signedIn;
          break;
        case FakeAuthEventKind.signedOut:
          change = AuthChangeEvent.signedOut;
          break;
        case FakeAuthEventKind.tokenRefreshed:
          change = AuthChangeEvent.tokenRefreshed;
          break;
        case FakeAuthEventKind.sessionExpired:
          change = AuthChangeEvent.signedOut;
          break;
      }
      _stateController.add(
        AuthState(change, _client.isAuthenticated ? _session : null),
      );
    });
  }

  final FakeSyncServerClient _client;
  late final _FakeUser _user;
  late final _FakeSession _session;
  StreamSubscription? _stateSub;
  final StreamController<AuthState> _stateController =
      StreamController<AuthState>.broadcast();

  @override
  User? get currentUser => _client.isAuthenticated ? _user : null;

  @override
  Session? get currentSession => _client.isAuthenticated ? _session : null;

  @override
  Stream<AuthState> get onAuthStateChange => _stateController.stream;

  @override
  Future<AuthResponse> refreshSession([String? refreshToken]) async {
    await _client.refreshSession();
    return AuthResponse(session: _session, user: _user);
  }

  @override
  Future<void> signOut({SignOutScope scope = SignOutScope.local}) async {
    await _client.signOut();
  }

  @override
  Future<AuthResponse> signUp({
    String? email,
    String? phone,
    required String password,
    String? emailRedirectTo,
    Map<String, dynamic>? data,
    String? captchaToken,
    OtpChannel channel = OtpChannel.sms,
  }) async {
    return AuthResponse(session: _session, user: _user);
  }

  @override
  Future<AuthResponse> signInWithPassword({
    String? email,
    String? phone,
    required String password,
    String? captchaToken,
  }) async {
    // The fake server is already "authenticated" for the userId on
    // construction. We just expose a session here so the caller's
    // post-sign-in checks pass. Tests that need to inspect the email
    // pass it via FakeSupabaseAdapter(client, userEmail: ...).
    return AuthResponse(session: _session, user: _user);
  }

  @override
  Future<void> dispose() async {
    await _stateSub?.cancel();
    await _stateController.close();
  }
}

class _FakeUser extends Mock implements User {
  _FakeUser(this._id, this._email);
  final String _id;
  final String? _email;

  @override
  String get id => _id;

  @override
  String? get email => _email;
}

class _FakeSession extends Mock implements Session {
  _FakeSession(this._user, this._userId);
  final User _user;
  final String _userId;
  int? _expiresAt = (DateTime.now().millisecondsSinceEpoch ~/ 1000) + 3600;

  /// Mutable so tests can simulate "expires in 30s" then assert that
  /// `ensureValidToken()` triggers a refresh. Pass `null` to clear.
  void setExpiresAt(int? v) => _expiresAt = v;

  @override
  int? get expiresAt => _expiresAt;

  @override
  User get user => _user;

  @override
  String get accessToken => 'fake-access-$_userId';

  @override
  String? get refreshToken => 'fake-refresh-$_userId';
}

// ─────────────────────────────────────────────────────────────────────
// Realtime channel
// ─────────────────────────────────────────────────────────────────────

class _FakeRealtimeChannel extends Mock implements RealtimeChannel {
  _FakeRealtimeChannel(this._adapter, this._client, this.name);

  final FakeSupabaseAdapter _adapter;
  final FakeSyncServerClient _client;
  final String name;

  void Function(PostgresChangePayload)? _onChangeCallback;
  StreamSubscription<ProfileChangeEvent>? _profileSub;
  void Function(RealtimeSubscribeStatus, Object?)? _statusCallback;

  @override
  RealtimeChannel onPostgresChanges({
    required PostgresChangeEvent event,
    String? schema,
    String? table,
    PostgresChangeFilter? filter,
    List<PostgresChangeFilter>? filters,
    List<String>? select,
    required void Function(PostgresChangePayload payload) callback,
  }) {
    _onChangeCallback = callback;
    return this;
  }

  @override
  RealtimeChannel subscribe([
    void Function(RealtimeSubscribeStatus, Object?)? callback,
    Duration? timeout,
  ]) {
    _statusCallback = callback;
    // Wire profile-change fan-out to the registered callback. The
    // PostgresChangePayload is synthesized from each ProfileChangeEvent
    // by reading the fake's current profile shape — that's the surface
    // production code actually inspects (newRecord['sync_version'],
    // newRecord['is_deleted'], newRecord['encryption_salt']).
    _profileSub = _client.profileChanges().listen((evt) async {
      if (_onChangeCallback == null) return;
      final profile = await _client.readProfile() ?? <String, dynamic>{};
      final newRecord = <String, dynamic>{
        'id': _client.userId,
        'sync_version': evt.newVersion,
        'is_deleted': profile['is_deleted'] ?? false,
        'encryption_salt': profile['encryption_salt'],
      };
      _onChangeCallback!(
        PostgresChangePayload(
          schema: 'public',
          table: 'user_sync_profiles',
          commitTimestamp: evt.occurredAt,
          eventType: PostgresChangeEvent.update,
          newRecord: newRecord,
          oldRecord: <String, dynamic>{},
          errors: null,
        ),
      );
    });
    if (callback != null) {
      // Fire status callback synchronously so the production code's
      // post-subscribe lifecycle path runs.
      callback(
        _adapter.realtimeSubscribeStatus,
        _adapter.realtimeSubscribeError,
      );
    }
    return this;
  }

  Future<void> emitStatus(
    RealtimeSubscribeStatus status, {
    Object? error,
  }) async {
    _statusCallback?.call(status, error);
    if (status == RealtimeSubscribeStatus.closed ||
        status == RealtimeSubscribeStatus.channelError ||
        status == RealtimeSubscribeStatus.timedOut) {
      await _profileSub?.cancel();
      _profileSub = null;
    }
  }

  @override
  Future<String> unsubscribe([Duration? timeout]) async {
    _statusCallback?.call(RealtimeSubscribeStatus.closed, null);
    await _teardown();
    return 'ok';
  }

  Future<void> _teardown() async {
    await _profileSub?.cancel();
    _profileSub = null;
    _onChangeCallback = null;
    _statusCallback = null;
  }
}

// ─────────────────────────────────────────────────────────────────────
// Storage
// ─────────────────────────────────────────────────────────────────────

/// `SupabaseStorageClient` stand-in. The fake has exactly one bucket per
/// userId (the `sync-attachments` bucket used by AttachmentSyncService),
/// so `bucketId` is mostly cosmetic — it's echoed back to inspectors via
/// `FileObject.bucketId` but storage paths share a single keyspace.
class _FakeStorageClient extends Mock implements SupabaseStorageClient {
  _FakeStorageClient(this._adapter);
  final FakeSupabaseAdapter _adapter;
  final Map<String, _FakeStorageFileApi> _buckets = {};

  @override
  StorageFileApi from(String id) =>
      _buckets.putIfAbsent(id, () => _FakeStorageFileApi(_adapter, id));
}

class _FakeStorageFileApi extends Mock implements StorageFileApi {
  _FakeStorageFileApi(this._adapter, this._bucketId);
  final FakeSupabaseAdapter _adapter;
  final String _bucketId;
  FakeSyncServerClient get _client => _adapter.client;

  FileObject _stubFileObject(String name, {bool isFile = true}) => FileObject(
    name: name,
    bucketId: _bucketId,
    owner: null,
    id: isFile ? name : null,
    updatedAt: null,
    createdAt: null,
    lastAccessedAt: null,
    metadata: null,
    buckets: null,
  );

  @override
  Future<String> uploadBinary(
    String path,
    Uint8List data, {
    FileOptions fileOptions = const FileOptions(),
    int? retryAttempts,
    StorageRetryController? retryController,
  }) async {
    await _adapter.beforeStorageOperation?.call('upload');
    await _client.uploadAttachment(path, data);
    return path;
  }

  @override
  Future<Uint8List> download(
    String path, {
    TransformOptions? transform,
    Map<String, String>? queryParams,
  }) {
    return Future<Uint8List>.sync(() async {
      await _adapter.beforeStorageOperation?.call('download');
      return _client.downloadAttachment(path);
    });
  }

  @override
  Future<List<FileObject>> list({
    String? path,
    SearchOptions searchOptions = const SearchOptions(),
  }) async {
    await _adapter.beforeStorageOperation?.call('list');
    final normalizedPath = (path ?? '').replaceFirst(RegExp(r'/+$'), '');
    final prefix = normalizedPath.isEmpty ? '' : '$normalizedPath/';
    final storedPaths = await _client.listAttachments(prefix);
    final children = <String, bool>{};
    for (final storedPath in storedPaths) {
      final relativePath = storedPath.substring(prefix.length);
      if (relativePath.isEmpty) continue;
      final separator = relativePath.indexOf('/');
      final name = separator < 0
          ? relativePath
          : relativePath.substring(0, separator);
      children[name] = separator < 0;
    }
    final names = children.keys.toList()..sort();
    final offset = searchOptions.offset ?? 0;
    Iterable<String> selectedNames = names.skip(offset);
    final limit = searchOptions.limit;
    if (limit != null) selectedNames = selectedNames.take(limit);
    return [
      for (final name in selectedNames)
        _stubFileObject(name, isFile: children[name] ?? false),
    ];
  }

  @override
  Future<List<FileObject>> remove(List<String> paths) async {
    await _adapter.beforeStorageOperation?.call('remove');
    await _client.removeAttachments(paths);
    return paths.map(_stubFileObject).toList();
  }
}
