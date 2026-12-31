// SPDX-License-Identifier: MIT
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/database/database.dart';
import '../../../core/errors/exceptions.dart'
    show AsyncOperationCancelledException;
import '../../../core/utils/log_ref.dart';
import '../../battery/battery_service.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../attachment_download_failure.dart';
import '../attachment_sync_operation.dart';
import '../attachment_sync_service.dart';
import '../bounded_postgrest.dart';
import '../sync_auth_service.dart';
import '../sync_encryption_service.dart';
import '../sync_identity_guard.dart';
import '../sync_log.dart';
import '../sync_types.dart' show SyncQuarantinedRow;
import '../sync_remote_pager.dart';
import 'pull_pipeline.dart';
import 'realtime_subscription.dart';
import 'sync_progress_reporter.dart';

/// Owns every line of attachment-sync orchestration that used to live
/// inline in `SyncService`.
///
/// Responsibilities:
///
/// - The `_attachmentSyncEnabled` per-device flag and its setter/getter.
/// - The battery-gated attachment sync block called from full `sync()` —
///   including the orphan-retry-after-pull step, the once-per-hour
///   orphan-cleanup loop, and the realtime version bump on uploads.
/// - The lightweight attachment block called from
///   `_triggerPullFromRealtime` (no orphan retry, no cleanup, no version
///   bump — realtime triggers are best-effort and run on every cross-
///   device notification).
/// - The parent-fetch glue (`_fetchMessagesBySyncIds` +
///   `_isCloudConversationActive` + `_fetchConversationBySyncId`) wired
///   into `AttachmentSyncService.onFetchMissingMessages`. Attachments
///   reference message `sync_id`s, but the normal incremental pull is
///   time-windowed — if the parent message is older than the window the
///   attachment service hits this callback to fetch the parent ad-hoc.
class AttachmentSyncOrchestrator {
  final AppDatabase _db;
  final SupabaseClient _supabase;
  final SyncAuthService _auth;
  final SyncEncryptionService _encryption;
  final BatteryService _batteryService;
  final RealtimeSubscription _realtime;
  final PullPipeline _pull;
  final AttachmentSyncService? _attachmentSyncService;
  late final SyncIdentityGuard _ownershipGuard;

  final SyncTimeouts _timeouts;

  bool _enabled = false;
  DateTime? _lastOrphanCleanup;
  String? get _activeRunId => AttachmentSyncOperation.current?.runId;
  final bool Function() _ownerCanTransfer;
  final Future<bool> Function()? _syncIsOff;
  final void Function() Function(Future<void> Function())? _registerStop;
  final _active = <AttachmentSyncOperation>{};
  void Function()? _detachStop;
  List<SyncQuarantinedRow> _downloadQuarantine = const [];

  AttachmentSyncOrchestrator({
    required AppDatabase db,
    required SupabaseClient supabase,
    required SyncAuthService auth,
    required SyncEncryptionService encryption,
    required BatteryService batteryService,
    required RealtimeSubscription realtime,
    required PullPipeline pull,
    AttachmentSyncService? attachmentSyncService,
    SyncIdentityGuard? ownershipGuard,
    bool Function()? ownerCanTransfer,
    void Function() Function(Future<void> Function())? registerStop,
    Future<bool> Function()? syncIsOff,
    SyncTimeouts timeouts = const SyncTimeouts(),
  }) : _timeouts = timeouts,
       _syncIsOff = syncIsOff,
       _ownerCanTransfer = ownerCanTransfer ?? _alwaysAdmitted,
       _registerStop = registerStop,
       _db = db,
       _supabase = supabase,
       _auth = auth,
       _encryption = encryption,
       _batteryService = batteryService,
       _realtime = realtime,
       _pull = pull,
       _attachmentSyncService = attachmentSyncService {
    _ownershipGuard =
        ownershipGuard ??
        SyncIdentityGuard.fromCurrentSession(
          currentSupabaseUserId: () => _auth.userId,
        );
    _attachmentSyncService?.onFetchMissingMessages = _fetchMessagesBySyncIds;
  }

