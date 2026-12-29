// SPDX-License-Identifier: MIT
part of 'attachment_sync_service.dart';

/// Download cursors live in the existing partition-local SyncState table.
/// They are deliberately separate from the outgoing write queue: treating a
/// failed download as a pending upload can publish a missing file to peers.
extension AttachmentSyncDownloadRetry on AttachmentSyncService {
  String _downloadRetryKey(String syncId) =>
      'attachment_download:${SyncLog.ref('${_ownedUserId()}:$syncId')}';

  String _downloadFingerprint(Map<String, dynamic> remote) => SyncLog.ref(
    jsonEncode([
      remote['revision'],
      remote['storage_path'],
      remote['encrypted_metadata'],
      remote['nonce'],
      remote['file_size'],
    ]),
  );

  Future<Map<String, dynamic>?> _downloadRetry(
    Map<String, dynamic> remote, {
    bool includeChanged = false,
  }) async {
    final row =
        await (_db.select(_db.syncState)..where(
              (t) => t.entityType.equals(
                _downloadRetryKey(remote['sync_id'] as String),
              ),
            ))
            .getSingleOrNull();
    if (row?.lastSyncCursor == null) return null;
    // Only this writer owns the namespace. Invalid local data is surfaced as
    // a DB failure, rather than silently discarding the retry guard.
    final state = jsonDecode(row!.lastSyncCursor!) as Map<String, dynamic>;
    return includeChanged ||
            state['fingerprint'] == _downloadFingerprint(remote)
        ? state
        : null;
  }

  Future<bool> _downloadIsHeld(
    Map<String, dynamic> remote, {
    bool? authHeld,
    String? runId,
  }) async => _revalidateDownloadHold(
    remote,
    authHeld: authHeld ?? await _downloadAuthIsHeld(),
    runId: runId,
  );

  Future<void> _clearDownloadRetry(Map<String, dynamic> remote) async {
    final owner = _ownedUserId();
    _verifyOwner(owner);
    await (_db.delete(_db.syncState)..where(
          (t) => t.entityType.equals(
            _downloadRetryKey(remote['sync_id'] as String),
          ),
        ))
        .go();
  }

  Future<void> _holdDownload(
    Map<String, dynamic> remote,
    AttachmentDownloadFailure failure, {
    String? runId,
  }) async {
    final owner = _ownedUserId();
    final previous = await _downloadRetry(remote);
    final attempt = ((previous?['attempt'] as int? ?? 0) + 1).clamp(1, 16);
    // One minute, then exponential backoff capped at six hours. Permanent
    // faults wait for a changed remote envelope; auth is checked again later
    // because a refreshed session can restore access without a row change.
    final minutes = (1 << (attempt - 1)).clamp(1, 360);
    final next = failure.authRequired
        ? _now().add(const Duration(minutes: 15)).millisecondsSinceEpoch
        : failure.retriable
        ? _now().add(Duration(minutes: minutes)).millisecondsSinceEpoch
        : null;
    final context = await _downloadRecoveryContext();
    final state = {
      ...context,
      if (context['appVersion'] == null) 'appVersion': previous?['appVersion'],
      'fingerprint': _downloadFingerprint(remote),
      'attempt': attempt,
      'next': next,
      'errorCode': failure.errorCode,
      'stage': failure.stage,
      'httpStatus': failure.httpStatus,
      'blobAvailable': previous?['blobAvailable'] == true,
      'nextProbeAt':
          previous?['nextProbeAt'] ??
          _now().add(const Duration(hours: 6)).millisecondsSinceEpoch,
    };
    _verifyOwner(owner);
    await _saveDownloadCursor(
      SyncStateCompanion.insert(
        entityType: _downloadRetryKey(remote['sync_id'] as String),
        lastSyncCursor: Value(jsonEncode(state)),
      ),
    );
    _downloadHoldReceipt(remote, state, runId: runId);
    if (failure.authRequired) {
      _verifyOwner(owner);
      await _saveDownloadCursor(
        SyncStateCompanion.insert(
          entityType: _downloadRetryKey('auth'),
          lastSyncCursor: Value(
            jsonEncode({
              'errorCode': failure.errorCode,
              'stage': failure.stage,
              'httpStatus': failure.httpStatus,
              'attempt': attempt,
            }),
          ),
          lastSyncAt: Value(DateTime.fromMillisecondsSinceEpoch(next!)),
        ),
      );
    }
  }

  Future<void> _saveDownloadCursor(SyncStateCompanion entry) => _db
      .into(_db.syncState)
      .insert(
        entry,
        onConflict: DoUpdate((_) => entry, target: [_db.syncState.entityType]),
      )
      .then((_) {});

