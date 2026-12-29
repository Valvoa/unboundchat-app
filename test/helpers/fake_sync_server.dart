// SPDX-License-Identifier: MIT
// In-memory replacement for the Supabase sync surface that
// `lib/services/sync/sync_service.dart` (and peer services) talks to.
//
// This file deliberately does NOT implement `SupabaseClient`. Its API is
// the *server-side* contract: push/pull/storage/auth/sync_version
// primitives. Tests can interact with it directly, and the SupabaseClient
// adapter glue (see Session 4 of the cleanup roadmap) translates fluent
// `_supabase.from(...).select()...` chains into these primitives.
//
// Coverage of the Supabase surface SyncService et al. exercise — each
// entry below is supported by a primitive on `FakeSyncServer` /
// `FakeSyncServerClient`:
//
//   Tables (encrypted rows): sync_conversations, sync_messages,
//     sync_folders, sync_tool_data, sync_cost_events, sync_attachments
//     → FakeSyncServerClient.push() / .pull() with SyncEntityType
//
//   Profile: user_sync_profiles (sync_version, is_deleted,
//     encryption_salt, verifier_*, encrypted_settings_*)
//     → FakeSyncServerClient.readProfile() / .writeProfile() and
//       .currentSyncVersion() / .incrementSyncVersion()
//
//   Realtime: channel('profile_changes_<userId>') on user_sync_profiles
//     → FakeSyncServerClient.profileChanges() stream
//
//   RPC: increment_sync_version(p_user_id)
//     → FakeSyncServerClient.incrementSyncVersion() (with rpcUnavailable
//       failure injection forcing the manual-update fallback path)
//
//   Cursor v2: per-user committed change head, bounded `(change_seq, sync_id)`
//     pulls, metadata-only bootstrap inventory, and horizon RPC
//     → FakeSyncServerClient.getSyncChangeHorizon() / .pullV2() /
//       .bootstrapInventory()
//
//   Storage: bucket 'sync-attachments' (upload/download/list/remove)
//     → FakeSyncServerClient.uploadAttachment / downloadAttachment /
//       listAttachments / removeAttachments
//
//   Auth: currentUser, currentSession.expiresAt, onAuthStateChange,
//     signOut, refreshSession
//     → FakeSyncServerClient.isAuthenticated, .expireSession,
//       .refreshSession, .authStateChanges, .signOut
//
// What the fake does NOT model (out of scope; mock per-test as needed):
//   - OAuth provider redirects (signInWithOAuth / signInWithIdToken).
//     A `MockSupabaseClient` stub is the right shape for those.
//   - PostgREST query DSL semantics beyond filter-by-syncId/parent and
//     order-by-updated_at-ascending. The adapter is responsible for
//     translating SyncService's fluent chains into these reads.

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

/// Sync entity types — names match the singular strings used in the
/// production `SyncStateTable.entity_type` column ('folder',
/// 'conversation', etc.) so test code can interoperate with the local
/// Drift state when needed.
enum SyncEntityType {
  folder('folder'),
  conversation('conversation'),
  conversationPreference('conversation_preference'),
  message('message'),
  toolData('tool_data'),
  costEvent('cost_event'),
  attachment('attachment'),
  agentMemory('agent_memory'),
  agentRun('agent_run'),
  agentSkill('agent_skill'),
  agentSkillFile('agent_skill_file'),
  task('task'),
  workspaceFile('workspace_file');

  const SyncEntityType(this.wireName);

  /// The string value stored in `sync_state.entity_type`.
  final String wireName;

  /// True if this entity has a parent that must already exist on the
  /// server when it is pushed. Used by the fake to enforce FK semantics.
  bool get hasParent => switch (this) {
    SyncEntityType.message ||
    SyncEntityType.toolData => true, // both reference conversation_sync_id
    SyncEntityType.attachment => true, // references message_sync_id
    _ => false,
  };

  /// The entity type whose `syncId` must be present in `parentSyncId`
  /// when pushing this entity. Null for entities without a parent.
  SyncEntityType? get parentType => switch (this) {
    SyncEntityType.message ||
    SyncEntityType.toolData => SyncEntityType.conversation,
    SyncEntityType.attachment => SyncEntityType.message,
    _ => null,
  };

  /// Whether this table participates in the v2 per-user change sequence.
  ///
  /// Attachments retain their separate v1/inventory workflow.
  bool get hasChangeSeq => this != SyncEntityType.attachment;

  String get tableName => switch (this) {
    SyncEntityType.folder => 'sync_folders',
    SyncEntityType.conversation => 'sync_conversations',
    SyncEntityType.conversationPreference => 'sync_conversation_preferences',
    SyncEntityType.message => 'sync_messages',
    SyncEntityType.toolData => 'sync_tool_data',
    SyncEntityType.costEvent => 'sync_cost_events',
    SyncEntityType.attachment => 'sync_attachments',
    SyncEntityType.agentMemory => 'sync_agent_memories',
    SyncEntityType.agentRun => 'sync_agent_runs',
    SyncEntityType.agentSkill => 'sync_agent_skills',
    SyncEntityType.agentSkillFile => 'sync_agent_skill_files',
    SyncEntityType.task => 'sync_tasks',
    SyncEntityType.workspaceFile => 'sync_workspace_files',
  };
}

/// Categories of injectable failure for a single upcoming operation.
/// After triggering once, the injected failure is consumed and the
/// next operation behaves normally.
enum FakeFailure {
  /// Throws a synthetic network error while a push is in flight. The entire
  /// statement is rolled back, matching PostgreSQL/PostgREST atomicity.
  networkDropMidBatch,

  /// Next call throws a `FakeAuthException(code: 'refresh_token_not_found')`.
  /// Subsequent calls remain expired until [FakeSyncServerClient.refreshSession]
  /// is called.
  authExpired,

  /// Next push/pull throws a `FakeSchemaMismatchException` so callers
  /// can verify schema-drift detection.
  schemaVersionMismatch,

  /// The next metadata-only cursor-v2 bootstrap inventory page fails before
  /// returning any rows.
  bootstrapInventoryUnavailable,

  /// Next call throws `FakePostgrestException(code: '42501')`,
  /// equivalent to an RLS gate rejection.
  postgrestForbidden,

  /// `incrementSyncVersion` throws a `FakeRpcUnavailableException` to
  /// exercise the manual `.update({'sync_version': ...})` fallback path.
  rpcUnavailable,

  /// The next encryption-profile lookup fails before returning row state.
  profileReadUnavailable,

  /// The transactional remote-wipe RPC fails before mutating any row.
  remoteWipeUnavailable,

  /// The encryption identity commit succeeds but its response is lost.
  encryptionIdentityResponseLost,

  /// Closes the realtime stream, causing listeners to see `onDone`.
  /// Use to verify reconnect logic.
  realtimeDropped,
}

/// Outcome of a single pushed row.
enum RejectionReason {
  /// Legacy conflict signal retained for older tests. Current mutable
  /// sync rows accept stale writes as later writes and bump the server
  /// revision instead of rejecting them.
  conflict,

  /// Parent `parentSyncId` not found on the server for this user.
  fkMissing,

  /// Schema-version mismatch surfaced during push (typically via
  /// the `schemaVersionMismatch` failure injection).
  schemaMismatch,

  /// RLS-style rejection — typically via `postgrestForbidden` injection.
  forbidden,
}

/// Synthetic auth exception thrown by [FakeSyncServerClient] when the
/// session is expired or after the `authExpired` failure is injected.
class FakeAuthException implements Exception {
  FakeAuthException({required this.code, required this.message});

  /// Mirrors the `code` field of `supabase_flutter`'s `AuthException`.
  /// `refresh_token_not_found` is the value SyncAuthService special-cases.
  final String code;
  final String message;