  static bool _alwaysAdmitted() => true;

  String _requireOwner() {
    AttachmentSyncOperation.requireCurrent();
    return _ownershipGuard.requireOwnedAuthenticatedPartition();
  }

  /// Retire active work immediately and join its bounded settlement.
  Future<void>? stop() => AttachmentSyncOperation.stopAll(_active);

  Future<void> _stopBeforePartitionClose() async {
    await stop();
  }

  Future<int> countPendingForProgress(String runId) async {
    final service = _attachmentSyncService;
    if (!_enabled || service == null || !_ownerCanTransfer()) return 0;
    return _runPhase(
      runId,
      service.getPendingAttachmentCount,
      onTokenRefresh: () => 0,
    );
  }

  Future<T> runMaintenance<T>(Future<T> Function() work) =>
      _runPhase(null, work);

  Future<T> _runPhase<T>(
    String? runId,
    Future<T> Function() work, {
    T Function()? onTokenRefresh,
  }) async {
    if (!_ownerCanTransfer() ||
        _active.any((operation) => operation.isStopping)) {
      throw AttachmentSyncOperation.cancelled;
    }
    final session = _supabase.auth.currentSession;
    final operation = AttachmentSyncOperation(
      () =>
          _ownerCanTransfer() &&
          AttachmentSyncOperation.matchesSession(
            session,
            _supabase.auth.currentSession,
          ),
      runId,
      _syncIsOff,
    );
    _detachStop ??= _registerStop?.call(_stopBeforePartitionClose);
    _active.add(operation);
    try {
      return await operation.run(work);
    } on AsyncOperationCancelledException catch (error) {
      if (onTokenRefresh == null ||
          !identical(error, AttachmentSyncOperation.cancelled) ||
          operation.isStopping ||
          !_ownerCanTransfer() ||
          !_rotatedWithinSession(session, _supabase.auth.currentSession)) {
        rethrow;
      }
      AppLogger.instance.event(
        LogEvents.syncAttachmentCycleDegraded,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'reason': LogValue.token('progress_count_token_refreshed'),
        },
        error: error,
      );
      return onTokenRefresh();
    } finally {
      _active.remove(operation);
      if (_active.isEmpty) {
        _detachStop?.call();
        _detachStop = null;
      }
    }
  }

  static bool _rotatedWithinSession(Session? previous, Session? current) {
    if (previous == null ||
        current == null ||
        previous.user.id != current.user.id ||
        previous.accessToken == current.accessToken) {
      return false;
    }
    try {
      final original = decodeJwt(
        previous.accessToken,
      ).payload.claims['session_id'];
      final refreshed = decodeJwt(
        current.accessToken,
      ).payload.claims['session_id'];
      return original is String && original.isNotEmpty && original == refreshed;
      // log-hygiene: ignore unreadable session claims preserve the caller-owned cancellation
    } on AuthInvalidJwtException {
      return false;
    }
  }

  // Bound only the remote read. Decryption and local writes remain joined
  // to their owner, so releasing the sync lock cannot abandon mutations.
  Future<T> _readParent<T>(
    Future<T> operation, {
    required String entityType,
    required String phase,
  }) async {
    final result = await boundedRemote(
      operation,
      event: LogEvents.syncPullTimedOut,
      within: _timeouts.read,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(_activeRunId)),
        'entityType': LogValue.token(entityType),
        'operation': LogValue.token(phase),
        'budget': LogValue.elapsed(_timeouts.read),
      },
    );
    _requireOwner();
    return result;
  }

  /// Download problems retained for the existing partial-sync status.
  List<SyncQuarantinedRow> get downloadQuarantine => _downloadQuarantine;

  /// Recovery claims spent during the current full cycle.
  int releasedDownloadHolds = 0;

  bool get enabled => _enabled;

  void setEnabled(bool enabled) {
    if (_enabled == enabled) return;
    _enabled = enabled;
    _attachmentSyncService?.releaseUploads();
    AppLogger.instance.event(
      LogEvents.syncAttachmentSettingObserved,
      fields: {'enabled': LogValue.flag(enabled)},
    );
  }

  /// Run once per hour (reduced from 24h to resolve orphaned attachments
  /// faster after sync issues).
  bool _shouldRunOrphanCleanup() {
    if (_lastOrphanCleanup == null) return true;
    return DateTime.now().difference(_lastOrphanCleanup!) >
        const Duration(hours: 1);
  }

  /// Full-sync attachment phase. Battery-gated, includes orphan retry
  /// (gated on [pulledItems] > 0), scheduled orphan cleanup, and realtime
  /// version bump after successful uploads.
  ///
  /// [userRequested] marks an explicit user tap on Sync Now: only the battery
  /// gate is lifted for that one call; every other guard still applies.
  ///
  /// Returns the full outcome; duration also feeds the progress summary.
  Future<AttachmentCycleResult> runForFullSync({
    required int pulledItems,
    required SyncProgressReporter progress,
    bool allowWrites = true,
    bool userRequested = false,
    String? runId,
  }) async {
    releasedDownloadHolds = 0;
    _downloadQuarantine = const [];
    final attachmentService = _attachmentSyncService;
    if (!_enabled || attachmentService == null) {
      return const AttachmentCycleResult.skipped();
    }
    final batteryInfo = _batteryService.lastKnownInfo;
    final batteryOverride =
        userRequested && batteryInfo.shouldSkipAttachmentSync;
    if (batteryInfo.shouldSkipAttachmentSync && !userRequested) {
      AppLogger.instance.event(
        LogEvents.syncAttachmentCycleBlocked,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'reason': LogValue.token('low_battery'),
          if (batteryInfo.level != null)
            'batteryLevel': LogValue.number(batteryInfo.level!),
          'batterySaver': LogValue.flag(batteryInfo.isBatterySaverEnabled),
        },
      );
      return const AttachmentCycleResult.skipped();
    }
    if (!_ownerCanTransfer()) return const AttachmentCycleResult.retired();

    final clock = Stopwatch()..start();
    AttachmentCycleResult? outcome;
    try {
      return outcome = await _runPhase<AttachmentCycleResult>(
        runId,
        () => _runForFullSync(
          attachmentService,
          pulledItems: pulledItems,
          progress: progress,
          allowWrites: allowWrites,
          batteryOverride: batteryOverride,
          runId: runId,
        ),
      );
    } finally {
      progress.attachmentDurationMs =
          outcome?.elapsedMs ?? clock.elapsedMilliseconds;
    }
  }

  Future<AttachmentCycleResult> _runForFullSync(
    AttachmentSyncService attachmentService, {
    required int pulledItems,
    required SyncProgressReporter progress,
    required bool allowWrites,
    required bool batteryOverride,
    String? runId,
  }) async {
    await progress.startAttachmentPhase(allowUploads: allowWrites);
    AttachmentSyncOperation.requireCurrent();

    final sw = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.syncAttachmentCycleStarted,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'phase': LogValue.token('preflight'),
        'pending': LogValue.count(progress.pendingAttachments),
        'allowWrites': LogValue.flag(allowWrites),
        if (batteryOverride) 'batteryOverride': LogValue.flag(true),
      },
    );
    AppLogger.instance.event(
      LogEvents.syncAttachmentCycleStarted,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'phase': LogValue.token('operation'),
        'pending': LogValue.count(progress.pendingAttachments),
      },
    );
    AppLogger.instance.event(
      syncAttachmentCheckpoint(SyncDiagnosticStatus.started),
      fields: syncCheckpointFields(
        stage: 'attachment_phase',
        status: SyncDiagnosticStatus.started,
        elapsed: sw.elapsed,
        total: progress.pendingAttachments,
      ),
      releaseVisible: true,
    );
    final operation = AttachmentSyncOperation.current;
    late final AttachmentSyncResult attachmentResult;
    try {
      attachmentResult = await attachmentService.syncAttachments(
        onProgress: () {
          if (operation?.isCurrent != false) progress.advanceAttachment();
        },
        allowUploads: allowWrites,
        runId: runId,
      );
    } finally {
      if (operation?.isCurrent != false) {
        releasedDownloadHolds = attachmentService.releasedDownloadHolds;
      }
    }
    AttachmentSyncOperation.requireCurrent();
    if (attachmentResult.degraded) {
      _downloadQuarantine = attachmentService.downloadQuarantine;
    }
    sw.stop();
    final elapsedMs = sw.elapsedMilliseconds;
    if (attachmentResult.success) {
      AppLogger.instance.event(
        LogEvents.syncAttachmentCycleOk,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'phase': LogValue.token('operation'),
          'held': LogValue.count(attachmentResult.heldCount),
          'uploaded': LogValue.count(attachmentResult.uploadedCount),
          'downloaded': LogValue.count(attachmentResult.downloadedCount),
          'elapsedMs': LogValue.elapsed(Duration(milliseconds: elapsedMs)),
        },
      );
      AppLogger.instance.event(
        LogEvents.syncAttachmentCycleOk,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'phase': LogValue.token('summary'),
          'held': LogValue.count(attachmentResult.heldCount),
          'uploaded': LogValue.count(attachmentResult.uploadedCount),
          'downloaded': LogValue.count(attachmentResult.downloadedCount),
          'elapsedMs': LogValue.elapsed(Duration(milliseconds: elapsedMs)),
        },
      );
      AppLogger.instance.event(
        syncAttachmentCheckpoint(SyncDiagnosticStatus.completed),
        fields: syncCheckpointFields(
          stage: 'attachment_phase',
          status: SyncDiagnosticStatus.completed,
          elapsed: sw.elapsed,
          completed:
              attachmentResult.uploadedCount + attachmentResult.downloadedCount,
          total: progress.pendingAttachments,
        ),
        releaseVisible: true,
      );

      // Retry orphaned attachments if we pulled new messages
      // (parent messages may now exist for previously orphaned attachments)
      if (allowWrites && pulledItems > 0) {
        final retriedCount = await attachmentService.retryOrphanedAttachments(
          runId: runId,
        );
        AttachmentSyncOperation.requireCurrent();
        releasedDownloadHolds = attachmentService.releasedDownloadHolds;
        if (retriedCount > 0) {
          AppLogger.instance.event(
            LogEvents.syncAttachmentOrphanRetryObserved,
            fields: {
              'runRef': LogValue.ref(SyncLog.runRef(runId)),
              'count': LogValue.count(retriedCount),
            },
          );
        }
      }

      // Run orphan cleanup (once per hour) to remove attachments whose
      // parent messages or conversations have been deleted. Loops up to
      // 20 batches × 10 orphans = 200 per cleanup pass.
      if (allowWrites && _shouldRunOrphanCleanup()) {
        await _runOrphanCleanupLoop(attachmentService, runId: runId);
        AttachmentSyncOperation.requireCurrent();
        _lastOrphanCleanup = DateTime.now();
      }

      // Notify other devices that new attachments are available.
      // Without this, devices that pulled the message before the
      // attachment was uploaded won't know to re-sync.
      if (allowWrites && attachmentResult.uploadedCount > 0) {
        await AttachmentSyncOperation.requireSyncOn();
        await _realtime.incrementVersion();
        AttachmentSyncOperation.requireCurrent();
      }
    } else {
      // Committed uploads are durable even when other attachment items remain
      // pending. Notify replicas before reporting the phase as incomplete.
      if (allowWrites && attachmentResult.uploadedCount > 0) {
        await AttachmentSyncOperation.requireSyncOn();
        await _realtime.incrementVersion();
        AttachmentSyncOperation.requireCurrent();
      }
      AppLogger.instance.event(
        syncAttachmentCheckpoint(
          attachmentResult.degraded
              ? SyncDiagnosticStatus.observed
              : SyncDiagnosticStatus.failed,
        ),
        fields: syncCheckpointFields(
          stage: 'attachment_phase',
          status: attachmentResult.degraded
              ? SyncDiagnosticStatus.observed
              : SyncDiagnosticStatus.failed,
          elapsed: sw.elapsed,
          completed:
              attachmentResult.uploadedCount + attachmentResult.downloadedCount,
          total: progress.pendingAttachments,
          failed: attachmentResult.failedCount,
        ),
        releaseVisible: true,
      );
      final cause = attachmentResult.cause;
      final diagnostic = cause == null
          ? null
          : AttachmentDownloadFailure.forDiagnostics(cause);
      AppLogger.instance.event(
        LogEvents.syncAttachmentCycleDegraded,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'source': LogValue.token('full'),
          'reason': LogValue.name(
            AttachmentCycleResult(attachmentResult).failureReason!,
          ),
          'held': LogValue.count(attachmentResult.heldCount),
          'completed': LogValue.count(
            attachmentResult.uploadedCount + attachmentResult.downloadedCount,
          ),
          'failed': LogValue.count(attachmentResult.failedCount),
          if (diagnostic != null)
            ...failureReasonFields(
              diagnostic,
              fallbackCode: unknownDiagnosticErrorCode('sync'),
            ),
        },
        error: diagnostic ?? attachmentResult.error,
      );
    }

    return AttachmentCycleResult(attachmentResult, elapsedMs: elapsedMs);
  }

  /// Realtime-trigger attachment block. No orphan retry, no cleanup, no
  /// version bump — realtime triggers run on every cross-device
  /// notification and should stay light.
  Future<AttachmentCycleResult> runForRealtime({String? runId}) async {
    final attachmentService = _attachmentSyncService;
    final batteryInfo = _batteryService.lastKnownInfo;
    if (!_enabled ||
        attachmentService == null ||
        batteryInfo.shouldSkipAttachmentSync) {
      return const AttachmentCycleResult.skipped();
    }
    if (!_ownerCanTransfer()) return const AttachmentCycleResult.retired();

    final result = await _runPhase(
      runId,
      () => attachmentService.syncAttachments(runId: runId),
    );
    if (result.success) {
      AppLogger.instance.event(
        LogEvents.syncAttachmentCycleTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'source': LogValue.token('realtime'),
          'held': LogValue.count(result.heldCount),
          'uploaded': LogValue.count(result.uploadedCount),
          'downloaded': LogValue.count(result.downloadedCount),
        },
      );
    } else {
      final cause = result.cause;
      final diagnostic = cause == null
          ? null
          : AttachmentDownloadFailure.forDiagnostics(cause);
      AppLogger.instance.event(
        LogEvents.syncAttachmentCycleDegraded,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'source': LogValue.token('realtime'),
          'held': LogValue.count(result.heldCount),
          'failed': LogValue.count(result.failedCount),
          'reason': LogValue.name(AttachmentCycleResult(result).failureReason!),
          if (diagnostic != null)
            ...failureReasonFields(
              diagnostic,
              fallbackCode: unknownDiagnosticErrorCode('sync'),
            ),
        },
        error: diagnostic ?? result.error,
      );
    }
    return AttachmentCycleResult(result);
  }

  Future<void> _runOrphanCleanupLoop(
    AttachmentSyncService service, {
    String? runId,
  }) async {
    AppLogger.instance.event(
      LogEvents.syncAttachmentOrphanCleanupTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'phase': LogValue.token('started'),
      },
    );
    int totalCleaned = 0;
    const maxBatches = 20; // Safety limit: max 200 orphans per cleanup
    int batchCount = 0;

    while (batchCount < maxBatches) {
      final orphanResult = await service.cleanupOrphanedAttachments(
        runId: runId,
      );

      AttachmentSyncOperation.requireCurrent();
      if (!orphanResult.success) {
        AppLogger.instance.event(
          LogEvents.syncAttachmentOrphanCleanupDegraded,
          fields: {'runRef': LogValue.ref(SyncLog.runRef(runId))},
          error: orphanResult.error,
          localErrorDetail: true,
        );
        break;
      }

      if (orphanResult.cleanedCount == 0) {
        // No more orphans found
        break;
      }

      totalCleaned += orphanResult.cleanedCount;
      batchCount++;
      AppLogger.instance.event(
        LogEvents.syncAttachmentOrphanCleanupTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'phase': LogValue.token('batch'),
          'batch': LogValue.count(batchCount),
          'count': LogValue.count(orphanResult.cleanedCount),
        },
      );
    }

    if (totalCleaned > 0) {
      AppLogger.instance.event(
        LogEvents.syncAttachmentOrphanCleanupOk,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'count': LogValue.count(totalCleaned),
        },
      );
    } else {
      AppLogger.instance.event(
        LogEvents.syncAttachmentOrphanCleanupTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'phase': LogValue.token('empty'),
          'count': LogValue.count(0),
        },
      );
    }
  }

  // ---------------------------------------------------------------
  // Parent-fetch glue, wired into AttachmentSyncService.onFetchMissingMessages
  // in the constructor. Attachments reference message sync_ids; if a
  // parent message is older than the incremental pull window the
  // attachment service calls _fetchMessagesBySyncIds to grab it ad-hoc.
  // ---------------------------------------------------------------

  /// Check if a conversation exists and is active (not deleted) in cloud.
  /// Returns true if exists and is active, false if deleted or not found.
  Future<bool> _isCloudConversationActive(String convSyncId) async {
    try {
      _requireOwner();
      final result = await _readParent(
        _supabase
            .from('sync_conversations')
            .select('sync_id')
            .eq('user_id', _requireOwner())
            .eq('sync_id', convSyncId)
            .eq('is_deleted', false)
            .maybeSingle(),
        entityType: 'conversation',
        phase: 'status_check',
      );
      return result != null;
    } catch (e) {
      if (e is SyncOwnershipException || e is BoundedRemoteTimeout) rethrow;
      AttachmentSyncOperation.requireCurrent();
      AppLogger.instance.event(
        LogEvents.syncAttachmentParentLookupDegraded,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(_activeRunId)),
          'phase': LogValue.token('status_check'),
          'entityRef': LogValue.ref(LogRef.uuid(convSyncId)),
        },
        error: e,
        localErrorDetail: true,
      );
      return true; // Assume exists on error to avoid data loss
    }
  }

  /// Fetch a single conversation from cloud by its sync_id and create locally.
  /// Returns true if successfully fetched and created, false otherwise.
  Future<bool> _fetchConversationBySyncId(String convSyncId) async {
    try {
      _requireOwner();
      final remoteConv = await _readParent(
        _supabase
            .from('sync_conversations')
            .select()
            .eq('user_id', _requireOwner())
            .eq('sync_id', convSyncId)
            .eq('is_deleted', false)
            .maybeSingle(),
        entityType: 'conversation',
        phase: 'fetch',
      );

      if (remoteConv == null) return false;
      _requireOwner();

      // Decrypt and insert using existing _createLocalConversation pattern
      final encrypted = EncryptedSyncData(
        encryptedContent: remoteConv['encrypted_data'] as String,
        nonce: remoteConv['nonce'] as String,
      );
      final revision = remoteConv['revision'] as int? ?? 1;
      final data = await _encryption.decryptConversation(
        encrypted,
        context: SyncCiphertextContext(
          ownerUserId: _requireOwner(),
          recordType: 'sync_conversations',
          recordId: convSyncId,
          revision: revision,
        ),
      );

      _requireOwner();
      await _pull.createLocalConversation(
        convSyncId,
        data,
        revision,
        runId: _activeRunId,
      );

      AppLogger.instance.event(
        LogEvents.syncAttachmentParentLookupObserved,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(_activeRunId)),
          'phase': LogValue.token('fetch'),
          'entityRef': LogValue.ref(LogRef.uuid(convSyncId)),
        },
      );
      return true;
    } catch (e) {
      if (e is SyncOwnershipException || e is BoundedRemoteTimeout) rethrow;
      AttachmentSyncOperation.requireCurrent();
      AppLogger.instance.event(
        LogEvents.syncAttachmentParentLookupDegraded,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(_activeRunId)),
          'phase': LogValue.token('fetch'),
          'entityRef': LogValue.ref(LogRef.uuid(convSyncId)),
        },
        error: e,
        localErrorDetail: true,
      );
      return false;
    }
  }

  Future<void> _fetchMessagesBySyncIds(Set<String> syncIds) async {
    if (syncIds.isEmpty) return;

    final userId = _requireOwner();

    try {
      AppLogger.instance.event(
        LogEvents.syncAttachmentParentBatchTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(_activeRunId)),
          'phase': LogValue.token('fetch'),
          'count': LogValue.count(syncIds.length),
        },
      );

      // Fetch by stable IDs without a time filter. Chunk the IN predicate to
      // keep request URLs bounded, then keyset-page every chunk.
      const queryBatchSize = 100;
      final requestedIds = syncIds.toList(growable: false);
      final remoteMsgs = <Map<String, dynamic>>[];
      for (
        var offset = 0;
        offset < requestedIds.length;
        offset += queryBatchSize
      ) {
        final end = (offset + queryBatchSize).clamp(0, requestedIds.length);
        final batchIds = requestedIds.sublist(offset, end);
        remoteMsgs.addAll(
          await SyncRemotePager.fetchAll(
            buildQuery: () => _supabase
                .from('sync_messages')
                .select()
                .eq('user_id', _requireOwner())
                .eq('is_deleted', false)
                .inFilter('sync_id', batchIds),
            boundPage: (operation) => _readParent(
              operation,
              entityType: 'message',
              phase: 'parent_page',
            ),
          ),
        );
        _requireOwner();
      }

      AppLogger.instance.event(
        LogEvents.syncAttachmentParentBatchTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(_activeRunId)),
          'phase': LogValue.token('process'),
          'count': LogValue.count(remoteMsgs.length),
        },
      );

      int processed = 0;
      for (final remote in remoteMsgs) {
        _requireOwner();
        try {
          final syncId = remote['sync_id'] as String;
          final convSyncId = remote['conversation_sync_id'] as String;

          // Find parent conversation
          var parentConv = await (_db.select(
            _db.conversations,
          )..where((t) => t.syncId.equals(convSyncId))).getSingleOrNull();

          if (parentConv == null) {
            // Check if conversation is deleted in cloud vs just unsynced
            final cloudConvActive = await _isCloudConversationActive(
              convSyncId,
            );

            if (!cloudConvActive) {
              // Conversation deleted in cloud - skip (cleanup via normal sync)
              AppLogger.instance.event(
                LogEvents.syncAttachmentParentLookupTrace,
                fields: {
                  'runRef': LogValue.ref(SyncLog.runRef(_activeRunId)),
                  'reason': LogValue.token('parent_deleted'),
                  'entityRef': LogValue.ref(LogRef.uuid(syncId)),
                  'parentRef': LogValue.ref(LogRef.uuid(convSyncId)),
                },
              );
              continue;
            }

            // Conversation exists in cloud - fetch it first
            AppLogger.instance.event(
              LogEvents.syncAttachmentParentLookupTrace,
              fields: {
                'runRef': LogValue.ref(SyncLog.runRef(_activeRunId)),
                'reason': LogValue.token('parent_missing'),
                'entityRef': LogValue.ref(LogRef.uuid(syncId)),
                'parentRef': LogValue.ref(LogRef.uuid(convSyncId)),
              },
            );
            final fetched = await _fetchConversationBySyncId(convSyncId);

            if (!fetched) {
              AppLogger.instance.event(
                LogEvents.syncAttachmentParentLookupDegraded,
                fields: {
                  'runRef': LogValue.ref(SyncLog.runRef(_activeRunId)),
                  'reason': LogValue.token('parent_fetch_failed'),
                  'entityRef': LogValue.ref(LogRef.uuid(syncId)),
                  'parentRef': LogValue.ref(LogRef.uuid(convSyncId)),
                },
              );
              continue;
            }

            // Re-query for the conversation we just inserted
            parentConv = await (_db.select(
              _db.conversations,
            )..where((t) => t.syncId.equals(convSyncId))).getSingleOrNull();

            if (parentConv == null) {
              AppLogger.instance.event(
                LogEvents.syncAttachmentParentLookupDegraded,
                fields: {
                  'runRef': LogValue.ref(SyncLog.runRef(_activeRunId)),
                  'reason': LogValue.token('parent_still_missing'),
                  'entityRef': LogValue.ref(LogRef.uuid(syncId)),
                  'parentRef': LogValue.ref(LogRef.uuid(convSyncId)),
                },
              );
              continue;
            }
          }

          // Check if we already have this message
          final existing = await (_db.select(
            _db.messages,
          )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();

          if (existing != null) {
            continue; // Already have it
          }

          // Decrypt and insert the message
          final encrypted = EncryptedSyncData(
            encryptedContent: remote['encrypted_data'] as String,
            nonce: remote['nonce'] as String,
          );

          final revision = remote['revision'] as int? ?? 1;
          final decrypted = await _encryption.decryptMessage(
            encrypted,
            context: SyncCiphertextContext(
              ownerUserId: userId,
              recordType: 'sync_messages',
              recordId: syncId,
              revision: revision,
            ),
          );

          _requireOwner();
          await _pull.recoverLocalMessage(
            parentConv.id,
            syncId,
            decrypted,
            revision,
            runId: _activeRunId,
          );

          processed++;
          AppLogger.instance.event(
            LogEvents.syncAttachmentParentLookupTrace,
            fields: {
              'runRef': LogValue.ref(SyncLog.runRef(_activeRunId)),
              'reason': LogValue.token('message_inserted'),
              'entityRef': LogValue.ref(LogRef.uuid(syncId)),
              'parentRowRef': LogValue.ref(LogRef.rowId(parentConv.id)),
            },
          );
        } catch (e) {
          if (e is SyncOwnershipException || e is BoundedRemoteTimeout) {
            rethrow;
          }
          AttachmentSyncOperation.requireCurrent();
          AppLogger.instance.event(
            LogEvents.syncAttachmentParentBatchDegraded,
            fields: {
              'runRef': LogValue.ref(SyncLog.runRef(_activeRunId)),
              'phase': LogValue.token('process'),
            },
            error: e,
            localErrorDetail: true,
          );
        }
      }

      AppLogger.instance.event(
        LogEvents.syncAttachmentParentBatchObserved,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(_activeRunId)),
          'completed': LogValue.count(processed),
          'total': LogValue.count(syncIds.length),
        },
      );
    } catch (e) {
      if (e is BoundedRemoteTimeout) rethrow;
      AttachmentSyncOperation.requireCurrent();
      AppLogger.instance.event(
        LogEvents.syncAttachmentParentBatchFailed,
        fields: {'runRef': LogValue.ref(SyncLog.runRef(_activeRunId))},
        error: SyncLog.unwrapCause(e),
        localErrorDetail: true,
      );
      rethrow;
    }
  }
}
