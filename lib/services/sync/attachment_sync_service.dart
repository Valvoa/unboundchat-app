// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:path/path.dart' as path;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../core/config/supabase_providers.dart';
import '../../core/network/http_client_factory.dart';
import '../../core/database/database.dart';
import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/errors/exceptions.dart';
import '../../core/performance/ui_work_context.dart';
import '../../core/utils/app_directories.dart';
import '../../core/utils/attachment_storage_path.dart';
import '../../core/utils/log_ref.dart';
import '../../core/database/tables.dart';
import '../logging/app_logger.dart';
import '../logging/failure_diagnosis.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'attachment_part_file_manager.dart';
import 'attachment_sync_operation.dart';
import 'attachment_blob_path.dart';
import 'attachment_download_failure.dart';
import 'sync_types.dart' show SyncQuarantinedRow;
import 'bounded_postgrest.dart';
import 'remote_blob_store.dart';
import 'presigned_s3_blob_store.dart';
import 'supabase_storage_blob_store.dart';
import 'sync_auth_service.dart';
import 'sync_encryption_service.dart';
import 'sync_identity_guard.dart';
import 'sync_log.dart';
import 'sync_remote_pager.dart';

part 'attachment_sync_remote_maintenance.dart';
part 'attachment_sync_download_batch.dart';
part 'attachment_sync_download_io.dart';
part 'attachment_sync_download_retry.dart';
part 'attachment_sync_download_revalidation.dart';
part 'attachment_sync_result.dart';
part 'attachment_sync_inventory.dart';

/// Syncs encrypted attachment blobs and metadata between devices.
///
/// Attachments:
/// 1. Encrypted locally before upload
/// 2. Stored in S3, with Supabase Storage as the legacy read fallback.
/// 3. Metadata stored in sync_attachments table
///
/// Sync is optional per-device - users can choose not to sync attachments
/// to save bandwidth/storage.
/// Attachments are synced based on their parent message's sync state.
class AttachmentSyncService {
  final AppDatabase _db;
  final SyncEncryptionService _encryption;
  final SyncAuthService _auth;
  final SupabaseClient _supabase;
  final bool Function() _canUpload;
  final SyncTimeouts _timeouts;
  final DateTime Function() _now;
  Future<String?>? _downloadAppVersion;
  final Future<PackageInfo> Function() _packageInfoLoader;
  static const _downloadRetryPolicyVersion = 2;
  List<SyncQuarantinedRow> _downloadQuarantine = const [];
  int _releasedDownloadHolds = 0;
  DateTime? _heldParentProbeAfter;
  int _heldParentProbeCursor = 0;

  /// Bound upgrade recovery independently of history size and pull cursors.
  static const heldParentProbeLimit = 32;
  static const heldParentProbeBackoff = Duration(minutes: 5);

  /// Durable recovery claims admitted in the latest download batch.
  int get releasedDownloadHolds => _releasedDownloadHolds;

  /// Unresolved downloads, including ones held by the durable retry policy.
  List<SyncQuarantinedRow> get downloadQuarantine => _downloadQuarantine;
  late final SyncIdentityGuard _ownershipGuard;
  late final RemoteBlobStore _blobStore;
  late final RemoteBlobStore _legacyBlobStore;
  late final AttachmentPartFileManager _partFileManager;
  final Uuid _uuid = const Uuid();

  /// Maximum file size for sync (50MB)
  static const _maxFileSize = 50 * 1024 * 1024;

  /// Whether a cloud data wipe is in progress
  /// When true, upload operations are blocked to prevent re-uploading deleted data
  bool _isWiping = false;
  Future<void>? _uploadUnderWay;

  /// Set from "delete every cloud file" until the attachment switch changes.
  bool _uploadsHeld = false;
  void releaseUploads() => _uploadsHeld = false;

  /// Set wiping state - blocks upload operations when true
  void setWiping(bool wiping) {
    _isWiping = wiping;
  }

  /// Callback to fetch missing parent messages by their sync IDs
  /// This is set by SyncService to enable fetching parent messages
  /// when attachments are orphaned (parent not yet synced locally)
  Future<void> Function(Set<String> syncIds)? onFetchMissingMessages;

  AttachmentSyncService({
    required AppDatabase db,
    required SyncEncryptionService encryption,
    required SyncAuthService auth,
    SupabaseClient? supabase,
    HttpClientFactory httpClientFactory = createHttpClient,
    RemoteBlobStore? blobStore,
    RemoteBlobStore? legacyBlobStore,
    bool Function()? canUpload,
    SyncIdentityGuard? ownershipGuard,
    SyncTimeouts timeouts = const SyncTimeouts(),
    DateTime Function()? now,
    Future<PackageInfo> Function()? packageInfoLoader,
  }) : _db = db,
       _encryption = encryption,
       _auth = auth,
       _supabase = supabase ?? backendClient(),
       _canUpload = canUpload ?? (() => true),
       _timeouts = timeouts,
       _now = now ?? DateTime.now,
       _packageInfoLoader = packageInfoLoader ?? PackageInfo.fromPlatform {
    _ownershipGuard =
        ownershipGuard ??
        SyncIdentityGuard.fromCurrentSession(
          currentSupabaseUserId: () => _supabase.auth.currentUser?.id,
        );
    _blobStore =
        blobStore ??
        BoundedRemoteBlobStore(
          PresignedS3BlobStore(
            httpClientFactory: httpClientFactory,
            supabase: _supabase,
          ),
          timeout: _blobStoreOperationTimeout,
        );
    _legacyBlobStore =
        legacyBlobStore ??
        BoundedRemoteBlobStore(
          SupabaseStorageBlobStore(_supabase),
          timeout: _blobStoreOperationTimeout,
        );
    _partFileManager = AttachmentPartFileManager(now: now);
  }