  @override
  String toString() => 'FakeAuthException($code): $message';
}

/// Thrown when the server's schema version diverges from what the client
/// expects. The real Supabase backend never raises a uniformly-named
/// exception for this; the production code detects it from missing
/// columns. The fake gives tests a single, typed signal to assert on.
class FakeSchemaMismatchException implements Exception {
  FakeSchemaMismatchException(this.message);
  final String message;
  @override
  String toString() => 'FakeSchemaMismatchException: $message';
}

/// PostgREST-style failure. `code` mirrors PostgREST's `code` field; the
/// real exception is `PostgrestException` from package:postgrest.
class FakePostgrestException implements Exception {
  FakePostgrestException({
    required this.code,
    required this.message,
    this.details,
    this.hint,
  });
  final String code;
  final String message;
  final String? details;
  final String? hint;
  @override
  String toString() => 'FakePostgrestException($code): $message';
}

/// Raised by [FakeSyncServerClient.incrementSyncVersion] when the
/// `rpcUnavailable` failure is injected so the caller can fall through
/// to a direct profile update.
class FakeRpcUnavailableException implements Exception {
  FakeRpcUnavailableException(this.message);
  final String message;
  @override
  String toString() => 'FakeRpcUnavailableException: $message';
}

/// Synthetic network drop raised mid-batch. Tests should treat this as
/// equivalent to a real `SocketException` from `dart:io`.
class FakeNetworkException implements Exception {
  FakeNetworkException(this.message);
  final String message;
  @override
  String toString() => 'FakeNetworkException: $message';
}

/// One row of an encrypted sync batch. The fake stores these verbatim:
/// it never decrypts. `encryptedContent` and `nonce` are opaque base64
/// strings.
class EncryptedRow {
  EncryptedRow({
    required this.syncId,
    required this.encryptedContent,
    required this.nonce,
    this.isDeleted = false,
    this.revision = 1,
    this.baseRevision,
    this.parentSyncId,
  });

  /// Stable per-entity identifier (UUID in production). The fake uses
  /// `(user_id, sync_id)` as the dedup key for upsert and conflict.
  final String syncId;

  /// Opaque base64 ciphertext. Whatever the test supplied; not parsed.
  final String encryptedContent;

  /// Opaque base64 nonce. Whatever the test supplied; not parsed.
  final String nonce;

  /// Soft-delete marker.
  final bool isDeleted;

  /// Client-proposed revision. The server assigns the actual next revision.
  final int revision;

  /// Authoritative server revision on which this mutation was based.
  final int? baseRevision;

  /// `conversation_sync_id` for messages/tool_data, `message_sync_id`
  /// for attachments. Null for entities without a parent.
  final String? parentSyncId;
}

/// Authoritative subscription row evaluated by `public.can_user_sync(UUID)`.
///
/// The fields and predicate intentionally mirror the latest deployed function
/// rather than the client subscription model. In particular, a nominal `isPro`
/// flag is not enough: paid access needs verified production RevenueCat
/// provenance.
class FakeSyncSubscription {
  const FakeSyncSubscription({
    this.isPro = false,
    this.planId = 'free',
    this.status = 'none',
    this.subscriptionExpiresAt,
    this.hasPromoAccess = false,
    this.promoAccessExpiresAt,
    this.trialExpiresAt,
    this.trialStartedAt,
    this.billingSource,
    this.billingVerifiedAt,
    this.revenuecatProductId,
    this.revenuecatEntitlementId,
    this.revenuecatEnvironment,
    this.revenuecatObservedAtMs,
    this.syncWriteFormatCompatible = true,
  });

  factory FakeSyncSubscription.verifiedMonthly({DateTime? expiresAt}) {
    return FakeSyncSubscription(
      isPro: true,
      planId: 'pro_monthly',
      status: 'active',
      subscriptionExpiresAt:
          expiresAt ?? DateTime.utc(9999, DateTime.december, 31),
      billingSource: 'revenuecat',
      billingVerifiedAt: DateTime.utc(2020),
      revenuecatProductId: 'pro_subscription:monthly-plan',
      revenuecatEntitlementId: 'UnboundChat Pro',
      revenuecatEnvironment: 'production',
      revenuecatObservedAtMs: 1,
    );
  }

  final bool isPro;
  final String planId;
  final String status;
  final DateTime? subscriptionExpiresAt;
  final bool hasPromoAccess;
  final DateTime? promoAccessExpiresAt;
  final DateTime? trialExpiresAt;
  final DateTime? trialStartedAt;
  final String? billingSource;
  final DateTime? billingVerifiedAt;
  final String? revenuecatProductId;
  final String? revenuecatEntitlementId;
  final String? revenuecatEnvironment;
  final int? revenuecatObservedAtMs;
  final bool syncWriteFormatCompatible;

  bool canSyncAt(DateTime transactionTimestamp) {
    if (!syncWriteFormatCompatible) return false;

    final hasVerifiedActiveBilling =
        billingSource == 'revenuecat' &&
        billingVerifiedAt != null &&
        revenuecatEnvironment == 'production' &&
        ((planId == 'pro_monthly' &&
                revenuecatProductId == 'pro_subscription:monthly-plan') ||
            (planId == 'pro_yearly' &&
                {
                  'pro_subscription:yearly-plan',
                  'pro_yearly_web',
                }.contains(revenuecatProductId))) &&
        isPro &&
        {'active', 'cancelled', 'grace_period'}.contains(status) &&
        revenuecatEntitlementId == 'UnboundChat Pro' &&
        (revenuecatObservedAtMs ?? 0) > 0 &&
        subscriptionExpiresAt != null &&
        subscriptionExpiresAt!.isAfter(transactionTimestamp);
    if (hasVerifiedActiveBilling) return true;

    final hasVerifiedExpiredBilling =
        billingSource == 'revenuecat' &&
        billingVerifiedAt != null &&
        revenuecatEnvironment == 'production' &&
        planId == 'free' &&
        !isPro &&
        status == 'expired' &&
        {
          'pro_subscription:monthly-plan',
          'pro_subscription:yearly-plan',
          'pro_yearly_web',
        }.contains(revenuecatProductId) &&
        revenuecatEntitlementId == 'UnboundChat Pro' &&
        (revenuecatObservedAtMs ?? 0) > 0 &&
        subscriptionExpiresAt != null &&
        !subscriptionExpiresAt!.isAfter(transactionTimestamp);

    if (hasPromoAccess &&
        (promoAccessExpiresAt == null ||
            promoAccessExpiresAt!.isAfter(transactionTimestamp))) {
      return true;
    }

    final activeTrial =
        trialStartedAt != null &&
        {'none', 'active'}.contains(status) &&
        ((trialExpiresAt != null &&
                trialExpiresAt!.isAfter(transactionTimestamp)) ||
            (trialExpiresAt == null && planId == 'trial'));
    if (activeTrial) return true;

    if (hasVerifiedExpiredBilling &&
        subscriptionExpiresAt!
            .add(const Duration(days: 7))
            .isAfter(transactionTimestamp)) {
      return true;
    }

    return !hasPromoAccess &&
        promoAccessExpiresAt != null &&
        promoAccessExpiresAt!
            .add(const Duration(days: 7))
            .isAfter(transactionTimestamp);
  }
}

/// A row as it lives on the server: an [EncryptedRow] plus server-assigned
/// cursor metadata.
class StoredRow extends EncryptedRow {
  StoredRow({
    required super.syncId,
    required super.encryptedContent,
    required super.nonce,
    required this.serverUpdatedAt,
    required this.changeSeq,
    super.isDeleted,
    super.revision,
    super.parentSyncId,
  });

  /// Server-assigned timestamp, used by the pull cursor (`> since`).
  final DateTime serverUpdatedAt;

