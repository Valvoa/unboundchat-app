// SPDX-License-Identifier: MIT
part of 'attachment_sync_service.dart';

/// Verified download publication and legacy record adoption.
extension AttachmentSyncDownloadIo on AttachmentSyncService {
  int _attachmentBlobFormat(String storagePath, String owner) {
    final expectedFormat = AttachmentBlobPath.cipherFormat(
      storagePath,
      owner: owner,
    );
    if (expectedFormat == null) {
      const failure = AttachmentDownloadFailure(
        AppErrorCode.attachmentBlobPathInvalid,
        stage: 'decrypt',
      );
      // Counts and flags diagnose an unknown historical shape without exposing
      // a storage key, filename, URL or user identifier.
      AppLogger.instance.event(
        LogEvents.syncAttachmentDownloadDegraded,
        fields: {
          'stage': LogValue.token('path_validation'),
          'errorCode': LogValue.errorCode(failure.errorCode),
          'validatorVersion': LogValue.count(
            AttachmentBlobPath.validatorVersion,
          ),
          'segmentCount': LogValue.count(storagePath.split('/').length),
          'generationPath': LogValue.flag(
            storagePath.split('/').contains('.sync-generation'),
          ),
          'ownerMatches': LogValue.flag(storagePath.startsWith('$owner/')),
        },
        error: failure,
        releaseVisible: true,
      );
      throw failure;
    }
    return expectedFormat;
  }

  Future<Uint8List> _decryptAttachmentBlob(
    Uint8List encryptedBlob, {
    required String storagePath,
    required SyncCiphertextContext context,
    bool allowLegacyFormat = false,
  }) async {
    const nonceLength = 12;
    if (encryptedBlob.length < nonceLength) {
      throw const AttachmentDownloadFailure(
        AppErrorCode.attachmentBlobTruncated,
        stage: 'decrypt',
      );
    }
    final expectedFormat = _attachmentBlobFormat(
      storagePath,
      context.ownerUserId,
    );
    final authorizedFormat = _encryption.authorizedWriteFormat;
    final formatIsAuthorized = allowLegacyFormat
        ? expectedFormat < authorizedFormat
        : expectedFormat == authorizedFormat;
    if (!formatIsAuthorized) {
      throw const _AttachmentCiphertextPolicyException(
        'Attachment ciphertext format is not authorized',
      );
    }
    final encryptedContent = String.fromCharCodes(
      encryptedBlob.sublist(nonceLength),
    );
    final actualFormat = encryptedContent.startsWith('v3:')
        ? 3
        : encryptedContent.startsWith('v2:')
        ? 2
        : 1;
    if (actualFormat != expectedFormat) {
      throw const _AttachmentCiphertextPolicyException(
        'Attachment ciphertext format does not match its storage path',
      );
    }
    return _encryption.decryptAttachmentData(
      EncryptedSyncData(
        encryptedContent: encryptedContent,
        nonce: base64Encode(encryptedBlob.sublist(0, nonceLength)),
      ),
      context: context,
    );
  }

  SyncCiphertextContext _attachmentContext({
    required String userId,
    required String syncId,
    required int revision,
    required String domain,
  }) {
    return SyncCiphertextContext(
      ownerUserId: userId,
      recordType: 'sync_attachments.$domain',
      recordId: syncId,
      revision: revision,
    );
  }

  AttachmentDownloadFailure _downloadStageFailure(Object error, String stage) {
    // Unlocking restores key material without changing the remote envelope.
    // A key lost across the network await must not permanently quarantine it.
    if (stage == 'decrypt' && !_encryption.isInitialized) {
      return AttachmentDownloadFailure(
        AppErrorCode.syncEncryptionFailureUnclassified,
        stage: stage,
        retriable: true,
        cause: error,
      );
    }
    return AttachmentDownloadFailure.at(error, stage);
  }