  Future<String> _putGenerationBlob(
    String owner,
    String logicalKey,
    Uint8List bytes, {
    int? generation,
  }) async {
    _verifyOwner(owner);
    generation ??= await _readUploadGeneration();
    _verifyOwner(owner);
    final store = _blobStore;
    if (generation == null ||
        generation < 0 ||
        store is! GenerationRemoteBlobStore) {
      throw StateError('Attachment generation-owned storage unavailable');
    }
    final generationStore = store as GenerationRemoteBlobStore;
    final key = await generationStore.putGenerationObject(
      logicalKey,
      bytes,
      resetGeneration: generation,
    );
    _verifyOwner(owner);
    if (await _readUploadGeneration() != generation) {
      throw StateError('Attachment generation changed during upload');
    }
    _verifyOwner(owner);
    return key;
  }

  Future<int?> _readUploadGeneration() =>
      AttachmentSyncOperation.current?.readVerifiedResetGeneration() ??
      _auth.getStoredResetGeneration();

  Duration get _blobStoreOperationTimeout =>
      _timeouts.read.compareTo(_timeouts.write) <= 0
      ? _timeouts.read
      : _timeouts.write;

  Future<T> _boundedAttachmentRead<T>(
    Future<T> Function() operation, {
    required String operationName,
  }) async {
    final ownerId = _ownedUserId();
    try {
      final result = await boundedRemoteCall(
        operation,
        event: LogEvents.syncPullTimedOut,
        within: _timeouts.read,
        fields: {
          'entityType': LogValue.token('attachment'),
          'operation': LogValue.token(operationName),
          'budget': LogValue.elapsed(_timeouts.read),
        },
      );
      _verifyOwner(ownerId);
      return result;
    } on Object {
      _verifyOwner(ownerId);
      rethrow;
    }
  }

  Future<T> _boundedAttachmentWrite<T>(
    Future<T> Function() operation, {
    required String operationName,
  }) async {
    final ownerId = _ownedUserId();
    try {
      final result = await boundedRemoteCall(
        operation,
        event: LogEvents.syncPushTimedOut,
        within: _timeouts.write,
        fields: {
          'entityType': LogValue.token('attachment'),
          'operation': LogValue.token(operationName),
          'budget': LogValue.elapsed(_timeouts.write),
        },
      );
      _verifyOwner(ownerId);
      return result;
    } on Object {
      _verifyOwner(ownerId);
      rethrow;
    }
  }

  void _verifyOwner(String ownerId) {
    if (_ownedUserId() != ownerId) {
      throw const SyncOwnershipException(SyncOwnershipFailure.identityMismatch);
    }
  }

  String _ownedUserId() {
    AttachmentSyncOperation.requireCurrent();
    return _ownershipGuard.requireOwnedAuthenticatedPartition();
  }

  SyncRemotePageBounder _boundAttachmentPage(String operationName) {
    return (operation) =>
        _boundedAttachmentRead(() => operation, operationName: operationName);
  }

  /// Whether we've already checked storage availability this session
  bool _bucketVerified = false;

  /// Ensure the remote blob store is reachable.
  Future<bool> _ensureBucketExists() async {
    if (_bucketVerified) return true;

    try {
      final available = await _blobStore.ensureAvailable();
      AttachmentSyncOperation.requireCurrent();
      _bucketVerified = available;
      return available;
    } catch (e, stackTrace) {
      AttachmentSyncOperation.requireCurrent();
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncAttachmentSyncFailed,
        fields: {'stage': LogValue.token('checking_blob_store')},
        error: SyncLog.unwrapCause(e),
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return false;
    }
  }

  /// Re-encrypts the complete remote attachment inventory for ciphertext
  /// epoch 2 and removes every legacy blob object.
  ///
  /// The account migration lease freezes other sessions while this runs.
  /// Each blob is uploaded to a versioned path before its row is advanced;
  /// the old object is deleted only after the CAS row update succeeds.
  Future<int> migrateRemoteCiphertextToArgon2id() async {
    final userId = _ownedUserId();

    await for (final rows in SyncRemotePager.pages(
      buildQuery: () => _supabase
          .from('sync_attachments')
          .select(
            'sync_id,encrypted_metadata,nonce,storage_path,revision,'
            'updated_at,is_deleted',
          )
          .eq('user_id', userId),
      boundPage: _boundAttachmentPage('ciphertext_migration_inventory'),
    )) {
      _verifyOwner(userId);
      for (final row in rows) {
        _verifyOwner(userId);
        final syncId = row['sync_id'] as String;
        final revision = row['revision'] as int;
        final metadata = EncryptedSyncData(
          encryptedContent: row['encrypted_metadata'] as String,
          nonce: row['nonce'] as String,
        );
        final storagePath = row['storage_path'] as String?;
        final isDeleted = row['is_deleted'] == true;
        final metadataNeedsMigration = !_encryption.isCurrentCiphertext(
          metadata,
        );
        final blobNeedsMigration =
            storagePath != null && !_isCurrentAttachmentBlobPath(storagePath);
        if (!blobNeedsMigration && !isDeleted && storagePath != null) {
          await _decryptAttachmentBlob(
            await _downloadBlob(storagePath),
            storagePath: storagePath,
            context: _attachmentContext(
              userId: userId,
              syncId: syncId,
              revision: revision,
              domain: 'blob',
            ),
          );
        }
        if (!metadataNeedsMigration && !blobNeedsMigration) continue;

        final metadataContext = _attachmentContext(
          userId: userId,
          syncId: syncId,
          revision: revision,
          domain: 'metadata',
        );
        final nextMetadata = metadataNeedsMigration
            ? await _encryption.encryptJson(
                await _encryption.decryptJson(
                  metadata,
                  context: metadataContext,
                ),
                context: metadataContext,
              )
            : metadata;
        String? nextStoragePath = storagePath;
        if (blobNeedsMigration && isDeleted) {
          // Tombstones retain metadata for revision convergence, but their blob
          // is intentionally absent. Clear the obsolete path without requiring
          // the deleted payload to exist.
          nextStoragePath = null;
        } else if (blobNeedsMigration) {
          final plaintext = await _decryptAttachmentBlob(
            await _downloadBlob(storagePath),
            storagePath: storagePath,
            context: _attachmentContext(
              userId: userId,
              syncId: syncId,
              revision: revision,
              domain: 'blob',
            ),
            allowLegacyFormat: true,
          );
          final currentBlob = await _encryption.encryptAttachmentData(
            plaintext,
            context: _attachmentContext(
              userId: userId,
              syncId: syncId,
              revision: revision,
              domain: 'blob',
            ),
          );
          final currentNonce = base64Decode(currentBlob.nonce);
          final currentContent = currentBlob.encryptedContent.codeUnits;
          final encodedBlob =
              Uint8List(currentNonce.length + currentContent.length)
                ..setRange(0, currentNonce.length, currentNonce)
                ..setRange(
                  currentNonce.length,
                  currentNonce.length + currentContent.length,
                  currentContent,
                );
          nextStoragePath =
              '$userId/$syncId/v${_encryption.authorizedWriteFormat}/file.bin';
          _verifyOwner(userId);
          nextStoragePath = await _putGenerationBlob(
            userId,
            nextStoragePath,
            encodedBlob,
          );
          _verifyOwner(userId);
        }

        _verifyOwner(userId);
        final updated = await _boundedAttachmentWrite(
          () => _supabase.rpc<bool>(
            _encryption.authorizedWriteFormat == 3
                ? 'rewrite_sync_ciphertext_v3'
                : 'rewrite_sync_ciphertext',
            params: {
              'p_table_name': 'sync_attachments',
              'p_sync_id': syncId,
              'p_expected_revision': revision,
              'p_ciphertext': nextMetadata.encryptedContent,
              'p_nonce': nextMetadata.nonce,
              'p_storage_path': nextStoragePath,
            },
          ),
          operationName: 'ciphertext_migration_rewrite',
        );
        if (!updated) {
          if (blobNeedsMigration && nextStoragePath != null) {
            _verifyOwner(userId);
            await _blobStore.deleteObjects([nextStoragePath]);
          }
          throw StateError('Attachment changed during ciphertext migration');
        }
        if (blobNeedsMigration) {
          await _deleteBlobs([storagePath]);
        }
      }
    }

    return sweepLegacyCiphertextBlobs();
  }