  /// Server-assigned v2 change sequence. Attachment rows use the documented
  /// sentinel `0` because `sync_attachments` has no v2 `change_seq` column.
  final int changeSeq;
}

/// Per-row outcome included in [PushResult.rejected].
class RejectedRow {
  RejectedRow({
    required this.syncId,
    required this.reason,
    this.serverRevision,
  });

  final String syncId;
  final RejectionReason reason;

  /// For `conflict` rejections, the revision of the server row that
  /// won. Callers can fetch the server row and reconcile.
  final int? serverRevision;
}

/// Result of [FakeSyncServerClient.push].
class PushResult {
  PushResult({
    required this.acceptedSyncIds,
    required this.rejected,
    required this.serverUpdatedAt,
    required this.newSyncVersion,
  });

  final List<String> acceptedSyncIds;
  final List<RejectedRow> rejected;

  /// Timestamp the server assigned to *every* accepted row in this
  /// batch (the fake assigns one tick per push).
  final DateTime serverUpdatedAt;

  /// `sync_version` after this push. Equal to the version before the
  /// push when the batch was a no-op (every row rejected).
  final int newSyncVersion;
}

/// Result of [FakeSyncServerClient.pull].
class PullResult {
  PullResult({
    required this.rows,
    required this.newCursor,
    required this.reachedEnd,
  });

  /// Rows ordered by `serverUpdatedAt` ascending.
  final List<StoredRow> rows;

  /// The new cursor the caller should persist. Equal to the maximum
  /// `serverUpdatedAt` in [rows]; null when the pull was empty.
  final DateTime? newCursor;

  /// True when this pull drained everything past the supplied cursor.
  /// False if more rows are available (i.e., [rows].length == limit).
  final bool reachedEnd;
}

/// Result of a bounded cursor-v2 pull.
class PullResultV2 {
  PullResultV2({required this.rows, required this.reachedEnd});

  /// Rows ordered by `(changeSeq, syncId)` ascending.
  final List<StoredRow> rows;

  /// True when fewer than the requested limit were returned.
  final bool reachedEnd;

  /// Keyset continuation values for the final row, or null for an empty page.
  int? get lastChangeSeq => rows.isEmpty ? null : rows.last.changeSeq;
  String? get lastSyncId => rows.isEmpty ? null : rows.last.syncId;
}

/// Metadata-only row used by legacy-to-v2 bootstrap reconciliation.
///
/// This type intentionally has no ciphertext or nonce fields.
class InventoryRow {
  InventoryRow({
    required this.syncId,
    required this.revision,
    required this.isDeleted,
    required this.updatedAt,
    required this.changeSeq,
  });

  final String syncId;
  final int revision;
  final bool isDeleted;
  final DateTime updatedAt;
  final int changeSeq;

  Map<String, dynamic> toJson() => {
    'sync_id': syncId,
    'revision': revision,
    'is_deleted': isDeleted,
    'updated_at': updatedAt.toUtc().toIso8601String(),
    'change_seq': changeSeq,
  };
}

/// Realtime payload emitted on every `sync_version` change.
class ProfileChangeEvent {
  ProfileChangeEvent({
    required this.oldVersion,
    required this.newVersion,
    required this.occurredAt,
  });

  final int oldVersion;
  final int newVersion;
  final DateTime occurredAt;
}

/// Auth-state change emitted by [FakeSyncServerClient.authStateChanges].
enum FakeAuthEventKind { signedIn, signedOut, tokenRefreshed, sessionExpired }

class FakeAuthEvent {
  FakeAuthEvent({required this.kind, required this.occurredAt});
  final FakeAuthEventKind kind;
  final DateTime occurredAt;
}

/// In-memory state shared across all clients for a single `userId`.
class _UserState {
  _UserState({required this.subscription});

  final Map<SyncEntityType, Map<String, _StoredRowImpl>> rows = {
    for (final t in SyncEntityType.values) t: <String, _StoredRowImpl>{},
  };
  final Map<String, Uint8List> storage = {};
  int syncVersion = 0;
  int committedHead = 0;
  int backfillHead = 0;
  Map<String, dynamic> profile = {};
  final StreamController<ProfileChangeEvent> profileStream =
      StreamController<ProfileChangeEvent>.broadcast();
  final StreamController<FakeAuthEvent> authStream =
      StreamController<FakeAuthEvent>.broadcast();
  bool sessionExpired = false;
  bool encryptionResetPending = false;
  int resetGeneration = 0;
  String? resetNonce;
  FakeSyncSubscription? subscription;
}

/// Internal row representation. Distinct from [StoredRow] only so the
/// fake can mutate server cursor metadata while keeping the public type
/// immutable.
class _StoredRowImpl {
  _StoredRowImpl({
    required this.syncId,
    required this.encryptedContent,
    required this.nonce,
    required this.serverUpdatedAt,
    required this.changeSeq,
    required this.isDeleted,
    required this.revision,
    this.parentSyncId,
  });

  String encryptedContent;
  String nonce;
  bool isDeleted;
  int revision;
  String? parentSyncId;
  DateTime serverUpdatedAt;
  int changeSeq;
  final String syncId;

  _StoredRowImpl copy() => _StoredRowImpl(
    syncId: syncId,
    encryptedContent: encryptedContent,
    nonce: nonce,
    serverUpdatedAt: serverUpdatedAt,
    changeSeq: changeSeq,
    isDeleted: isDeleted,
    revision: revision,
    parentSyncId: parentSyncId,
  );

  StoredRow toStoredRow() => StoredRow(
    syncId: syncId,
    encryptedContent: encryptedContent,
    nonce: nonce,
    serverUpdatedAt: serverUpdatedAt,
    changeSeq: changeSeq,
    isDeleted: isDeleted,
    revision: revision,
    parentSyncId: parentSyncId,
  );
}

class _PushSnapshot {
  _PushSnapshot(_UserState state)
    : rows = {
        for (final entry in state.rows.entries)
          entry.key: {
            for (final row in entry.value.entries) row.key: row.value.copy(),
          },
      },
      syncVersion = state.syncVersion,
      committedHead = state.committedHead,
      backfillHead = state.backfillHead;

  final Map<SyncEntityType, Map<String, _StoredRowImpl>> rows;
  final int syncVersion;
  final int committedHead;
  final int backfillHead;

  void restore(_UserState state) {
    for (final entry in state.rows.entries) {
      entry.value
        ..clear()
        ..addAll(rows[entry.key]!);
    }
    state
      ..syncVersion = syncVersion
      ..committedHead = committedHead
      ..backfillHead = backfillHead;
  }
}

/// In-memory replacement for the Supabase backend, sharing state across
/// all clients for the same `userId`. Single-server-per-test:
///
/// ```dart
/// final server = FakeSyncServer.entitled();
/// final alice1 = server.newClient(userId: 'alice');
/// final alice2 = server.newClient(userId: 'alice'); // sees alice1's writes
/// final bob = server.newClient(userId: 'bob');      // isolated from alice
/// ```
class FakeSyncServer {
  FakeSyncServer({
    DateTime Function()? now,
    bool seedDefaultEntitlement = false,
  }) : _now = now ?? DateTime.now,
       _seedDefaultEntitlement = seedDefaultEntitlement;

  factory FakeSyncServer.entitled({DateTime Function()? now}) {
    return FakeSyncServer(now: now, seedDefaultEntitlement: true);
  }

  final DateTime Function() _now;
  final bool _seedDefaultEntitlement;
  final Map<String, _UserState> _users = {};
  final List<FakeFailure> _pendingFailures = [];
  bool _legacyProfileInitializationEnabled = true;
  Future<void>? profileReadBarrier;
  void Function()? onProfileReadStarted;

