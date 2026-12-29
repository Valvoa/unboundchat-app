// SPDX-License-Identifier: MIT
import 'package:cryptography/cryptography.dart'
    show SecretBoxAuthenticationError;
import 'package:drift/drift.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/database/database.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/utils/log_ref.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../attachment_sync_operation.dart';
import '../bounded_postgrest.dart';
import '../sync_auth_service.dart';
import '../sync_encryption_service.dart';
import '../sync_identity_guard.dart';
import '../sync_log.dart';
import '../sync_queue_manager.dart';
import '../sync_remote_pager.dart';
import '../sync_service.dart' show SyncQuarantinedRow, SyncResult;
import 'cursor_manager.dart';

/// A bounded change-sequence interval for one entity pull.
final class PullWindow {
  const PullWindow({
    required this.lowerExclusive,
    required this.upperInclusive,
  });

  final BigInt lowerExclusive;
  final BigInt upperInclusive;
}

/// How many unapplied rows per entity type a single cycle itemizes.
///
/// A cap keeps a systematically broken entity (say, a local column every row
/// needs) from writing thousands of near-identical error entries and pushing
/// the rest of the cycle out of the log. Failures past the cap are still
/// counted and still hold the cursor; only their individual log lines stop.
const int _maxQuarantinedRowsPerEntity = 20;

/// Shared dependencies and per-cycle safety state for incoming sync rows.
class PullContext {
  static const Duration _cursorOverlap = Duration(seconds: 5);

  final AppDatabase db;
  final SyncEncryptionService encryption;
  final SyncAuthService _auth;
  final SyncQueueManager queueManager;
  final SupabaseClient supabase;
  final CursorManager cursors;
  final SyncTimeouts timeouts;
  final bool preferProjects;
  late final SyncIdentityGuard ownershipGuard;

  PullContext({
    required this.db,
    required this.encryption,
    required SyncAuthService auth,
    required this.queueManager,
    required this.supabase,
    required this.cursors,
    SyncIdentityGuard? ownershipGuard,
    this.timeouts = const SyncTimeouts(),
    this.preferProjects = false,
  }) : _auth = auth {
    this.ownershipGuard =
        ownershipGuard ??
        SyncIdentityGuard.fromCurrentSession(
          currentSupabaseUserId: () => _auth.userId,
        );
  }

  String requireOwner() {
    AttachmentSyncOperation.requireCurrent();
    return ownershipGuard.requireOwnedAuthenticatedPartition();
  }

  Future<int?> projectIdForFolderSyncId(String? syncId) async {
    if (!preferProjects || syncId == null) return null;
    final project =
        await (db.select(db.projects)..where(
              (t) => t.syncId.equals(syncId) & t.isDeleted.equals(false),
            ))
            .getSingleOrNull();
    return project?.id;
  }

  Future<T> boundedPullRead<T>(
    Future<T> operation, {
    required String entityType,
    required String operationName,
  }) {
    return boundedRemote(
      operation,
      event: LogEvents.syncPullTimedOut,
      within: timeouts.read,
      fields: {
        'entityType': LogValue.token(entityType),
        'operation': LogValue.token(operationName),
        'budget': LogValue.elapsed(timeouts.read),
      },
    );
  }

  SyncRemotePageBounder boundPullPage(String entityType, String operationName) {
    return (operation) => boundedPullRead(
      operation,
      entityType: entityType,
      operationName: operationName,
    );
  }

  DateTime? querySinceWithOverlap(DateTime? since) {
    if (since == null) return null;
    return since.toUtc().subtract(_cursorOverlap);
  }

  /// Drift's default DateTime mapping stores whole Unix seconds. Supabase
  /// `updated_at` values retain sub-second precision, so a timestamp such as
  /// `12:00:00.347Z` is read back locally as `12:00:00.000Z`.
  ///
  /// Treat the remainder of that persisted second as already observed. The
  /// real pull still uses [_cursorOverlap], so a legitimate row written later
  /// in the same second is fetched and reconciled even though it is omitted
  /// from the up-front progress count.
  DateTime nextPersistedSecond(DateTime timestamp) {
    final utc = timestamp.toUtc();
    final wholeSecondMicros =
        (utc.microsecondsSinceEpoch ~/ Duration.microsecondsPerSecond) *
        Duration.microsecondsPerSecond;
    return DateTime.fromMicrosecondsSinceEpoch(
      wholeSecondMicros + Duration.microsecondsPerSecond,
      isUtc: true,
    );
  }