  /// Reuses the revision-preserving inventory sweep with the currently
  /// authorized format. Callers enable v3 before entering this migration.
  Future<int> migrateRemoteCiphertextToAad() {
    return migrateRemoteCiphertextToArgon2id();
  }

  /// Deletes every blob key outside the currently authorized wire format.
  ///
  /// This also runs after each epoch commit so uploads authorized immediately
  /// before a global write freeze are removed on later syncs.
  Future<int> sweepLegacyCiphertextBlobs() async {
    final userId = _ownedUserId();

    final legacyKeys = <String>{};
    for (final store in {_blobStore, _legacyBlobStore}) {
      if (!await store.ensureAvailable()) {
        _verifyOwner(userId);
        throw RemoteBlobStoreException(
          'Attachment blob store unavailable during ciphertext cleanup',
        );
      }
      _verifyOwner(userId);
      legacyKeys.addAll(
        (await store.listObjectKeys(
          prefix: '$userId/',
        )).where((key) => !_isCurrentAttachmentBlobPath(key)),
      );
    }
    if (legacyKeys.isNotEmpty) {
      _verifyOwner(userId);
      await _deleteBlobs(legacyKeys.toList(growable: false));
    }

    final remaining = <String>{};
    for (final store in {_blobStore, _legacyBlobStore}) {
      remaining.addAll(
        (await store.listObjectKeys(
          prefix: '$userId/',
        )).where((key) => !_isCurrentAttachmentBlobPath(key)),
      );
    }
    return remaining.length;
  }

  bool _isCurrentAttachmentBlobPath(String key) =>
      key.endsWith('/v${_encryption.authorizedWriteFormat}/file.bin');

  String _attachmentBlobPath(String userId, String syncId) {
    final format = _encryption.authorizedWriteFormat;
    if (format == 1) return '$userId/$syncId/file.bin';
    return '$userId/$syncId/v$format/file.bin';
  }

  /// Get the pre-message-phase attachment estimate used by overall progress.
  ///
  /// This intentionally preserves the original query ordering: when no parent
  /// message has a sync identity yet, it returns without scanning remote
  /// attachments. The transfer phase uses [getPendingAttachmentTransferCount]
  /// after message sync has completed.
  Future<int> getPendingAttachmentCount() {
    return _getPendingAttachmentCount(
      includeUploads: true,
      forTransferPhase: false,
    );
  }

  /// Get the attachment work the transfer phase will actually process.
  ///
  /// Uploads are limited to available local files whose parent messages have
  /// acknowledged sync identities. Downloads include every active cloud attachment whose
  /// local bytes are unavailable, including rows whose local metadata remains.
  Future<int> getPendingAttachmentTransferCount({
    required bool includeUploads,
  }) {
    return _getPendingAttachmentCount(
      includeUploads: includeUploads,
      forTransferPhase: true,
    );
  }

  /// Sync all pending attachments
  /// [onProgress] is called after each attachment is uploaded/downloaded
  Future<AttachmentSyncResult> syncAttachments({
    void Function()? onProgress,
    bool allowUploads = true,
    String? runId,
  }) async {
    Future<AttachmentSyncResult> transfer() => _syncAttachments(
      onProgress: onProgress,
      allowUploads: allowUploads,
      runId: runId,
    );
    if (AttachmentSyncOperation.current != null) return transfer();

    final session = _supabase.auth.currentSession;
    try {
      return await AttachmentSyncOperation(
        () => AttachmentSyncOperation.matchesSession(
          session,
          _supabase.auth.currentSession,
        ),
        runId,
      ).run(transfer);
    } on AsyncOperationCancelledException {
      _ownershipGuard.requireOwnedAuthenticatedPartition();
      rethrow;
    }
  }