  /// Returns a fresh handle for [userId]. Multiple handles for the
  /// same `userId` share rows, storage, `sync_version`, and realtime
  /// fan-out.
  FakeSyncServerClient newClient({required String userId}) {
    final state = _users.putIfAbsent(userId, _newUserState);
    return FakeSyncServerClient._(
      userId: userId,
      server: this,
      state: state,
      boundResetGeneration: state.resetGeneration,
    );
  }

  _UserState _newUserState() => _UserState(
    subscription: _seedDefaultEntitlement
        ? FakeSyncSubscription.verifiedMonthly()
        : null,
  );

  /// Seeds or clears the authoritative server subscription row for [userId].
  void setSubscription(String userId, FakeSyncSubscription? subscription) {
    final state = _users.putIfAbsent(userId, _newUserState);
    state.subscription = subscription;
  }

  /// Models the admin-only mixed-version rollout switch.
  void setLegacyProfileInitializationEnabled(bool enabled) {
    _legacyProfileInitializationEnabled = enabled;
  }

  /// Queues a failure to trigger on the next operation that checks
  /// the failure queue. Failures are consumed in FIFO order, one per
  /// triggering operation.
  void injectFailure(FakeFailure failure) {
    _pendingFailures.add(failure);
  }

  /// Pops the next failure if its kind is in [accepts], else returns
  /// null. Used by client methods to consume only failures they handle.
  FakeFailure? _consumeFailureIf(Set<FakeFailure> accepts) {
    for (var i = 0; i < _pendingFailures.length; i++) {
      if (accepts.contains(_pendingFailures[i])) {
        return _pendingFailures.removeAt(i);
      }
    }
    return null;
  }

  // ── Inspection helpers ─────────────────────────────────────────────

  /// Number of rows currently stored for [userId] in [type], including
  /// tombstones. Use for setup verification, not for assertions about
  /// pull semantics.
  int rowCount({required String userId, required SyncEntityType type}) {
    return _users[userId]?.rows[type]?.length ?? 0;
  }

  /// Current `sync_version` for [userId]. Zero if the user has never
  /// pushed.
  int syncVersion(String userId) => _users[userId]?.syncVersion ?? 0;

  /// Current committed cursor-v2 head for [userId].
  int committedHead(String userId) => _users[userId]?.committedHead ?? 0;

  /// Direct row lookup. Useful for asserting the server holds the
  /// expected ciphertext after a sequence of pushes.
  StoredRow? findRow({
    required String userId,
    required SyncEntityType type,
    required String syncId,
  }) {
    return _users[userId]?.rows[type]?[syncId]?.toStoredRow();
  }

  /// Sets both v2 head values for deterministic scenario setup.
  ///
  /// The fake mirrors `backfillHead` to `committedHead` instead of modeling
  /// the migration-only backfill watermark independently.
  void forceChangeHead({required String userId, required int head}) {
    if (head < 0) throw ArgumentError.value(head, 'head', 'must be >= 0');
    final state = _users.putIfAbsent(userId, _newUserState);
    state
      ..committedHead = head
      ..backfillHead = head;
  }

  /// Overrides one tracked row's sequence without moving the user's head.
  ///
  /// This deliberately permits duplicate sequences so tests can construct
  /// `(change_seq, sync_id)` tie-breaker scenarios.
  void forceRowChangeSeq({
    required String userId,
    required SyncEntityType type,
    required String syncId,
    required int changeSeq,
  }) {
    if (!type.hasChangeSeq) {
      throw ArgumentError.value(type, 'type', 'attachments have no change_seq');
    }
    if (changeSeq < 1) {
      throw ArgumentError.value(changeSeq, 'changeSeq', 'must be positive');
    }
    final row = _users[userId]?.rows[type]?[syncId];
    if (row == null) {
      throw StateError('Cannot sequence missing $type row $syncId');
    }
    row.changeSeq = changeSeq;
  }

  /// Creates a historical invariant violation for orphan-repair tests.
  /// Normal pushes always cascade parent tombstones.
  void forceLegacyTombstoneWithoutCascade({
    required String userId,
    required SyncEntityType type,
    required String syncId,
  }) {
    final row = _users[userId]?.rows[type]?[syncId];
    if (row == null) {
      throw StateError('Cannot tombstone missing $type row $syncId');
    }
    row.isDeleted = true;
    row.revision += 1;
    row.serverUpdatedAt = _now();
  }

  /// Returns the bytes stored at [path], or null if absent. Storage is
  /// per-user; `path` is expected to be `'<userId>/<...>'`.
  Uint8List? storageObject(String userId, String path) {
    return _users[userId]?.storage[path];
  }
}

/// Per-device handle on a [FakeSyncServer]. All operations are scoped
/// to the handle's [userId].
class FakeSyncServerClient {
  FakeSyncServerClient._({
    required this.userId,
    required FakeSyncServer server,
    required _UserState state,
    required int boundResetGeneration,
  }) : _server = server,
       _state = state,
       _boundResetGeneration = boundResetGeneration;

  /// The user identifier this client acts on behalf of.
  final String userId;
  final FakeSyncServer _server;
  final _UserState _state;
  int _boundResetGeneration;
  int get boundResetGeneration => _boundResetGeneration;

  /// `false` only after [expireSession] (or the `authExpired` failure
  /// injection) until [refreshSession] is called.
  bool get isAuthenticated => !_state.sessionExpired;

  // ── Auth surface ───────────────────────────────────────────────────

  /// Mark the session expired. Subsequent push/pull/storage calls
  /// throw [FakeAuthException] until [refreshSession] is called.
  void expireSession() {
    if (_state.sessionExpired) return;
    _state.sessionExpired = true;
    _state.authStream.add(
      FakeAuthEvent(
        kind: FakeAuthEventKind.sessionExpired,
        occurredAt: _server._now(),
      ),
    );
  }

  /// Clears any expired-session flag. Emits a `tokenRefreshed` event.
  Future<void> refreshSession() async {
    final wasExpired = _state.sessionExpired;
    _state.sessionExpired = false;
    if (wasExpired) {
      _state.authStream.add(
        FakeAuthEvent(
          kind: FakeAuthEventKind.tokenRefreshed,
          occurredAt: _server._now(),
        ),
      );
    }
  }

  /// Emits `signedOut`. Does not clear data — sign-out is a session
  /// transition only; data wipe is separately modeled by [wipeAllSyncData].
  Future<void> signOut() async {
    _state.sessionExpired = true;
    _state.authStream.add(
      FakeAuthEvent(
        kind: FakeAuthEventKind.signedOut,
        occurredAt: _server._now(),
      ),
    );
  }

  /// Stream of auth-state transitions for this user. Backed by a
  /// broadcast controller; multiple listeners are supported.
  Stream<FakeAuthEvent> authStateChanges() => _state.authStream.stream;

  void _ensureAuthed() {
    final f = _server._consumeFailureIf({FakeFailure.authExpired});
    if (f == FakeFailure.authExpired) {
      _state.sessionExpired = true;
      _state.authStream.add(
        FakeAuthEvent(
          kind: FakeAuthEventKind.sessionExpired,
          occurredAt: _server._now(),
        ),
      );
      throw FakeAuthException(
        code: 'refresh_token_not_found',
        message: 'Injected auth expiry',
      );
    }
    if (_state.sessionExpired) {
      throw FakeAuthException(
        code: 'refresh_token_not_found',
        message: 'Session expired',
      );
    }
  }

  void _ensureActiveEncryptionIdentityForWrite() {
    if (_boundResetGeneration != _state.resetGeneration ||
        _state.encryptionResetPending ||
        _state.profile['is_deleted'] == true ||
        _state.profile['encryption_salt'] == 'DELETED') {
      throw FakePostgrestException(
        code: '42501',
        message: 'sync encryption identity is not active for this generation',
      );
    }
  }