  bool isNewerThanPersistedSecond(
    DateTime serverTimestamp,
    DateTime? persistedTimestamp,
  ) {
    if (persistedTimestamp == null) return true;
    return !serverTimestamp.toUtc().isBefore(
      nextPersistedSecond(persistedTimestamp),
    );
  }

  bool conversationReadMarkerAdvanced(
    Conversation local,
    Map<String, dynamic> remoteData,
  ) {
    final raw = remoteData['last_read_at'] as String?;
    final remote = raw == null ? null : DateTime.tryParse(raw);
    if (remote == null) return false;
    return isNewerThanPersistedSecond(remote, local.lastReadAt);
  }

  Future<
    ({
      int? baseRevision,
      bool hasUnknownBase,
      bool isAttemptedCreate,
      bool serverAdvancedBeyondBase,
    })
  >
  compareRevision({
    required bool pendingSync,
    required String entityType,
    required int entityId,
    required int remoteRevision,
  }) async {
    if (!pendingSync) {
      return (
        baseRevision: null,
        hasUnknownBase: false,
        isAttemptedCreate: false,
        serverAdvancedBeyondBase: false,
      );
    }
    final state = await queueManager.getMutableRevisionState(
      entityType: entityType,
      entityId: entityId,
    );
    final baseRevision = state?.baseRevision;
    return (
      baseRevision: baseRevision,
      hasUnknownBase: state?.isUnknown ?? false,
      isAttemptedCreate: state?.isAttemptedCreate ?? false,
      serverAdvancedBeyondBase:
          baseRevision != null && remoteRevision > baseRevision,
    );
  }

  DateTime remoteUpdatedAt(Map<String, dynamic> remote) {
    final raw = remote['updated_at'];
    if (raw is String) {
      final parsed = DateTime.tryParse(raw);
      if (parsed != null) return parsed.toUtc();
    }
    throw const FormatException('Remote sync row has invalid updated_at');
  }

  DateTime? maxTimestamp(DateTime? current, DateTime? candidate) {
    if (candidate == null) return current;
    if (current == null || candidate.isAfter(current)) return candidate;
    return current;
  }

  /// Whether any row in this cycle has decrypted successfully.
  ///
  /// AES-GCM cannot distinguish "wrong key" from "corrupted ciphertext" — both
  /// surface as a MAC failure that [SyncEncryptionService] wraps in the same
  /// [SyncEncryptionException]. One successful decrypt proves the session key
  /// is correct, so every later failure must be damage to that single row.
  /// Before that proof exists the failure is treated as a passphrase problem
  /// and the run aborts, which is the fail-closed direction: prompting for a
  /// passphrase that turns out to be fine costs a retry, whereas quarantining
  /// every row under a genuinely wrong key would silently report a degraded
  /// sync forever.
  bool sessionKeyProven = false;

  /// Whether [error] should abort the whole pull rather than quarantine a row.
  ///
  /// Substring matching is deliberately not used: `remoteUpdatedAt` throws
  /// `FormatException(... invalid updated_at)` and SQLite errors routinely
  /// contain "invalid", so a message match would turn one malformed row back
  /// into the aborted-run wedge quarantine exists to prevent.
  bool isDecryptError(Object error) {
    final isCryptoFailure =
        error is SyncEncryptionException ||
        error is SecretBoxAuthenticationError;
    return isCryptoFailure && !sessionKeyProven;
  }

  Future<void> advanceCursorIfSafe(
    String entityType,
    DateTime? maxSafeServerUpdatedAt,
  ) async {
    if (maxSafeServerUpdatedAt == null) return;
    requireOwner();
    await cursors.setLastSync(entityType, maxSafeServerUpdatedAt);
    AppLogger.instance.event(
      LogEvents.syncCursorAdvanceTrace,
      fields: {
        'entityType': LogValue.token(entityType),
        'cursorKind': LogValue.token('timestamp'),
        'nextTimestampMs': LogValue.number(
          maxSafeServerUpdatedAt.millisecondsSinceEpoch,
        ),
      },
    );
  }