  Future<AttachmentSyncResult> _syncAttachments({
    void Function()? onProgress,
    required bool allowUploads,
    String? runId,
  }) async {
    _releasedDownloadHolds = 0;
    final diagnosticElapsed = Stopwatch()..start();
    final ownerId = _ownedUserId();
    if (!_auth.isAuthenticated || !_encryption.isInitialized) {
      return AttachmentSyncResult.failure('Not authenticated or encrypted');
    }
    if (!await _auth.ensureCurrentResetGeneration()) {
      _verifyOwner(ownerId);
      return AttachmentSyncResult.failure('Stale sync reset generation');
    }
    _verifyOwner(ownerId);

    final attachmentsDirectory = await AppDirectories.getAttachmentsDirectory(
      identity: _db.localDataIdentity,
    );
    _verifyOwner(ownerId);
    await _partFileManager.purgeStaleFiles(attachmentsDirectory);
    _verifyOwner(ownerId);

    // Ensure bucket exists before syncing
    AppLogger.instance.event(
      syncAttachmentCheckpoint(SyncDiagnosticStatus.started),
      fields: syncCheckpointFields(
        stage: 'checking_blob_store',
        status: SyncDiagnosticStatus.started,
        elapsed: diagnosticElapsed.elapsed,
      ),
      releaseVisible: true,
    );
    final bucketReady = await _ensureBucketExists();
    _verifyOwner(ownerId);
    if (!bucketReady) {
      AppLogger.instance.event(
        syncAttachmentCheckpoint(SyncDiagnosticStatus.failed),
        fields: syncCheckpointFields(
          stage: 'checking_blob_store',
          status: SyncDiagnosticStatus.failed,
          elapsed: diagnosticElapsed.elapsed,
          failed: 1,
        ),
        releaseVisible: true,
      );
      return AttachmentSyncResult.failure(
        'Storage bucket not available. Attachment blob storage is not available.',
      );
    }
    AppLogger.instance.event(
      syncAttachmentCheckpoint(SyncDiagnosticStatus.completed),
      fields: syncCheckpointFields(
        stage: 'checking_blob_store',
        status: SyncDiagnosticStatus.completed,
        elapsed: diagnosticElapsed.elapsed,
      ),
      releaseVisible: true,
    );

    int held = 0;
    int uploaded = 0;
    int downloaded = 0;
    int uploadFailures = 0;
    String? uploadError;
    final evidence = _AttachmentFailureEvidence();

    try {
      AppLogger.instance.event(
        LogEvents.syncAttachmentCycleTrace,
        fields: {
          'step': LogValue.token('phases_started'),
          'allowUploads': LogValue.flag(allowUploads),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
      );

      // Push local attachments only when the caller and entitlement gate allow
      // sync writes. Downloads remain available for recovery after expiry.
      if (allowUploads && _canUpload()) {
        // Capture before downloads: inventory failures must not erase holds.
        held = _isWiping ? 0 : await _heldAttachmentCount();
        if (held > 0) {
          AppLogger.instance.event(
            LogEvents.syncAttachmentCycleBlocked,
            fields: {
              'reason': LogValue.token('parents_unacknowledged'),
              'count': LogValue.count(held),
              'runRef': LogValue.ref(SyncLog.runRef(runId)),
            },
          );
        }
        final uploadResult = await _uploadPendingAttachments(
          onProgress: onProgress,
          runId: runId,
        );
        _verifyOwner(ownerId);
        uploaded = uploadResult.uploadedCount;
        if (!uploadResult.success) {
          uploadFailures = uploadResult.failedCount;
          uploadError = uploadResult.error ?? 'Attachment upload phase failed';
          evidence.retain(uploadResult.cause, uploadResult.causeStackTrace);
        }
        if (held > 0) {
          // Repair after selection: these bytes stay held for this cycle and
          // become admitted in the next cycle's inventory/progress snapshot.
          await _reconcileHeldParents(runId: runId);
        }
      } else {
        AppLogger.instance.event(
          LogEvents.syncAttachmentCycleTrace,
          fields: {
            'step': LogValue.token('upload_write_locked'),
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
          },
        );
      }

      // Notify other devices if we uploaded anything
      if (uploaded > 0) {
        await _incrementSyncVersion(runId: runId);
        _verifyOwner(ownerId);
      }

      // Pull remote attachments
      _downloadQuarantine = const [];
      final downloadResult = await _downloadMissingAttachments(
        onProgress: onProgress,
        runId: runId,
      );
      _verifyOwner(ownerId);
      downloaded = downloadResult.downloadedCount;
      evidence.retain(downloadResult.cause, downloadResult.causeStackTrace);
      if (uploadFailures > 0 || !downloadResult.success) {
        final downloadFailures = downloadResult.success
            ? 0
            : downloadResult.failedCount;
        final error = uploadFailures > 0 && downloadFailures > 0
            ? 'Attachment uploads and downloads incomplete'
            : uploadFailures > 0
            ? uploadError!
            : downloadResult.error ?? 'Attachment download phase failed';
        return AttachmentSyncResult.failure(
          error,
          cause: evidence.cause,
          causeStackTrace: evidence.stack,
          uploadedCount: uploaded,
          downloadedCount: downloaded,
          failedCount: uploadFailures + downloadFailures,
          heldCount: held,
          downloadPhaseCompleted: downloadResult.downloadPhaseCompleted,
          degraded: uploadFailures == 0 && downloadResult.degraded,
        );
      }

      AppLogger.instance.event(
        LogEvents.syncAttachmentCycleTrace,
        fields: {
          'step': LogValue.token('phases_completed'),
          'uploaded': LogValue.count(uploaded),
          'downloaded': LogValue.count(downloaded),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
      );

      return AttachmentSyncResult.success(
        uploadedCount: uploaded,
        downloadedCount: downloaded,
        heldCount: held,
        downloadPhaseCompleted: true,
      );
    } catch (e, stackTrace) {
      AttachmentSyncOperation.requireCurrent();
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncAttachmentSyncFailed,
        fields: {'runRef': LogValue.ref(SyncLog.runRef(runId))},
        error: SyncLog.unwrapCause(e),
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      evidence.retain(e, stackTrace);
      return AttachmentSyncResult.failure(
        SyncLog.errorSummary(e),
        cause: evidence.cause,
        causeStackTrace: evidence.stack,
        uploadedCount: uploaded,
        downloadedCount: downloaded,
        failedCount: uploadFailures == 0 ? 1 : uploadFailures,
        heldCount: held,
      );
    }
  }

  /// Upload attachments only after their parent's first acknowledged write.
  /// Later pending edits do not revoke that acknowledgement.
  ///
  /// Uses UUID-based syncIds stored in the local DB to prevent collisions
  /// between different devices that might have the same local attachment IDs.
  Future<AttachmentSyncResult> _uploadPendingAttachments({
    void Function()? onProgress,
    String? runId,
  }) async {
    final ownerId = _ownedUserId();
    // Check if wipe is in progress - don't upload anything
    if (_isWiping) {
      AppLogger.instance.event(
        LogEvents.syncAttachmentCycleBlocked,
        fields: {
          'step': LogValue.token('upload_wipe_in_progress'),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
      );
      return AttachmentSyncResult.success(uploadedCount: 0);
    }

    int uploaded = 0;
    int failed = 0;
    final evidence = _AttachmentFailureEvidence();
    final elapsed = Stopwatch()..start();

    try {
      final parentCount = await _syncedAttachmentParentCount();
      if (parentCount == 0) {
        AppLogger.instance.event(
          LogEvents.syncAttachmentCycleTrace,
          fields: {
            'step': LogValue.token('upload_no_parents'),
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
          },
        );
        return AttachmentSyncResult.success(uploadedCount: 0);
      }
      final attachments = await _uploadableAttachments();

      // Get ALL remote attachment syncIds (including deleted ones).
      // We include is_deleted records to prevent re-uploading attachments
      // that were intentionally cleaned up by orphan cleanup. Without this,
      // cleanup marks them is_deleted=true, but the next push sees them as
      // "missing" and re-uploads with is_deleted=false - an infinite loop.
      final remoteAttachments = await SyncRemotePager.fetchAll(
        buildQuery: () => _supabase
            .from('sync_attachments')
            .select('sync_id, updated_at')
            .eq('user_id', ownerId),
        boundPage: _boundAttachmentPage('upload_inventory'),
      );
      _verifyOwner(ownerId);

      final knownAttachmentIds = (remoteAttachments as List)
          .map((r) => r['sync_id'] as String)
          .toSet();
      final pendingAttachments =
          <({Attachment attachment, String parentSyncId})>[];
      var unavailableLocalCount = 0;
      var oversizeLocalCount = 0;
      for (final row in attachments) {
        final attachment = row.attachment;
        final needsUpload =
            attachment.syncId == null ||
            !knownAttachmentIds.contains(attachment.syncId);
        if (!needsUpload) continue;
        final localSize = await _localFileSize(attachment.filePath);
        if (localSize == null) {
          unavailableLocalCount++;
        } else if (localSize > _maxFileSize) {
          // Retrying cannot shrink the file, so it is set aside like a
          // missing one instead of failing every cycle.
          oversizeLocalCount++;
        } else {
          pendingAttachments.add(row);
        }
      }

      AppLogger.instance.event(
        LogEvents.syncAttachmentCycleTrace,
        fields: {
          'step': LogValue.token('upload_scan'),
          'localCount': LogValue.count(attachments.length),
          'parentCount': LogValue.count(parentCount),
          'remoteCount': LogValue.count(knownAttachmentIds.length),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
      );
      AppLogger.instance.event(
        syncAttachmentCheckpoint(SyncDiagnosticStatus.observed),
        fields: syncCheckpointFields(
          stage: 'upload_unavailable_local',
          status: SyncDiagnosticStatus.observed,
          elapsed: elapsed.elapsed,
          completed: unavailableLocalCount,
          total: unavailableLocalCount,
        ),
        releaseVisible: true,
      );
      AppLogger.instance.event(
        syncAttachmentCheckpoint(SyncDiagnosticStatus.observed),
        fields: syncCheckpointFields(
          stage: 'upload_oversize_local',
          status: SyncDiagnosticStatus.observed,
          elapsed: elapsed.elapsed,
          completed: oversizeLocalCount,
          total: oversizeLocalCount,
        ),
        releaseVisible: true,
      );
      AppLogger.instance.event(
        syncAttachmentCheckpoint(SyncDiagnosticStatus.started),
        fields: syncCheckpointFields(
          stage: 'upload_batch',
          status: SyncDiagnosticStatus.started,
          elapsed: elapsed.elapsed,
          total: pendingAttachments.length,
        ),
        releaseVisible: true,
      );

      for (var index = 0; index < pendingAttachments.length; index++) {
        _verifyOwner(ownerId);
        final pending = pendingAttachments[index];
        final attachment = pending.attachment;
        // Check if wipe started during loop - abort immediately
        if (_isWiping) {
          AppLogger.instance.event(
            LogEvents.syncAttachmentCycleBlocked,
            fields: {
              'step': LogValue.token('upload_wipe_started'),
              'uploaded': LogValue.count(uploaded),
              'runRef': LogValue.ref(SyncLog.runRef(runId)),
            },
          );
          final remaining = pendingAttachments.length - index;
          for (var skipped = 0; skipped < remaining; skipped++) {
            onProgress?.call();
          }
          AppLogger.instance.event(
            syncAttachmentCheckpoint(SyncDiagnosticStatus.failed),
            fields: syncCheckpointFields(
              stage: 'upload_batch',
              status: SyncDiagnosticStatus.failed,
              elapsed: elapsed.elapsed,
              completed: pendingAttachments.length,
              total: pendingAttachments.length,
              failed: remaining,
            ),
            releaseVisible: true,
          );
          return AttachmentSyncResult.failure(
            'Attachment upload interrupted by cloud wipe',
            uploadedCount: uploaded,
            failedCount: failed + remaining,
            cause: evidence.cause,
            causeStackTrace: evidence.stack,
          );
        }

        AppLogger.instance.event(
          syncAttachmentCheckpoint(SyncDiagnosticStatus.started),
          fields: syncCheckpointFields(
            stage: 'upload_item',
            status: SyncDiagnosticStatus.started,
            elapsed: elapsed.elapsed,
            completed: index,
            total: pendingAttachments.length,
            failed: failed,
          ),
          releaseVisible: true,
        );
        try {
          final attachmentSyncId = attachment.syncId ?? _uuid.v4();
          if (attachment.syncId == null) {
            // Persist the generated identity before the remote write. If the
            // metadata request or compensating delete fails, the next run
            // retries the same deterministic storage path.
            _verifyOwner(ownerId);
            final reserved =
                await (_db.update(
                  _db.attachments,
                )..where((t) => t.id.equals(attachment.id))).write(
                  AttachmentsCompanion(syncId: Value(attachmentSyncId)),
                );
            if (reserved != 1) {
              throw StateError(
                'Attachment ${attachment.id} was deleted before upload',
              );
            }
          }

          await (_uploadUnderWay = _uploadAttachment(
            attachment,
            pending.parentSyncId,
            attachmentSyncId,
            runId: runId,
          )).whenComplete(() => _uploadUnderWay = null);
          _verifyOwner(ownerId);

          uploaded++;
          AppLogger.instance.event(
            syncAttachmentCheckpoint(SyncDiagnosticStatus.completed),
            fields: syncCheckpointFields(
              stage: 'upload_item',
              status: SyncDiagnosticStatus.completed,
              elapsed: elapsed.elapsed,
              completed: index + 1,
              total: pendingAttachments.length,
              failed: failed,
            ),
            releaseVisible: true,
          );
        } on BoundedRemoteTimeout catch (error, stackTrace) {
          evidence.retain(error, stackTrace);
          failed++;
          AppLogger.instance.event(
            LogEvents.syncPushTimedOut,
            fields: {
              'entity': LogValue.token('attachment'),
              'entityRef': LogValue.ref(LogRef.rowId(attachment.id)),
              'runRef': LogValue.ref(SyncLog.runRef(runId)),
            },
            error: error,
          );
          // No syncProgress line here on purpose: boundedRemote already
          // emitted sync.push.timed_out for this item, the warning above
          // states the outcome is unknown, and the incremented `failed` count
          // is carried by the next item's progress line. Adding a legacy
          // emitter call would also raise a pinned ratchet.
        } catch (e, stackTrace) {
          AttachmentSyncOperation.requireCurrent();
          if (e is SyncOwnershipException) rethrow;
          evidence.retain(e, stackTrace);
          failed++;
          AppLogger.instance.event(
            LogEvents.syncAttachmentCycleDegraded,
            fields: {
              'step': LogValue.token('upload_item'),
              'entityRef': LogValue.ref(LogRef.rowId(attachment.id)),
              'runRef': LogValue.ref(SyncLog.runRef(runId)),
            },
            error: e,
          );
          AppLogger.instance.event(
            syncAttachmentCheckpoint(SyncDiagnosticStatus.failed),
            fields: syncCheckpointFields(
              stage: 'upload_item',
              status: SyncDiagnosticStatus.failed,
              elapsed: elapsed.elapsed,
              completed: index + 1,
              total: pendingAttachments.length,
              failed: failed,
              error: e,
              errorCode: _remoteBlobErrorCode(e),
            ),
            releaseVisible: true,
          );
        } finally {
          // Every item in the initial pending count terminates exactly once,
          // even when it remains pending for a later retry.
          onProgress?.call();
        }
      }

      final uploadStatus = failed == 0
          ? SyncDiagnosticStatus.completed
          : SyncDiagnosticStatus.failed;
      AppLogger.instance.event(
        syncAttachmentCheckpoint(uploadStatus),
        fields: syncCheckpointFields(
          stage: 'upload_batch',
          status: uploadStatus,
          elapsed: elapsed.elapsed,
          completed: pendingAttachments.length,
          total: pendingAttachments.length,
          failed: failed,
        ),
        releaseVisible: true,
      );
      if (failed > 0) {
        return AttachmentSyncResult.failure(
          'Attachment uploads incomplete',
          cause: evidence.cause,
          causeStackTrace: evidence.stack,
          uploadedCount: uploaded,
          failedCount: failed,
        );
      }
      return AttachmentSyncResult.success(uploadedCount: uploaded);
    } on BoundedRemoteTimeout catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncPushTimedOut,
        fields: {
          'entity': LogValue.token('attachment_inventory'),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
        error: e,
      );
      evidence.retain(e, stackTrace);
      return AttachmentSyncResult.failure(
        SyncLog.errorSummary(e),
        cause: evidence.cause,
        causeStackTrace: evidence.stack,
        uploadedCount: uploaded,
        failedCount: failed == 0 ? 1 : failed,
      );
    } catch (e, stackTrace) {
      AttachmentSyncOperation.requireCurrent();
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncPushDegraded,
        fields: {
          'entity': LogValue.token('attachment'),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
        error: e,
      );
      evidence.retain(e, stackTrace);
      return AttachmentSyncResult.failure(
        SyncLog.errorSummary(e),
        cause: evidence.cause,
        causeStackTrace: evidence.stack,
        uploadedCount: uploaded,
        failedCount: failed == 0 ? 1 : failed,
      );
    }
  }

  /// Size of the local file at [filePath], or null when no file is there.
  Future<int?> _localFileSize(String filePath) async {
    final stat = await File(filePath).stat();
    return stat.type == FileSystemEntityType.file ? stat.size : null;
  }

  /// Upload a single attachment
  Future<void> _uploadAttachment(
    Attachment attachment,
    String messageSyncId,
    String attachmentSyncId, {
    String? runId,
  }) async {
    final userId = _ownedUserId();
    // Check file size
    final file = File(attachment.filePath);
    if (!await file.exists()) {
      throw Exception('Attachment file not found');
    }

    final fileSize = await file.length();
    if (fileSize > _maxFileSize) {
      throw Exception(
        'File too large: ${fileSize ~/ 1024 ~/ 1024}MB (max 50MB)',
      );
    }

    // Read and encrypt file data
    final fileData = await file.readAsBytes();
    const revision = 1;
    final encrypted = await _encryption.encryptAttachmentData(
      fileData,
      context: _attachmentContext(
        userId: userId,
        syncId: attachmentSyncId,
        revision: revision,
        domain: 'blob',
      ),
    );

    // The upload scan is only a snapshot. A user may delete the attachment or
    // its parent while encryption is running, so re-read both immediately
    // before the first remote side effect.
    if (!await _attachmentStillUploadable(
      attachmentId: attachment.id,
      messageSyncId: messageSyncId,
      attachmentSyncId: attachmentSyncId,
    )) {
      throw StateError(
        'Attachment ${attachment.id} or its parent was deleted during upload',
      );
    }
    _verifyOwner(userId);

    // Use generic filename for privacy - original is preserved in encrypted metadata
    // This prevents filename exposure in Supabase URLs and Cloudflare logs
    var storagePath = _attachmentBlobPath(userId, attachmentSyncId);

    // Prepend nonce to encrypted data (nonce is not secret, just must be unique)
    // This ensures we can decrypt without needing a separate nonce column
    final nonceBytes = base64.decode(encrypted.nonce);
    final contentBytes = Uint8List.fromList(
      encrypted.encryptedContent.codeUnits,
    );
    final combinedData = Uint8List(nonceBytes.length + contentBytes.length);
    combinedData.setRange(0, nonceBytes.length, nonceBytes);
    combinedData.setRange(nonceBytes.length, combinedData.length, contentBytes);

    // Upload encrypted data with prepended nonce to remote blob storage.
    _verifyOwner(userId);
    final generation = await _readUploadGeneration();
    _verifyOwner(userId);
    await AttachmentSyncOperation.requireSyncOn(uploadsHeld: _uploadsHeld);
    storagePath = await _putGenerationBlob(
      userId,
      storagePath,
      combinedData,
      generation: generation,
    );
    _verifyOwner(userId);

    // Encrypt and store metadata
    final metadataEncrypted = await _encryption.encryptAttachmentMetadata(
      context: _attachmentContext(
        userId: userId,
        syncId: attachmentSyncId,
        revision: revision,
        domain: 'metadata',
      ),
      fileName: attachment.fileName,
      type: attachment.type.name,
      fileSize: fileSize.toInt(),
      mimeType: attachment.mimeType,
    );

    final metadataPayload = {
      'user_id': userId,
      'message_sync_id': messageSyncId,
      'sync_id': attachmentSyncId,
      'encrypted_metadata': metadataEncrypted.encryptedContent,
      'nonce': metadataEncrypted.nonce,
      'storage_path': storagePath,
      'file_size': fileSize,
      'is_deleted': false,
      'revision': revision,
      'base_revision': -1,
    };

    // Attachment metadata is immutable for a sync ID. A definitive metadata
    // rejection after the blob write is compensated. Ambiguous failures retain
    // the blob and retry the persisted deterministic path; deleting it could
    // otherwise break a metadata row whose commit acknowledgement was lost.
    if (await _readUploadGeneration() != generation) {
      throw StateError('Attachment generation changed during upload');
    }
    _verifyOwner(userId);
    try {
      await _boundedAttachmentWrite(
        () => _supabase
            .from('sync_attachments')
            .upsert(
              metadataPayload,
              onConflict: 'user_id,sync_id',
              ignoreDuplicates: true,
            ),
        operationName: 'metadata_upsert',
      );
    } on BoundedRemoteTimeout {
      // The write may already have committed. Compensation would be
      // destructive, so retain the deterministic blob and retry next cycle.
      rethrow;
    } catch (metadataError, metadataStackTrace) {
      AttachmentSyncOperation.requireCurrent();
      if (metadataError is SyncOwnershipException) rethrow;
      final isDefinitiveRejection =
          metadataError is PostgrestException &&
          (metadataError.code == '23503' ||
              metadataError.message.contains('SYNC_PARENT_NOT_ACTIVE'));
      try {
        final existing = await _boundedAttachmentRead(
          () => _supabase
              .from('sync_attachments')
              .select('is_deleted,storage_path')
              .eq('user_id', userId)
              .eq('sync_id', attachmentSyncId)
              .maybeSingle(),
          operationName: 'metadata_reconciliation',
        );
        if (existing != null) {
          if (existing['is_deleted'] != true &&
              existing['storage_path'] == storagePath) {
            return;
          }
          Error.throwWithStackTrace(metadataError, metadataStackTrace);
        }
      } on BoundedRemoteTimeout {
        // A stalled lookup cannot prove the metadata row is absent.
        Error.throwWithStackTrace(metadataError, metadataStackTrace);
      } catch (lookupError) {
        AttachmentSyncOperation.requireCurrent();
        if (lookupError is SyncOwnershipException) rethrow;
        if (identical(lookupError, metadataError)) rethrow;
        if (!isDefinitiveRejection) {
          Error.throwWithStackTrace(metadataError, metadataStackTrace);
        }
      }

      // A timeout must never reach compensation: deleting the blob could
      // strand a metadata row whose remote write committed after our deadline.
      try {
        _verifyOwner(userId);
        await _deleteBlobs([storagePath], runId: runId);
      } catch (cleanupError) {
        AttachmentSyncOperation.requireCurrent();
        if (cleanupError is SyncOwnershipException) rethrow;
        try {
          _verifyOwner(userId);
          await _boundedAttachmentWrite(
            () => _supabase
                .from('sync_attachments')
                .upsert(
                  {...metadataPayload, 'is_deleted': true},
                  onConflict: 'user_id,sync_id',
                  ignoreDuplicates: true,
                ),
            operationName: 'compensation_tombstone_marker',
          );
        } on BoundedRemoteTimeout {
          rethrow;
        } catch (markerError) {
          AttachmentSyncOperation.requireCurrent();
          if (markerError is SyncOwnershipException) rethrow;
          throw RemoteBlobStoreException(
            'Attachment metadata write failed and blob cleanup '
            'could not be persisted',
            markerError,
          );
        }
      }
      Error.throwWithStackTrace(metadataError, metadataStackTrace);
    }

    AppLogger.instance.event(
      LogEvents.syncAttachmentCycleTrace,
      fields: {
        'step': LogValue.token('uploaded_item'),
        'entityRef': LogValue.ref(LogRef.rowId(attachment.id)),
        'syncRef': LogValue.ref(LogRef.uuid(attachmentSyncId)),
        'parentRef': LogValue.ref(LogRef.uuid(messageSyncId)),
        'byteCount': LogValue.count(fileSize),
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
      },
    );
  }

  Future<bool> _attachmentStillUploadable({
    required int attachmentId,
    required String messageSyncId,
    required String attachmentSyncId,
  }) async {
    final currentAttachment = await (_db.select(
      _db.attachments,
    )..where((t) => t.id.equals(attachmentId))).getSingleOrNull();
    if (currentAttachment == null ||
        currentAttachment.syncId != attachmentSyncId) {
      return false;
    }

    final parent =
        await (_db.select(_db.messages)
              ..where((t) => t.id.equals(currentAttachment.messageId))
              ..where((t) => t.syncId.equals(messageSyncId))
              ..where((t) => _acknowledgedAttachmentParent))
            .getSingleOrNull();
    return parent != null;
  }

  /// Check if a cloud message exists and is active (not deleted)
  /// Returns true if message exists and is_deleted=false
  Future<bool> _isCloudMessageActive(
    String messageSyncId, {
    String? runId,
  }) async {
    try {
      final result = await _boundedAttachmentRead(
        () => _supabase
            .from('sync_messages')
            .select('sync_id')
            .eq('user_id', _ownedUserId())
            .eq('sync_id', messageSyncId)
            .eq('is_deleted', false)
            .maybeSingle(),
        operationName: 'parent_message_active_check',
      );
      return result != null;
      // log-hygiene: ignore boundedRemote emitted the one line for this outcome
    } on BoundedRemoteTimeout {
      // Unknown is deliberately treated as active so orphan cleanup remains
      // fail-safe and cannot tombstone a live attachment.
      return true;
    } catch (e) {
      AttachmentSyncOperation.requireCurrent();
      if (e is SyncOwnershipException) rethrow;
      // On error, assume message might exist to avoid data loss
      AppLogger.instance.event(
        LogEvents.syncAttachmentParentLookupDegraded,
        fields: {
          'parentRef': LogValue.ref(LogRef.uuid(messageSyncId)),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
        error: e,
      );
      return true;
    }
  }

  /// Mark an attachment as deleted only if the caller still holds the server
  /// revision it inspected. Blob deletion happens after the tombstone commits.
  Future<void> _markAttachmentDeleted(
    String syncId,
    String? storagePath,
    int revision, {
    String? runId,
  }) async {
    try {
      final tombstoned = await _tombstoneRemoteAttachment(syncId, revision);
      if (!tombstoned) {
        AppLogger.instance.event(
          LogEvents.syncAttachmentOrphanCleanupDegraded,
          fields: {
            'step': LogValue.token('concurrent_update'),
            'syncRef': LogValue.ref(LogRef.uuid(syncId)),
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
          },
        );
        return;
      }

      try {
        await _deleteTombstonedAttachmentBlob(
          syncId: syncId,
          storagePath: storagePath,
          revision: revision + 1,
          runId: runId,
        );
      } catch (e) {
        AttachmentSyncOperation.requireCurrent();
        if (e is SyncOwnershipException) rethrow;
        // The committed tombstone retains storage_path, so periodic
        // maintenance can retry this deletion without rediscovering the row.
        AppLogger.instance.event(
          LogEvents.syncAttachmentOrphanCleanupDegraded,
          fields: {
            'step': LogValue.token('blob_delete_deferred'),
            'syncRef': LogValue.ref(LogRef.uuid(syncId)),
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
          },
          error: e,
        );
      }

      AppLogger.instance.event(
        LogEvents.syncAttachmentOrphanCleanupOk,
        fields: {
          'step': LogValue.token('parent_deleted'),
          'syncRef': LogValue.ref(LogRef.uuid(syncId)),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
      );
    } on BoundedRemoteTimeout {
      AppLogger.instance.event(
        LogEvents.syncPushTimedOut,
        fields: {
          'entity': LogValue.token('attachment_tombstone'),
          'syncRef': LogValue.ref(LogRef.uuid(syncId)),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
      );
    } catch (e) {
      AttachmentSyncOperation.requireCurrent();
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncAttachmentOrphanCleanupDegraded,
        fields: {
          'step': LogValue.token('mark_deleted'),
          'syncRef': LogValue.ref(LogRef.uuid(syncId)),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
        error: e,
      );
    }
  }

  Future<bool> _tombstoneRemoteAttachment(
    String syncId,
    int expectedRevision,
  ) async {
    await AttachmentSyncOperation.requireSyncOn();
    final ownerId = _ownedUserId();
    final metadata = await _rewrapAttachmentMetadataForRevision(
      syncId: syncId,
      expectedRevision: expectedRevision,
      nextRevision: expectedRevision + 1,
    );
    _verifyOwner(ownerId);
    final updated = await _boundedAttachmentWrite(
      () => _supabase
          .from('sync_attachments')
          .update({
            'is_deleted': true,
            'encrypted_metadata': metadata.encryptedContent,
            'nonce': metadata.nonce,
            'revision': expectedRevision + 1,
            'base_revision': expectedRevision,
          })
          .eq('user_id', ownerId)
          .eq('sync_id', syncId)
          .eq('revision', expectedRevision)
          .eq('is_deleted', false)
          .select('sync_id'),
      operationName: 'orphan_tombstone_cas',
    );
    return (updated as List).isNotEmpty;
  }

  Future<EncryptedSyncData> _rewrapAttachmentMetadataForRevision({
    required String syncId,
    required int expectedRevision,
    required int nextRevision,
  }) async {
    final userId = _ownedUserId();
    final row = await _boundedAttachmentRead(
      () => _supabase
          .from('sync_attachments')
          .select('encrypted_metadata,nonce,revision')
          .eq('user_id', userId)
          .eq('sync_id', syncId)
          .eq('revision', expectedRevision)
          .maybeSingle(),
      operationName: 'tombstone_metadata_revision_read',
    );
    if (row == null) {
      throw StateError('Attachment changed before ciphertext rewrite');
    }
    final encrypted = EncryptedSyncData(
      encryptedContent: row['encrypted_metadata'] as String,
      nonce: row['nonce'] as String,
    );
    if (_encryption.authorizedWriteFormat != 3) {
      if (encrypted.encryptedContent.startsWith('v3:')) {
        throw StateError('Format-3 attachment rewrite is not authorized');
      }
      return encrypted;
    }
    final oldContext = _attachmentContext(
      userId: userId,
      syncId: syncId,
      revision: expectedRevision,
      domain: 'metadata',
    );
    final nextContext = _attachmentContext(
      userId: userId,
      syncId: syncId,
      revision: nextRevision,
      domain: 'metadata',
    );
    return _encryption.encryptJson(
      await _encryption.decryptJson(encrypted, context: oldContext),
      context: nextContext,
    );
  }
}