  void _ensureSyncWriteEntitlement(DateTime transactionTimestamp) {
    if (_state.subscription?.canSyncAt(transactionTimestamp) ?? false) return;
    throw FakePostgrestException(
      code: '42501',
      message: 'new row violates row-level security policy',
    );
  }

  void authorizeBlobWrite() {
    _ensureAuthed();
    _ensureSyncWriteEntitlement(_server._now());
    _ensureActiveEncryptionIdentityForWrite();
  }

  void authorizeBlobRead() {
    _ensureAuthed();
  }

  void authorizeBlobDelete() {
    _ensureAuthed();
    if (_boundResetGeneration != _state.resetGeneration) {
      throw FakePostgrestException(
        code: '42501',
        message: 'sync session generation is stale',
      );
    }
  }

  // Push / pull

  /// Upserts [batch] for [type]. Each row is keyed by `(userId, syncId)`.
  ///
  /// Rules (mirroring `docs/sync_protocol.md`):
  /// - First push wins idempotently (no existing row accepts).
  /// - Mutable updates are accepted only when `baseRevision` equals the
  ///   stored revision; the server assigns the next revision.
  /// - Cost event duplicate upserts are accepted as append-only no-ops.
  /// - Tombstones are irreversible and cascade to dependent rows.
  /// - For entities with a parent, the parent must exist on the server
  ///   and not be tombstoned, else the row is rejected as `fkMissing`.
  Future<PushResult> push({
    required SyncEntityType type,
    required List<EncryptedRow> batch,
    bool ignoreDuplicates = false,
  }) async {
    _ensureAuthed();
    final transactionTimestamp = _server._now();
    _ensureSyncWriteEntitlement(transactionTimestamp);
    _ensureActiveEncryptionIdentityForWrite();
    final schemaFailure = _server._consumeFailureIf({
      FakeFailure.schemaVersionMismatch,
    });
    if (schemaFailure == FakeFailure.schemaVersionMismatch) {
      throw FakeSchemaMismatchException(
        'Server schema version mismatch for ${type.wireName}',
      );
    }
    final forbidFailure = _server._consumeFailureIf({
      FakeFailure.postgrestForbidden,
    });
    if (forbidFailure == FakeFailure.postgrestForbidden) {
      throw FakePostgrestException(
        code: '42501',
        message: 'new row violates row-level security policy',
      );
    }
    final dropFailure = _server._consumeFailureIf({
      FakeFailure.networkDropMidBatch,
    });

    final snapshot = _PushSnapshot(_state);
    final accepted = <String>[];
    final rejected = <RejectedRow>[];
    final tableRows = _state.rows[type]!;
    final lastTimestamp = transactionTimestamp;
    var mutated = false;

    var processed = 0;
    final dropAfter = dropFailure == FakeFailure.networkDropMidBatch
        ? (batch.length ~/ 2).clamp(1, batch.length)
        : -1;

    try {
      for (final row in batch) {
        if (dropAfter >= 0 && processed == dropAfter) {
          throw FakeNetworkException(
            'Network dropped before the PostgREST statement committed',
          );
        }
        processed++;

        if (type.hasParent && !row.isDeleted && tableRows[row.syncId] == null) {
          // Parent admission applies only to active inserts. Tombstone inserts
          // remain admissible so compensating cleanup can make an uploaded blob
          // discoverable after its parent was concurrently deleted.
          final parentType = type.parentType!;
          final parentRows = _state.rows[parentType]!;
          final parentSyncId = row.parentSyncId;
          if (parentSyncId == null) {
            rejected.add(
              RejectedRow(
                syncId: row.syncId,
                reason: RejectionReason.fkMissing,
              ),
            );
            continue;
          }
          final parent = parentRows[parentSyncId];
          if (parent == null || parent.isDeleted) {
            rejected.add(
              RejectedRow(
                syncId: row.syncId,
                reason: RejectionReason.fkMissing,
              ),
            );
            continue;
          }
        }

        final existing = tableRows[row.syncId];
        if (type == SyncEntityType.costEvent && existing != null) {
          accepted.add(row.syncId);
          continue;
        }
        if (ignoreDuplicates && existing != null) {
          accepted.add(row.syncId);
          continue;
        }

        if (existing == null) {
          // The preference table's AFTER INSERT guard requires the shared
          // create sentinel, even though its local revision defaults to zero.
          if (type == SyncEntityType.conversationPreference &&
              row.baseRevision != -1) {
            throw FakePostgrestException(
              code: 'PT409',
              message: 'SYNC_REVISION_CONFLICT',
              details:
                  'table=${type.tableName} '
                  'create_base_revision=${row.baseRevision}',
            );
          }
          final changeSeq = _allocateChangeSeq(type);
          tableRows[row.syncId] = _StoredRowImpl(
            syncId: row.syncId,
            encryptedContent: row.encryptedContent,
            nonce: row.nonce,
            serverUpdatedAt: transactionTimestamp,
            changeSeq: changeSeq,
            isDeleted: row.isDeleted,
            revision: 1,
            parentSyncId: row.parentSyncId,
          );
          mutated = true;
        } else {
          if (row.baseRevision == null || row.baseRevision! < 1) {
            throw FakePostgrestException(
              code: 'PT409',
              message: 'SYNC_BASE_REVISION_REQUIRED',
              details:
                  'table=${type.tableName} '
                  'stored_revision=${existing.revision}',
            );
          }
          if (row.baseRevision != existing.revision) {
            throw FakePostgrestException(
              code: 'PT409',
              message: 'SYNC_REVISION_CONFLICT',
              details:
                  'table=${type.tableName} '
                  'stored_revision=${existing.revision} '
                  'base_revision=${row.baseRevision}',
            );
          }
          if (existing.isDeleted && !row.isDeleted) {
            throw FakePostgrestException(
              code: 'PT409',
              message: 'SYNC_TOMBSTONE_CONFLICT',
              details:
                  'table=${type.tableName} '
                  'stored_revision=${existing.revision}',
            );
          }

          final becameDeleted = row.isDeleted && !existing.isDeleted;
          existing.encryptedContent = row.encryptedContent;
          existing.nonce = row.nonce;
          existing.serverUpdatedAt = transactionTimestamp;
          existing.changeSeq = _allocateChangeSeq(type);
          existing.revision += 1;
          existing.isDeleted = row.isDeleted;
          if (row.parentSyncId != null) {
            existing.parentSyncId = row.parentSyncId;
          }
          if (becameDeleted) {
            _cascadeTombstone(type, existing, transactionTimestamp);
          }
          mutated = true;
        }
        accepted.add(row.syncId);
      }
    } on Object {
      snapshot.restore(_state);
      rethrow;
    }

    if (dropFailure == FakeFailure.networkDropMidBatch) {
      snapshot.restore(_state);
      throw FakeNetworkException(
        'Network dropped before the PostgREST statement committed',
      );
    }

    if (rejected.isNotEmpty) {
      snapshot.restore(_state);
      accepted.clear();
      mutated = false;
    }

    if (mutated) {
      _bumpSyncVersion(at: transactionTimestamp);
    }

    return PushResult(
      acceptedSyncIds: accepted,
      rejected: rejected,
      serverUpdatedAt: lastTimestamp,
      newSyncVersion: _state.syncVersion,
    );
  }

  int _allocateChangeSeq(SyncEntityType type) {
    if (!type.hasChangeSeq) return 0;
    _state.committedHead += 1;
    // The real backfill head is a fixed migration watermark. This fake keeps
    // it mirrored to the committed head because no fake fixture predates the
    // v2 migration and no current client behavior distinguishes the values.
    _state.backfillHead = _state.committedHead;
    return _state.committedHead;
  }