  /// Highest cursor value that still re-fetches every quarantined row.
  ///
  /// The v1 cursor is applied as `updated_at > cursor`, so it must stay
  /// strictly below the oldest row this cycle failed to apply. When rows
  /// arrive out of timestamp order the newest applied row can already sit past
  /// that ceiling; clamping down re-pulls a few rows that applied cleanly,
  /// which is harmless because apply is idempotent, whereas advancing past the
  /// failure would drop the row forever.
  ///
  /// [CursorManager.setLastSync] refuses non-monotonic writes, so a clamp that
  /// lands below the stored cursor is ignored rather than rewinding state.
  DateTime? entityWatermark(
    DateTime? maxApplied,
    List<SyncQuarantinedRow> quarantined,
  ) {
    if (quarantined.isEmpty) return maxApplied;
    // A row that failed before its `updated_at` could be parsed has no
    // position in the cursor's ordering, so no value provably re-fetches it.
    // Hold the cursor rather than guess.
    if (quarantined.any((row) => row.serverUpdatedAt == null)) return null;
    if (maxApplied == null) return null;

    DateTime? earliest;
    for (final row in quarantined) {
      final at = row.serverUpdatedAt!;
      if (earliest == null || at.isBefore(earliest)) earliest = at;
    }
    final ceiling = earliest!.subtract(const Duration(microseconds: 1));
    return maxApplied.isBefore(ceiling) ? maxApplied : ceiling;
  }

  /// Records a row that could not be applied, and reports it.
  ///
  /// [step] names the last stage the row reached, which is the difference
  /// between knowing an insert violated a constraint and knowing only that
  /// "a conversation failed". The unwrapped cause is handed to the logger so
  /// the persisted `Error:` line carries the statement error itself, bounded
  /// and redacted by [AppLogger].
  /// Raw sync ids of conversations quarantined in the current cycle.
  ///
  /// Children of these parents (messages, tool data) must be quarantined too,
  /// not skipped-as-pulled: the skip path counts them and advances their
  /// entity watermark, which would drop them permanently even after the
  /// parent row is repaired. Cleared at the top of `PullPipeline.apply` — one cycle at a
  /// time holds the state machine lock, so there is no concurrent access.
  final Set<String> quarantinedConversationSyncIds = <String>{};

  /// Raw sync ids of folders quarantined in the current cycle.
  ///
  /// A conversation whose `folder_sync_id` points at one of these would
  /// otherwise be inserted with `folderId = null` and counted as applied,
  /// advancing its cursor — so repairing the folder later could never restore
  /// the assignment. Held with the parent instead.
  final Set<String> quarantinedFolderSyncIds = <String>{};