  Future<Attachment?> _adoptLegacyDownload(
    int messageId,
    String localPath,
    String syncId,
  ) async {
    final owner = _ownedUserId();
    return _db.transaction(() async {
      final rows =
          await (_db.select(_db.attachments)
                ..where(
                  (t) =>
                      t.messageId.equals(messageId) &
                      t.filePath.equals(localPath) &
                      t.syncId.isNull(),
                )
                ..orderBy([(t) => OrderingTerm.asc(t.id)]))
              .get();
      if (rows.isEmpty) return null;
      final winner = rows.first;
      _verifyOwner(owner);
      await (_db.update(_db.attachments)..where((t) => t.id.equals(winner.id)))
          .write(AttachmentsCompanion(syncId: Value(syncId)));
      if (rows.length > 1) {
        final redundantIds = rows.skip(1).map((row) => row.id).toList();
        _verifyOwner(owner);
        // Workspace files can retain a reference to any historical row.
        // Move those links before removing the duplicate attachment records.
        await (_db.update(_db.workspaceFiles)
              ..where((t) => t.attachmentId.isIn(redundantIds)))
            .write(WorkspaceFilesCompanion(attachmentId: Value(winner.id)));
        _verifyOwner(owner);
        await (_db.delete(
          _db.attachments,
        )..where((t) => t.id.isIn(redundantIds))).go();
      }
      _verifyOwner(owner);
      return winner;
    });
  }

  Future<bool> _admitAttachmentParent(
    int messageId,
    String messageSyncId, {
    String? runId,
  }) async {
    // A deferred read transaction alone does not exclude a concurrent deleter.
    AttachmentSyncOperation.requireCurrent();
    await _db.customUpdate(
      'UPDATE messages SET id = id WHERE id = ?',
      variables: [Variable(messageId)],
      updates: {},
    );
    final parent =
        await (_db.select(_db.messages)..where(
              (t) =>
                  t.id.equals(messageId) &
                  t.syncId.equals(messageSyncId) &
                  t.isDeleted.equals(false),
            ))
            .getSingleOrNull();
    AttachmentSyncOperation.requireCurrent();
    if (parent != null) return true;
    AppLogger.instance.event(
      LogEvents.syncAttachmentParentLookupTrace,
      fields: {
        'step': LogValue.token('download_parent_retired'),
        'parentRef': LogValue.ref(LogRef.rowId(messageId)),
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
      },
      releaseVisible: true,
    );
    return false;
  }