  void _cascadeTombstone(
    SyncEntityType type,
    _StoredRowImpl parent,
    DateTime transactionTimestamp,
  ) {
    void tombstoneChildren(SyncEntityType childType) {
      for (final child in _state.rows[childType]!.values) {
        if (child.parentSyncId != parent.syncId || child.isDeleted) continue;
        child.isDeleted = true;
        if (!child.encryptedContent.startsWith('v3:')) {
          child.revision += 1;
        }
        child.serverUpdatedAt = transactionTimestamp;
        child.changeSeq = _allocateChangeSeq(childType);
        if (childType == SyncEntityType.message) {
          _cascadeTombstone(childType, child, transactionTimestamp);
        }
      }
    }

    switch (type) {
      case SyncEntityType.conversation:
        tombstoneChildren(SyncEntityType.message);
        tombstoneChildren(SyncEntityType.toolData);
        tombstoneChildren(SyncEntityType.agentMemory);
        tombstoneChildren(SyncEntityType.agentRun);
        break;
      case SyncEntityType.message:
        tombstoneChildren(SyncEntityType.attachment);
        break;
      case SyncEntityType.conversationPreference:
      case SyncEntityType.folder:
      case SyncEntityType.attachment:
      case SyncEntityType.toolData:
      case SyncEntityType.costEvent:
      case SyncEntityType.agentMemory:
      case SyncEntityType.agentRun:
      case SyncEntityType.agentSkill:
      case SyncEntityType.agentSkillFile:
      case SyncEntityType.task:
      case SyncEntityType.workspaceFile:
        break;
    }
  }

  /// Returns up to [limit] rows for [type], ordered by the production
  /// `(serverUpdatedAt, syncId)` keyset. [since] is the initial strict
  /// timestamp boundary; [afterUpdatedAt]/[afterSyncId] continue within the
  /// complete ordered result without dropping equal-timestamp rows.
  Future<PullResult> pull({
    required SyncEntityType type,
    DateTime? since,
    DateTime? afterUpdatedAt,
    String? afterSyncId,
    Set<String>? syncIds,
    bool? isDeleted,
    int limit = 100,
  }) async {
    _ensureAuthed();
    _ensureActiveEncryptionIdentityForWrite();
    final schemaFailure = _server._consumeFailureIf({
      FakeFailure.schemaVersionMismatch,
    });
    if (schemaFailure == FakeFailure.schemaVersionMismatch) {
      throw FakeSchemaMismatchException(
        'Server schema version mismatch for ${type.wireName}',
      );
    }

    final tableRows = _state.rows[type]!.values.toList()
      ..sort((a, b) {
        final timestampComparison = a.serverUpdatedAt.compareTo(
          b.serverUpdatedAt,
        );
        return timestampComparison != 0
            ? timestampComparison
            : a.syncId.compareTo(b.syncId);
      });

    final matching = <_StoredRowImpl>[];
    for (final row in tableRows) {
      if (syncIds != null && !syncIds.contains(row.syncId)) {
        continue;
      }
      if (isDeleted != null && row.isDeleted != isDeleted) {
        continue;
      }
      if (since != null && !row.serverUpdatedAt.isAfter(since)) {
        continue;
      }
      if (afterUpdatedAt != null && afterSyncId != null) {
        final timestampComparison = row.serverUpdatedAt.compareTo(
          afterUpdatedAt,
        );
        if (timestampComparison < 0 ||
            (timestampComparison == 0 &&
                row.syncId.compareTo(afterSyncId) <= 0)) {
          continue;
        }
      }
      matching.add(row);
      if (matching.length >= limit) break;
    }

    final cursor = matching.isEmpty ? since : matching.last.serverUpdatedAt;
    return PullResult(
      rows: matching.map((r) => r.toStoredRow()).toList(),
      newCursor: matching.isEmpty ? since : cursor,
      reachedEnd: matching.length < limit,
    );
  }

  /// Returns the authenticated user's cursor-v2 committed horizon.
  ///
  /// This uses a dedicated auth check because the real RPC reports SQLSTATE
  /// `42501`/`AUTHENTICATION_REQUIRED`, while [_ensureAuthed] intentionally
  /// models the client's refresh-token failure path.
  Future<Map<String, dynamic>> getSyncChangeHorizon() async {
    if (!isAuthenticated) {
      throw FakePostgrestException(
        code: '42501',
        message: 'AUTHENTICATION_REQUIRED',
      );
    }
    return {
      'protocol_version': 2,
      'committed_head': _state.committedHead,
      'backfill_head': _state.backfillHead,
    };
  }

  /// Returns one bounded v2 page ordered by `(change_seq, sync_id)`.
  Future<PullResultV2> pullV2({
    required SyncEntityType type,
    required int lowerExclusive,
    required int upperInclusive,
    int? afterChangeSeq,
    String? afterSyncId,
    Set<String>? syncIds,
    bool? isDeleted,
    int limit = 100,
  }) async {
    _prepareV2Read(type);
    _validateV2Page(
      afterChangeSeq: afterChangeSeq,
      afterSyncId: afterSyncId,
      limit: limit,
    );

    final tableRows = _orderedV2Rows(type);
    final matching = <_StoredRowImpl>[];
    for (final row in tableRows) {
      if (row.changeSeq <= lowerExclusive || row.changeSeq > upperInclusive) {
        continue;
      }
      if (syncIds != null && !syncIds.contains(row.syncId)) {
        continue;
      }
      if (isDeleted != null && row.isDeleted != isDeleted) {
        continue;
      }
      if (!_isAfterV2Keyset(row, afterChangeSeq, afterSyncId)) {
        continue;
      }
      matching.add(row);
      if (matching.length >= limit) break;
    }

    return PullResultV2(
      rows: matching.map((row) => row.toStoredRow()).toList(),
      reachedEnd: matching.length < limit,
    );
  }

  /// Returns metadata-only rows through [upTo] for v2 bootstrap repair.
  Future<List<InventoryRow>> bootstrapInventory({
    required SyncEntityType type,
    required int upTo,
    int? afterChangeSeq,
    String? afterSyncId,
    int limit = 500,
  }) async {
    final failure = _server._consumeFailureIf({
      FakeFailure.bootstrapInventoryUnavailable,
    });
    if (failure == FakeFailure.bootstrapInventoryUnavailable) {
      throw FakeNetworkException('Injected bootstrap inventory failure');
    }
    _prepareV2Read(type);
    _validateV2Page(
      afterChangeSeq: afterChangeSeq,
      afterSyncId: afterSyncId,
      limit: limit,
    );

    final matching = <InventoryRow>[];
    for (final row in _orderedV2Rows(type)) {
      if (row.changeSeq > upTo) continue;
      if (!_isAfterV2Keyset(row, afterChangeSeq, afterSyncId)) {
        continue;
      }
      matching.add(
        InventoryRow(
          syncId: row.syncId,
          revision: row.revision,
          isDeleted: row.isDeleted,
          updatedAt: row.serverUpdatedAt,
          changeSeq: row.changeSeq,
        ),
      );
      if (matching.length >= limit) break;
    }
    return matching;
  }

  void _prepareV2Read(SyncEntityType type) {
    _ensureAuthed();
    _ensureActiveEncryptionIdentityForWrite();
    if (!type.hasChangeSeq) {
      throw ArgumentError.value(type, 'type', 'attachments have no v2 surface');
    }
    final schemaFailure = _server._consumeFailureIf({
      FakeFailure.schemaVersionMismatch,
    });
    if (schemaFailure == FakeFailure.schemaVersionMismatch) {
      throw FakeSchemaMismatchException(
        'Server schema version mismatch for ${type.wireName}',
      );
    }
  }