  void quarantineRow({
    required List<SyncQuarantinedRow> quarantine,
    int quarantinedBeforeRow = 0,
    required String entityType,
    required Object? syncId,
    required String step,
    required Object error,
    DateTime? serverUpdatedAt,
    String? runId,
  }) {
    if (entityType == 'conversation' && syncId is String) {
      quarantinedConversationSyncIds.add(syncId);
    }
    if (entityType == 'folder' && syncId is String) {
      quarantinedFolderSyncIds.add(syncId);
    }
    final summary = SyncLog.errorSummary(error);
    final quarantineCount = quarantinedBeforeRow + quarantine.length;
    final overCap = quarantineCount >= _maxQuarantinedRowsPerEntity;

    if (!overCap) {
      AppLogger.instance.event(
        LogEvents.syncPullDegraded,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          ...syncCycleFailureFields(
            error,
            stateCode: AppErrorCode.syncPullStateInvalid,
          ),
          'reason': LogValue.token('row_quarantined'),
          'entityType': LogValue.token(entityType),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'step': LogValue.token(switch (step) {
            'parent-quarantined' => 'parent_quarantined',
            'identity-bind' => 'identity_bind',
            _ => step,
          }),
        },
        error: SyncLog.unwrapCause(error),
        localErrorDetail: true,
      );
    } else if (quarantineCount == _maxQuarantinedRowsPerEntity) {
      // Announce the cap once. Rows past it still count and still hold the
      // cursor — a capped list that read as complete would understate how
      // much of the account is stuck.
      AppLogger.instance.event(
        LogEvents.syncPullDegraded,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'reason': LogValue.token('quarantine_cap'),
          'entityType': LogValue.token(entityType),
          'count': LogValue.count(_maxQuarantinedRowsPerEntity),
        },
      );
    }

    quarantine.add(
      SyncQuarantinedRow(
        entityType: entityType,
        syncRef: SyncLog.ref(syncId),
        step: step,
        summary: summary,
        serverUpdatedAt: serverUpdatedAt,
      ),
    );
  }

  Future<void> completeEntityWindow(
    String entityType,
    DateTime? maxSafeServerUpdatedAt,
    PullWindow? v2Window, {
    bool hasQuarantinedRows = false,
  }) async {
    if (v2Window == null) {
      await advanceCursorIfSafe(entityType, maxSafeServerUpdatedAt);
      return;
    }
    if (hasQuarantinedRows) {
      // The change-sequence cursor can only jump to the window's upper bound,
      // which would carry it past the failed row. Leave it where it is so the
      // next cycle re-reads the window; the repeated work is bounded by the
      // window and ends as soon as the row applies.
      AppLogger.instance.event(
        LogEvents.syncCursorAdvanceTrace,
        fields: {
          'entityType': LogValue.token(entityType),
          'cursorKind': LogValue.token('change_sequence'),
          'reason': LogValue.token('unapplied_rows'),
        },
      );
      return;
    }
    requireOwner();
    await cursors.setChangeSeqCursor(
      entityType,
      v2Window.upperInclusive,
      maxUpdatedAt: maxSafeServerUpdatedAt,
    );
    AppLogger.instance.event(
      LogEvents.syncCursorAdvanceTrace,
      fields: {
        'entityType': LogValue.token(entityType),
        'cursorKind': LogValue.token('change_sequence'),
        'reason': LogValue.token('advance'),
        'nextSequence': LogValue.token(v2Window.upperInclusive.toString()),
      },
    );
  }

  PullWindow? v2WindowFor(SyncCursor cursor, BigInt? horizon) {
    if (horizon == null || !cursor.isV2) return null;
    return PullWindow(
      lowerExclusive: cursor.changeSeq ?? BigInt.zero,
      upperInclusive: horizon,
    );
  }

  BigInt? _parseNonNegativeBigInt(Object? value) {
    final parsed = switch (value) {
      BigInt value => value,
      int value => BigInt.from(value),
      String value => BigInt.tryParse(value),
      _ => null,
    };
    return parsed == null || parsed.isNegative ? null : parsed;
  }

  Future<BigInt?> negotiateV2Horizon({String? runId}) async {
    try {
      final response = await boundedPullRead(
        supabase.rpc('get_sync_change_horizon'),
        entityType: 'cursor',
        operationName: 'negotiate_v2_horizon',
      );
      if (response is! List || response.isEmpty || response.first is! Map) {
        AppLogger.instance.event(
          LogEvents.syncCursorProtocolTrace,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'reason': LogValue.token('empty_horizon'),
          },
        );
        return null;
      }
      final row = Map<String, dynamic>.from(response.first as Map);
      final protocolVersion = row['protocol_version'];
      if (protocolVersion != 2) {
        AppLogger.instance.event(
          LogEvents.syncCursorProtocolTrace,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'reason': LogValue.token('protocol_version'),
            if (protocolVersion is int)
              'protocolVersion': LogValue.number(protocolVersion),
          },
        );
        return null;
      }
      final horizon = _parseNonNegativeBigInt(row['committed_head']);
      if (horizon == null) {
        AppLogger.instance.event(
          LogEvents.syncCursorProtocolTrace,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'reason': LogValue.token('invalid_head'),
          },
        );
        return null;
      }
      return horizon;
    } on BoundedRemoteTimeout {
      // The structured timed-out event is emitted at the bounded remote
      // boundary. A timeout is not evidence that v2 is unsupported.
      rethrow;
    } catch (e) {
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncCursorProtocolTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'reason': LogValue.token('unavailable'),
          'errorCode': LogValue.errorCode(stableDiagnosticErrorCode(e, 'sync')),
        },
        error: e,
      );
      return null;
    }
  }

  SyncResult failedEntityPull(String entityType, SyncResult result) {
    return SyncResult.failure(
      'Failed to pull $entityType: ${result.error ?? 'unknown error'}',
      cause: result.cause,
    );
  }
}