  /// Create a DB record for an attachment that already exists on disk
  /// Used to migrate from buggy previous sync that didn't create DB records
  /// Returns true if the record was created, false if skipped (parent missing)
  Future<bool> _createAttachmentRecordOnly(
    Map<String, dynamic> remote,
    String localFilePath, {
    String? runId,
  }) async {
    var stage = 'db';
    try {
      final ownerId = _ownedUserId();
      final syncId = remote['sync_id'] as String;
      final revision = remote['revision'] as int? ?? 1;
      final metadataNonce = remote['nonce'] as String;
      final encryptedMetadata = remote['encrypted_metadata'] as String;
      final messageSyncId = remote['message_sync_id'] as String?;

      if (messageSyncId == null) {
        throw Exception('No message_sync_id for attachment');
      }

      // Find the local message
      final localMessage =
          await (_db.select(_db.messages)
                ..where((t) => t.syncId.equals(messageSyncId))
                ..where((t) => t.isDeleted.equals(false)))
              .getSingleOrNull();

      if (localMessage == null) {
        // Check if cloud message is also deleted/missing - if so, clean up orphan
        final cloudMessageActive = await _isCloudMessageActive(
          messageSyncId,
          runId: runId,
        );
        if (!cloudMessageActive) {
          final storagePath = remote['storage_path'] as String?;
          await _markAttachmentDeleted(
            syncId,
            storagePath,
            remote['revision'] as int,
            runId: runId,
          );
          return false; // Orphan cleaned up, not a real download
        }
        // Cloud message exists but local doesn't - may sync later
        AppLogger.instance.event(
          LogEvents.syncAttachmentParentLookupTrace,
          fields: {
            'step': LogValue.token('record_parent_missing'),
            'syncRef': LogValue.ref(LogRef.uuid(syncId)),
            'parentRef': LogValue.ref(LogRef.uuid(messageSyncId)),
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
          },
        );
        return false; // Skipped - parent not yet synced
      }

      stage = 'decrypt';
      // Decrypt metadata to get attachment details
      final metadata = await _decryptRemoteAttachmentMetadata(
        remote,
        syncId: syncId,
        revision: revision,
        encryptedMetadata: encryptedMetadata,
        metadataNonce: metadataNonce,
      );
      stage = 'verify';
      final expectedSize = _expectedPlaintextSize(remote, metadata);
      final file = File(localFilePath);
      final fileSize = await file.exists() ? await file.length() : -1;
      if (expectedSize == null || fileSize != expectedSize) {
        if (await file.exists()) {
          _verifyOwner(ownerId);
          file.deleteSync();
        }
        throw StateError('Existing attachment file is incomplete');
      }

      final fileName = metadata['file_name'] as String? ?? 'attachment';
      final typeStr = metadata['type'] as String? ?? 'image';
      final attachmentType = AttachmentType.values.firstWhere(
        (t) => t.name == typeStr,
        orElse: () => AttachmentType.image,
      );

      stage = 'db';
      return await _db.transaction(() async {
        _verifyOwner(ownerId);
        if (!await _admitAttachmentParent(
          localMessage.id,
          messageSyncId,
          runId: runId,
        )) {
          return false;
        }
        // Check if a record already exists for this syncId
        final existingBySyncId = await (_db.select(
          _db.attachments,
        )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();

        if (existingBySyncId != null) {
          _verifyOwner(ownerId);
          await (_db.update(
            _db.attachments,
          )..where((t) => t.id.equals(existingBySyncId.id))).write(
            AttachmentsCompanion(
              filePath: Value(localFilePath),
              fileName: Value(fileName),
              type: Value(attachmentType),
              fileSize: Value(fileSize),
              mimeType: Value(metadata['mime_type'] as String?),
              thumbnailPath: const Value(null),
            ),
          );

          _verifyOwner(ownerId);
          AppLogger.instance.event(
            LogEvents.syncAttachmentCycleTrace,
            fields: {
              'step': LogValue.token('record_exists'),
              'syncRef': LogValue.ref(LogRef.uuid(syncId)),
              'runRef': LogValue.ref(SyncLog.runRef(runId)),
            },
          );
          return true; // Already exists, counts as processed
        }

        final existingByPath = await _adoptLegacyDownload(
          localMessage.id,
          localFilePath,
          syncId,
        );

        if (existingByPath != null) {
          _verifyOwner(ownerId);
          AppLogger.instance.event(
            LogEvents.syncAttachmentCycleTrace,
            fields: {
              'step': LogValue.token('record_updated'),
              'entityRef': LogValue.ref(LogRef.rowId(existingByPath.id)),
              'syncRef': LogValue.ref(LogRef.uuid(syncId)),
              'parentRef': LogValue.ref(LogRef.rowId(localMessage.id)),
              'runRef': LogValue.ref(SyncLog.runRef(runId)),
            },
          );
          return true; // Updated existing record
        }

        // Create new record with syncId
        _verifyOwner(ownerId);
        await _db
            .into(_db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: localMessage.id,
                filePath: localFilePath,
                fileName: fileName,
                type: attachmentType,
                fileSize: expectedSize,
                mimeType: Value(metadata['mime_type'] as String?),
                syncId: Value(syncId),
              ),
            );

        _verifyOwner(ownerId);
        AppLogger.instance.event(
          LogEvents.syncAttachmentCycleTrace,
          fields: {
            'step': LogValue.token('record_created'),
            'syncRef': LogValue.ref(LogRef.uuid(syncId)),
            'parentRef': LogValue.ref(LogRef.rowId(localMessage.id)),
            'byteCount': LogValue.count(fileSize),
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
          },
        );

        return true; // Successfully created record
      });
    } catch (error) {
      AttachmentSyncOperation.requireCurrent();
      if (error is SyncOwnershipException) rethrow;
      throw _downloadStageFailure(error, stage);
    }
  }