  void _validateV2Page({
    required int? afterChangeSeq,
    required String? afterSyncId,
    required int limit,
  }) {
    if (limit < 1) {
      throw ArgumentError.value(limit, 'limit', 'must be positive');
    }
    if ((afterChangeSeq == null) != (afterSyncId == null)) {
      throw ArgumentError(
        'afterChangeSeq and afterSyncId must be supplied together',
      );
    }
  }

  List<_StoredRowImpl> _orderedV2Rows(SyncEntityType type) {
    return _state.rows[type]!.values.toList()..sort((a, b) {
      final sequenceComparison = a.changeSeq.compareTo(b.changeSeq);
      return sequenceComparison != 0
          ? sequenceComparison
          : a.syncId.compareTo(b.syncId);
    });
  }

  bool _isAfterV2Keyset(
    _StoredRowImpl row,
    int? afterChangeSeq,
    String? afterSyncId,
  ) {
    if (afterChangeSeq == null || afterSyncId == null) return true;
    return row.changeSeq > afterChangeSeq ||
        (row.changeSeq == afterChangeSeq &&
            row.syncId.compareTo(afterSyncId) > 0);
  }

  // ── sync_version / realtime ────────────────────────────────────────

  /// Atomically clears every relational sync row, installs a durable profile
  /// tombstone, and installs the explicit-reset guard.
  /// Failure injection occurs before mutation to mirror PostgreSQL rollback.
  Future<Map<String, dynamic>> wipeAllSyncData({String? resetNonce}) async {
    _ensureAuthed();
    final failure = _server._consumeFailureIf({
      FakeFailure.remoteWipeUnavailable,
    });
    if (failure == FakeFailure.remoteWipeUnavailable) {
      throw FakePostgrestException(
        code: '503',
        message: 'Injected transactional wipe failure',
      );
    }

    if (_state.encryptionResetPending) {
      if (resetNonce == null || resetNonce != _state.resetNonce) {
        throw FakePostgrestException(
          code: '42501',
          message: 'Reset capability does not match the pending wipe',
        );
      }
    } else {
      if (resetNonce != null) {
        throw FakePostgrestException(
          code: '42501',
          message: 'No matching reset is pending',
        );
      }
      final random = Random.secure();
      _state.resetNonce = base64UrlEncode(
        List<int>.generate(32, (_) => random.nextInt(256)),
      );
      _state.resetGeneration++;
      _state.encryptionResetPending = true;
    }

    final counts = <String, dynamic>{
      'folders_deleted': _state.rows[SyncEntityType.folder]!.length,
      'conversations_deleted': _state.rows[SyncEntityType.conversation]!.length,
      'messages_deleted': _state.rows[SyncEntityType.message]!.length,
      'tool_data_deleted': _state.rows[SyncEntityType.toolData]!.length,
      'cost_events_deleted': _state.rows[SyncEntityType.costEvent]!.length,
      'attachments_deleted': _state.rows[SyncEntityType.attachment]!.length,
      'agent_memories_deleted': _state.rows[SyncEntityType.agentMemory]!.length,
      'agent_runs_deleted': _state.rows[SyncEntityType.agentRun]!.length,
    };
    for (final rows in _state.rows.values) {
      rows.clear();
    }
    final oldVersion = _state.syncVersion;
    _state.syncVersion = 0;
    if (_state.profile.isNotEmpty) {
      _state.profile
        ..clear()
        ..addAll({
          'id': userId,
          'encryption_salt': 'DELETED',
          'is_deleted': true,
          'failed_decryption_attempts': 0,
          'verifier_ciphertext': null,
          'verifier_nonce': null,
          'reset_generation': _state.resetGeneration,
        });
    }
    _state.profileStream.add(
      ProfileChangeEvent(
        oldVersion: oldVersion,
        newVersion: 0,
        occurredAt: _server._now(),
      ),
    );
    return {
      ...counts,
      'reset_generation': _state.resetGeneration,
      'reset_nonce': _state.resetNonce,
    };
  }

  /// Reads the current `sync_version`. Equivalent to selecting
  /// `sync_version` from `user_sync_profiles` in production.
  Future<int> currentSyncVersion() async {
    _ensureAuthed();
    _ensureActiveEncryptionIdentityForWrite();
    return _state.syncVersion;
  }

  /// Increments the user's `sync_version` atomically. Mirrors the
  /// production `rpc('increment_sync_version', {p_user_id: ...})` call.
  /// With [FakeFailure.rpcUnavailable] injected, throws
  /// [FakeRpcUnavailableException] so callers can fall through to a
  /// manual `.update({'sync_version': ...})`.
  Future<int> incrementSyncVersion() async {
    _ensureAuthed();
    _ensureActiveEncryptionIdentityForWrite();
    final rpcFailure = _server._consumeFailureIf({FakeFailure.rpcUnavailable});
    if (rpcFailure == FakeFailure.rpcUnavailable) {
      throw FakeRpcUnavailableException(
        'increment_sync_version RPC unavailable',
      );
    }
    _bumpSyncVersion(at: _server._now());
    return _state.syncVersion;
  }

  void _bumpSyncVersion({required DateTime at}) {
    final old = _state.syncVersion;
    _state.syncVersion = old + 1;
    _state.profileStream.add(
      ProfileChangeEvent(
        oldVersion: old,
        newVersion: _state.syncVersion,
        occurredAt: at,
      ),
    );
  }

  /// Realtime channel emitting on every `sync_version` increment for
  /// this user. Backed by a broadcast controller; multiple listeners
  /// are supported. The `realtimeDropped` failure closes the stream.
  Stream<ProfileChangeEvent> profileChanges() {
    final drop = _server._consumeFailureIf({FakeFailure.realtimeDropped});
    if (drop == FakeFailure.realtimeDropped) {
      final closed = StreamController<ProfileChangeEvent>.broadcast();
      Future<void>.microtask(() async {
        await closed.close();
      });
      return closed.stream;
    }
    return _state.profileStream.stream;
  }

  /// Emits a profile notification without changing server state.
  ///
  /// This models stale or synthetic realtime payloads whose `sync_version`
  /// does not represent an authoritative account reset.
  void emitProfileChangeForTest({required int syncVersion}) {
    _state.profileStream.add(
      ProfileChangeEvent(
        oldVersion: _state.syncVersion,
        newVersion: syncVersion,
        occurredAt: _server._now(),
      ),
    );
  }

  /// Rewraps ciphertext without changing the row's logical revision,
  /// timestamp, change sequence, or sync-version notification state.
  bool rewriteCiphertext({
    required SyncEntityType type,
    required String syncId,
    required int expectedRevision,
    required String encryptedContent,
    required String nonce,
  }) {
    _ensureAuthed();
    final row = _state.rows[type]![syncId];
    if (row == null || row.revision != expectedRevision) return false;
    row.encryptedContent = encryptedContent;
    row.nonce = nonce;
    return true;
  }

  /// Authorizes a server-owned storage-pointer finalization without changing
  /// ciphertext or logical revision.
  bool canFinalizeAttachmentBlobDeletion({
    required String syncId,
    required int expectedRevision,
  }) {
    _ensureAuthed();
    final row = _state.rows[SyncEntityType.attachment]![syncId];
    return row != null && row.isDeleted && row.revision == expectedRevision;
  }

  // ── Storage ────────────────────────────────────────────────────────

  /// Uploads [bytes] to [path] within the `sync-attachments` bucket.
  /// Overwrites any existing object at the same path (matches Supabase
  /// Storage's `upsert: true` behaviour used by attachment_sync_service).
  Future<void> uploadAttachment(String path, Uint8List bytes) async {
    _ensureAuthed();
    _ensureSyncWriteEntitlement(_server._now());
    _ensureActiveEncryptionIdentityForWrite();
    _state.storage[path] = Uint8List.fromList(bytes);
  }