  Future<bool> _downloadAuthIsHeld() async {
    final row =
        await (_db.select(_db.syncState)
              ..where((t) => t.entityType.equals(_downloadRetryKey('auth'))))
            .getSingleOrNull();
    return row?.lastSyncAt?.isAfter(_now()) ?? false;
  }

  Future<void> _pruneDownloadRetries(List<dynamic> remotes) async {
    final owner = _ownedUserId();
    final retained = {
      _downloadRetryKey('auth'),
      for (final row in remotes)
        if (row['is_deleted'] != true)
          _downloadRetryKey(row['sync_id'] as String),
    };
    final cursors = await (_db.select(
      _db.syncState,
    )..where((t) => t.entityType.like('attachment_download:%'))).get();
    final staleIds = cursors
        .where((row) => !retained.contains(row.entityType))
        .map((row) => row.id)
        .toList();
    // Keep SQL parameter counts below older mobile SQLite limits.
    for (var offset = 0; offset < staleIds.length; offset += 200) {
      final end = (offset + 200).clamp(0, staleIds.length);
      _verifyOwner(owner);
      await (_db.delete(
        _db.syncState,
      )..where((t) => t.id.isIn(staleIds.sublist(offset, end)))).go();
    }
  }

  SyncQuarantinedRow _quarantinedDownload(
    Map<String, dynamic> remote, {
    String? code,
    String? stage,
  }) => SyncQuarantinedRow(
    entityType: 'attachment',
    syncRef: SyncLog.ref(remote['sync_id']),
    step: stage ?? 'download',
    summary: code ?? AppErrorCode.attachmentDownloadFailed,
  );

  void _logDownloadFailure(AttachmentDownloadFailure failure, {String? runId}) {
    AppLogger.instance.event(
      failure.timedOut
          ? LogEvents.syncAttachmentDownloadTimedOut
          : LogEvents.syncAttachmentDownloadDegraded,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'stage': LogValue.token(failure.stage),
        'errorCode': LogValue.errorCode(failure.errorCode),
        'retriable': LogValue.flag(failure.retriable),
        if (failure.httpStatus != null)
          'httpStatus': LogValue.count(failure.httpStatus!),
      },
      // No raw causes: network errors can carry signed URLs and file errors
      // can carry private paths. The typed wrapper has only safe fields.
      error: failure,
      releaseVisible: true,
    );
  }

  Future<void> _recordDownloadFailure(
    Map<String, dynamic> remote,
    Object error, {
    String? runId,
  }) async {
    AttachmentSyncOperation.requireCurrent();
    if (error is SyncOwnershipException) throw error;
    final failure = AttachmentDownloadFailure.at(
      error,
      error is FormatException || error is TypeError ? 'verify' : 'db',
    );
    _logDownloadFailure(failure, runId: runId);
    await _holdDownload(remote, failure, runId: runId);
    if (failure.unavailable) await _createUnavailableAttachment(remote);
  }

  Future<void> _createUnavailableAttachment(Map<String, dynamic> remote) async {
    final owner = _ownedUserId();
    final syncId = remote['sync_id'] as String;
    final existing = await (_db.select(
      _db.attachments,
    )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();
    if (existing != null) return;
    final message =
        await (_db.select(_db.messages)..where(
              (t) =>
                  t.syncId.equals(remote['message_sync_id'] as String) &
                  t.isDeleted.equals(false),
            ))
            .getSingleOrNull();
    if (message == null) return;
    final metadata = await _decryptRemoteAttachmentMetadata(remote);
    final directory = await AppDirectories.getAttachmentsDirectory(
      identity: _db.localDataIdentity,
    );
    _verifyOwner(owner);
    final storageId = AttachmentStoragePath.safeFileName(
      '',
      attachmentId: syncId,
    );
    // The existing attachment UI displays its missing-file state. The
    // sentinel has no matching bytes and can never be selected for upload.
    await _db
        .into(_db.attachments)
        .insert(
          AttachmentsCompanion.insert(
            messageId: message.id,
            filePath: AttachmentStoragePath.withinDirectory(
              directory.path,
              '.$storageId.unavailable',
            ),
            fileName: metadata['file_name'] as String? ?? 'attachment',
            type: AttachmentType.values.firstWhere(
              (t) => t.name == metadata['type'],
              orElse: () => AttachmentType.document,
            ),
            fileSize: _expectedPlaintextSize(remote, metadata) ?? 0,
            mimeType: Value(metadata['mime_type'] as String?),
            syncId: Value(syncId),
          ),
        );
  }
}