  /// Download a single attachment
  /// Returns true if downloaded, false if skipped (parent missing)
  Future<bool> _downloadAttachment(
    Map<String, dynamic> remote, {
    String? runId,
  }) async {
    var stage = 'db';
    try {
      final ownerId = _ownedUserId();
      final syncId = remote['sync_id'] as String;
      final revision = remote['revision'] as int? ?? 1;
      final storagePath = remote['storage_path'] as String?;
      final metadataNonce = remote['nonce'] as String;
      final encryptedMetadata = remote['encrypted_metadata'] as String;
      final messageSyncId = remote['message_sync_id'] as String?;

      if (storagePath == null) {
        throw Exception('No storage path for attachment');
      }

      // Find the local message this attachment belongs to
      if (messageSyncId == null) {
        throw Exception('No message_sync_id for attachment');
      }

      final localMessage =
          await (_db.select(_db.messages)
                ..where((t) => t.syncId.equals(messageSyncId))
                ..where((t) => t.isDeleted.equals(false)))
              .getSingleOrNull();

      if (localMessage == null) {
        // Check if cloud message is also deleted/missing - if so, clean up orphan
        final cloudMessageActive = await _isCloudMessageActive(
          messageSyncId,
          runId: runId,
        );
        if (!cloudMessageActive) {
          await _markAttachmentDeleted(
            syncId,
            storagePath,
            remote['revision'] as int,
            runId: runId,
          );
          return false; // Orphan cleaned up, not a real download
        }
        // Cloud message exists but local doesn't - may sync later
        AppLogger.instance.event(
          LogEvents.syncAttachmentParentLookupTrace,
          fields: {
            'step': LogValue.token('download_parent_missing'),
            'syncRef': LogValue.ref(LogRef.uuid(syncId)),
            'parentRef': LogValue.ref(LogRef.uuid(messageSyncId)),
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
          },
        );
        return false; // Skipped - parent not yet synced
      }

      stage = 'decrypt';
      // Decrypt metadata
      final metadata = await _decryptRemoteAttachmentMetadata(
        remote,
        syncId: syncId,
        revision: revision,
        encryptedMetadata: encryptedMetadata,
        metadataNonce: metadataNonce,
      );
      stage = 'verify';
      final expectedSize = _expectedPlaintextSize(remote, metadata);
      if (expectedSize == null) {
        throw const AttachmentDownloadFailure(
          AppErrorCode.attachmentMetadataInvalid,
          stage: 'verify',
        );
      }

      stage = 'download';
      // Download encrypted file from remote blob storage.
      final encryptedData = await _downloadBlob(
        storagePath,
        runId: runId,
        expectedSize: expectedSize,
      );

      stage = 'decrypt';
      final decrypted = await _decryptAttachmentBlob(
        encryptedData,
        storagePath: storagePath,
        context: _attachmentContext(
          userId: ownerId,
          syncId: syncId,
          revision: revision,
          domain: 'blob',
        ),
      );
      stage = 'verify';
      if (decrypted.length != expectedSize) {
        throw const AttachmentDownloadFailure(
          AppErrorCode.attachmentSizeMismatch,
          stage: 'verify',
        );
      }

      stage = 'write';
      // Save to local storage
      final attachmentsDir = await AppDirectories.getAttachmentsDirectory(
        identity: _db.localDataIdentity,
      );
      _verifyOwner(ownerId);

      final fileName = metadata['file_name'] as String? ?? 'attachment';
      final localPath = AttachmentStoragePath.forAttachment(
        attachmentsDir.path,
        attachmentId: syncId,
        fileName: fileName,
      );
      final storageId = AttachmentStoragePath.safeFileName(
        '',
        attachmentId: syncId,
      );
      final temporaryFile = File(
        AttachmentStoragePath.withinDirectory(
          attachmentsDir.path,
          '.$storageId-${_uuid.v4()}.part',
        ),
      );
      AttachmentPartFileManager.registerActive(temporaryFile.path);
      try {
        _verifyOwner(ownerId);
        await temporaryFile.writeAsBytes(decrypted, flush: true);
        if (await temporaryFile.length() != expectedSize) {
          throw StateError('Temporary attachment write was incomplete');
        }
        return await _db.transaction(() async {
          _verifyOwner(ownerId);
          if (!await _admitAttachmentParent(
            localMessage.id,
            messageSyncId,
            runId: runId,
          )) {
            return false;
          }
          void publish() {
            // Complete the final rename on the same frame as the authority
            // check. If a staged row loses authority, the transaction rolls
            // back and only this operation's unique part is removed.
            _verifyOwner(ownerId);
            temporaryFile.renameSync(localPath);
          }

          final typeStr = metadata['type'] as String? ?? 'image';
          final attachmentType = AttachmentType.values.firstWhere(
            (t) => t.name == typeStr,
            orElse: () => AttachmentType.image,
          );

          stage = 'db';
          // Check if a record already exists for this syncId
          final existingBySyncId = await (_db.select(
            _db.attachments,
          )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();

          if (existingBySyncId != null) {
            _verifyOwner(ownerId);
            await (_db.update(
              _db.attachments,
            )..where((t) => t.id.equals(existingBySyncId.id))).write(
              AttachmentsCompanion(
                filePath: Value(localPath),
                fileName: Value(fileName),
                type: Value(attachmentType),
                fileSize: Value(decrypted.length),
                mimeType: Value(metadata['mime_type'] as String?),
                thumbnailPath: const Value(null),
              ),
            );
            publish();
            AppLogger.instance.event(
              LogEvents.syncAttachmentCycleTrace,
              fields: {
                'step': LogValue.token('download_record_repaired'),
                'syncRef': LogValue.ref(LogRef.uuid(syncId)),
                'runRef': LogValue.ref(SyncLog.runRef(runId)),
              },
            );
            return true;
          }

          final existingByPath = await _adoptLegacyDownload(
            localMessage.id,
            localPath,
            syncId,
          );

          if (existingByPath != null) {
            publish();
            AppLogger.instance.event(
              LogEvents.syncAttachmentCycleTrace,
              fields: {
                'step': LogValue.token('download_record_updated'),
                'entityRef': LogValue.ref(LogRef.rowId(existingByPath.id)),
                'syncRef': LogValue.ref(LogRef.uuid(syncId)),
                'parentRef': LogValue.ref(LogRef.rowId(localMessage.id)),
                'runRef': LogValue.ref(SyncLog.runRef(runId)),
              },
            );
            return true; // Updated existing record
          }

          // Create local DB record with syncId so UI can find and display the attachment
          _verifyOwner(ownerId);
          await _db
              .into(_db.attachments)
              .insert(
                AttachmentsCompanion.insert(
                  messageId: localMessage.id,
                  filePath: localPath,
                  fileName: fileName,
                  type: attachmentType,
                  fileSize: expectedSize,
                  syncId: Value(syncId),
                  mimeType: Value(metadata['mime_type'] as String?),
                ),
              );

          publish();
          AppLogger.instance.event(
            LogEvents.syncAttachmentCycleTrace,
            fields: {
              'step': LogValue.token('downloaded_item'),
              'syncRef': LogValue.ref(LogRef.uuid(syncId)),
              'parentRef': LogValue.ref(LogRef.rowId(localMessage.id)),
              'byteCount': LogValue.count(decrypted.length),
              'runRef': LogValue.ref(SyncLog.runRef(runId)),
            },
          );

          return true; // Successfully downloaded and created record
        });
      } finally {
        try {
          if (await temporaryFile.exists()) {
            // This random part path belongs solely to this writer.
            await temporaryFile.delete();
          }
        } finally {
          AttachmentPartFileManager.unregisterActive(temporaryFile.path);
        }
      }
    } catch (error) {
      AttachmentSyncOperation.requireCurrent();
      if (error is SyncOwnershipException) rethrow;
      throw _downloadStageFailure(error, stage);
    }
  }

  /// Download attachment with parent check, returning missing parent sync ID
  /// Used by the retry logic to collect missing parent message sync IDs
  Future<({bool wasProcessed, String? missingParentSyncId})>
  _downloadAttachmentWithParentCheck(
    Map<String, dynamic> remote, {
    String? runId,
  }) async {
    final syncId = remote['sync_id'] as String;
    final storagePath = remote['storage_path'] as String?;
    final messageSyncId = remote['message_sync_id'] as String?;

    if (storagePath == null) {
      throw Exception('No storage path for attachment');
    }

    if (messageSyncId == null) {
      throw Exception('No message_sync_id for attachment');
    }

    final localMessage =
        await (_db.select(_db.messages)
              ..where((t) => t.syncId.equals(messageSyncId))
              ..where((t) => t.isDeleted.equals(false)))
            .getSingleOrNull();

    if (localMessage == null) {
      // Check if cloud message is also deleted/missing
      final cloudMessageActive = await _isCloudMessageActive(
        messageSyncId,
        runId: runId,
      );
      if (!cloudMessageActive) {
        await _markAttachmentDeleted(
          syncId,
          storagePath,
          remote['revision'] as int,
          runId: runId,
        );
        return _makeDownloadResult(false); // Orphan cleaned up
      }
      // Cloud message exists but local doesn't - return the missing parent ID
      AppLogger.instance.event(
        LogEvents.syncAttachmentParentLookupTrace,
        fields: {
          'step': LogValue.token('parent_check_missing'),
          'syncRef': LogValue.ref(LogRef.uuid(syncId)),
          'parentRef': LogValue.ref(LogRef.uuid(messageSyncId)),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
      );
      return _makeDownloadResult(false, messageSyncId);
    }

    // Parent exists - proceed with normal download
    final result = await _downloadAttachment(remote, runId: runId);
    return _makeDownloadResult(result);
  }

  /// Create attachment record with parent check, returning missing parent ID
  Future<({bool wasProcessed, String? missingParentSyncId})>
  _createAttachmentRecordOnlyWithParentCheck(
    Map<String, dynamic> remote,
    String localFilePath, {
    String? runId,
  }) async {
    final syncId = remote['sync_id'] as String;
    final messageSyncId = remote['message_sync_id'] as String?;

    if (messageSyncId == null) {
      throw Exception('No message_sync_id for attachment');
    }

    final localMessage =
        await (_db.select(_db.messages)
              ..where((t) => t.syncId.equals(messageSyncId))
              ..where((t) => t.isDeleted.equals(false)))
            .getSingleOrNull();

    if (localMessage == null) {
      // Check if cloud message is also deleted/missing
      final cloudMessageActive = await _isCloudMessageActive(
        messageSyncId,
        runId: runId,
      );
      if (!cloudMessageActive) {
        final storagePath = remote['storage_path'] as String?;
        await _markAttachmentDeleted(
          syncId,
          storagePath,
          remote['revision'] as int,
          runId: runId,
        );
        return _makeDownloadResult(false); // Orphan cleaned up
      }
      // Cloud message exists but local doesn't - return the missing parent ID
      AppLogger.instance.event(
        LogEvents.syncAttachmentParentLookupTrace,
        fields: {
          'step': LogValue.token('record_parent_check_missing'),
          'syncRef': LogValue.ref(LogRef.uuid(syncId)),
          'parentRef': LogValue.ref(LogRef.uuid(messageSyncId)),
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
        },
      );
      return _makeDownloadResult(false, messageSyncId);
    }

    // Parent exists - proceed with normal record creation
    final result = await _createAttachmentRecordOnly(
      remote,
      localFilePath,
      runId: runId,
    );
    return _makeDownloadResult(result);
  }

  Future<Map<String, dynamic>> _decryptRemoteAttachmentMetadata(
    Map<String, dynamic> remote, {
    String? syncId,
    int? revision,
    String? encryptedMetadata,
    String? metadataNonce,
  }) {
    final resolvedSyncId = syncId ?? remote['sync_id'] as String;
    final resolvedRevision = revision ?? remote['revision'] as int? ?? 1;
    return _encryption.decryptAttachmentMetadata(
      EncryptedSyncData(
        encryptedContent:
            encryptedMetadata ?? remote['encrypted_metadata'] as String,
        nonce: metadataNonce ?? remote['nonce'] as String,
      ),
      context: _attachmentContext(
        userId: _ownedUserId(),
        syncId: resolvedSyncId,
        revision: resolvedRevision,
        domain: 'metadata',
      ),
    );
  }

  int? _expectedPlaintextSize(
    Map<String, dynamic> remote,
    Map<String, dynamic> metadata,
  ) {
    final encryptedExpected = metadata['file_size'];
    if (encryptedExpected is int && encryptedExpected >= 0) {
      return encryptedExpected;
    }
    final rowExpected = remote['file_size'];
    return rowExpected is int && rowExpected >= 0 ? rowExpected : null;
  }

  Future<bool> _localFileMatchesEncryptedMetadata(
    Map<String, dynamic> remote,
    String localFilePath,
  ) async {
    final ownerId = _ownedUserId();
    final file = File(localFilePath);
    if (!await file.exists()) return false;
    final metadata = await _decryptRemoteAttachmentMetadata(remote);
    final expectedSize = _expectedPlaintextSize(remote, metadata);
    if (expectedSize != null && await file.length() == expectedSize) {
      return true;
    }
    _verifyOwner(ownerId);
    AttachmentSyncOperation.requireCurrent();
    file.deleteSync();
    return false;
  }

  Future<String> _findCompleteLocalFileName(
    Map<String, dynamic> remote,
    Set<String> existingFiles,
    Directory attachmentsDir,
  ) async {
    final syncId = remote['sync_id'] as String;
    final candidates = existingFiles
        .where((fileName) => fileName.startsWith('$syncId-'))
        .toList(growable: false);
    for (final fileName in candidates) {
      final localPath = AttachmentStoragePath.withinDirectory(
        attachmentsDir.path,
        fileName,
      );
      if (await _localFileMatchesEncryptedMetadata(remote, localPath)) {
        return fileName;
      }
      existingFiles.remove(fileName);
    }
    return '';
  }
}