  /// Returns the bytes previously uploaded to [path], or throws
  /// [FakePostgrestException] (code `'404'`) if the path is unknown —
  /// mirrors how the real client surfaces a missing object.
  Future<Uint8List> downloadAttachment(String path) async {
    _ensureAuthed();
    final bytes = _state.storage[path];
    if (bytes == null) {
      throw FakePostgrestException(
        code: '404',
        message: 'Object not found: $path',
      );
    }
    return Uint8List.fromList(bytes);
  }

  /// Returns every stored path beginning with [prefix].
  Future<List<String>> listAttachments(String prefix) async {
    _ensureAuthed();
    return _state.storage.keys.where((k) => k.startsWith(prefix)).toList()
      ..sort();
  }

  /// Removes every path in [paths]. Missing paths are silently ignored,
  /// matching the real Storage API.
  Future<void> removeAttachments(List<String> paths) async {
    _ensureAuthed();
    for (final p in paths) {
      _state.storage.remove(p);
    }
  }

  // ── Profile row reads/writes ───────────────────────────────────────

  /// Returns a copy of the user's profile row, or null if the profile
  /// has never been written. The fake maintains `sync_version` and
  /// `is_deleted` separately so they can be inspected even without an
  /// explicit profile write.
  Future<Map<String, dynamic>?> readProfile() async {
    _ensureAuthed();
    _server.onProfileReadStarted?.call();
    final barrier = _server.profileReadBarrier;
    if (barrier != null) await barrier;
    final failure = _server._consumeFailureIf({
      FakeFailure.profileReadUnavailable,
    });
    if (failure == FakeFailure.profileReadUnavailable) {
      throw FakePostgrestException(
        code: '503',
        message: 'Injected profile lookup failure',
      );
    }
    if (_state.profile.isEmpty) return null;
    return Map<String, dynamic>.from(_state.profile)
      ..['sync_version'] = _state.syncVersion
      ..['reset_generation'] = _state.resetGeneration;
  }

  /// Patches the profile row as a trusted server transition or test fixture.
  /// Does not bump `sync_version`.
  Future<void> writeProfile(Map<String, dynamic> patch) async {
    _ensureAuthed();
    _state.profile.addAll(patch);
  }

  /// Patches the profile through the released-client UPDATE/UPSERT path.
  Future<void> writeProfileAsClient(Map<String, dynamic> patch) async {
    _ensureAuthed();
    _ensureSyncWriteEntitlement(_server._now());
    final isReleasedWipe =
        patch['encryption_salt'] == 'DELETED' &&
        patch['is_deleted'] == true &&
        patch['sync_version'] == 0;
    if (isReleasedWipe) {
      if (_state.encryptionResetPending ||
          _boundResetGeneration != _state.resetGeneration) {
        throw StateError('A reset is already pending');
      }
      for (final rows in _state.rows.values) {
        rows.clear();
      }
      _state.resetGeneration++;
      _state
        ..resetNonce = base64UrlEncode(
          List<int>.generate(32, (_) => Random.secure().nextInt(256)),
        )
        ..encryptionResetPending = true
        ..syncVersion = 0;
      _state.profile
        ..clear()
        ..addAll({
          'id': userId,
          'encryption_salt': 'DELETED',
          'is_deleted': true,
          'sync_version': 0,
          'reset_generation': _state.resetGeneration,
        });
      return;
    }
    _guardLegacyProfilePatch(patch);
    _state.profile.addAll(patch);
  }

  bool get isEncryptionResetPending => _state.encryptionResetPending;

  void requireEncryptionIdentityGeneration(int expected) {
    if (_state.resetGeneration != expected) {
      throw FakePostgrestException(
        code: 'PT409',
        message: 'sync_identity_generation_changed',
      );
    }
  }

  int get resetGeneration => _state.resetGeneration;

  /// Models a profile deleted by the pre-tombstone wipe implementation while
  /// preserving its server-only reset guard.
  void removeProfileAfterLegacyWipe() {
    if (!_state.encryptionResetPending) {
      throw StateError('No encryption reset is pending');
    }
    _state.profile.clear();
  }

  void validateEncryptionIdentityInitialization({
    String? resetNonce,
    int? resetGeneration,
  }) {
    if (!_state.encryptionResetPending) return;
    if (resetNonce == null ||
        resetNonce != _state.resetNonce ||
        resetGeneration != _state.resetGeneration) {
      throw StateError('Reset capability does not match the pending wipe');
    }
  }

  void completeEncryptionIdentityInitialization({
    String? resetNonce,
    int? resetGeneration,
  }) {
    validateEncryptionIdentityInitialization(
      resetNonce: resetNonce,
      resetGeneration: resetGeneration,
    );
    _state.encryptionResetPending = false;
    _state.resetNonce = null;
    _boundResetGeneration = _state.resetGeneration;
  }

  void _guardLegacyProfilePatch(Map<String, dynamic> patch) {
    if (_state.encryptionResetPending) {
      throw StateError('Explicit encryption reset initialization required');
    }
    if (_boundResetGeneration != _state.resetGeneration) {
      throw StateError('Stale sync reset generation');
    }
    final oldSalt = _state.profile['encryption_salt'] as String?;
    final nextSalt = patch.containsKey('encryption_salt')
        ? patch['encryption_salt'] as String?
        : oldSalt;
    final oldDeleted = _state.profile['is_deleted'] == true;
    final nextDeleted = patch.containsKey('is_deleted')
        ? patch['is_deleted'] == true
        : oldDeleted;
    if (nextDeleted != oldDeleted) {
      throw StateError('Encryption identity deletion state cannot be changed');
    }

    final saltChanged = nextSalt != oldSalt;
    if (saltChanged) {
      final canInitialize =
          !oldDeleted && (oldSalt == null || oldSalt.trim().isEmpty);
      if (!canInitialize) {
        throw StateError('Existing encryption identity cannot be replaced');
      }
      if (!_server._legacyProfileInitializationEnabled) {
        throw StateError('Legacy encryption initialization is disabled');
      }
      if (nextSalt == null ||
          nextSalt.trim().isEmpty ||
          nextSalt == 'DELETED') {
        throw StateError('Invalid encryption salt');
      }
    }

    final oldCiphertext = _state.profile['verifier_ciphertext'] as String?;
    final oldNonce = _state.profile['verifier_nonce'] as String?;
    final nextCiphertext = patch.containsKey('verifier_ciphertext')
        ? patch['verifier_ciphertext'] as String?
        : oldCiphertext;
    final nextNonce = patch.containsKey('verifier_nonce')
        ? patch['verifier_nonce'] as String?
        : oldNonce;
    final verifierChanged =
        nextCiphertext != oldCiphertext || nextNonce != oldNonce;
    if (!verifierChanged) return;

    final verifierWasUnset =
        (oldCiphertext == null || oldCiphertext.trim().isEmpty) &&
        (oldNonce == null || oldNonce.trim().isEmpty);
    if (!verifierWasUnset) {
      throw StateError('Existing encryption identity cannot be replaced');
    }
    if (nextCiphertext == null ||
        nextCiphertext.trim().isEmpty ||
        nextNonce == null ||
        nextNonce.trim().isEmpty) {
      throw StateError('Invalid passphrase verifier');
    }
  }

  /// Simulates a transport failure after the identity transaction commits.
  void throwIfEncryptionIdentityResponseLost() {
    final failure = _server._consumeFailureIf({
      FakeFailure.encryptionIdentityResponseLost,
    });
    if (failure == FakeFailure.encryptionIdentityResponseLost) {
      throw StateError('Injected encryption identity response loss');
    }
  }
}
