// SPDX-License-Identifier: MIT
part of 'backup_job_engine.dart';

extension BackupJobUpload on BackupJobEngine {
  String unknownUploadReconciliationPreferenceKey(
    LocalDataIdentity identity,
    CloudProviderType provider,
  ) => localDataPreferenceKey(
    identity,
    '${BackupJobEngine.unknownUploadReconciliationKeyPrefix}_${provider.name}',
  );

  Future<BackupUploadReconciliationRecord?> readUnknownUploadReconciliation(
    CloudProviderType provider,
  ) async {
    final store = await _restorePreferenceStore();
    final key = unknownUploadReconciliationPreferenceKey(
      _secureStorage.localDataIdentity,
      provider,
    );
    final encoded = store.get(key);
    if (encoded == null) return null;
    if (encoded is! String) {
      throw const FormatException(
        'Backup upload reconciliation record is not JSON',
      );
    }
    return BackupUploadReconciliationRecord.fromJson(
      jsonDecode(encoded) as Map<String, dynamic>,
    );
  }

  Future<void> _persistUnknownUploadReconciliation({
    required CloudProviderType provider,
    required String filePath,
    required int expectedSizeBytes,
    required DateTime attemptedAt,
    required String sourceSha256,
  }) async {
    final identity = _secureStorage.localDataIdentity;
    final record = BackupUploadReconciliationRecord(
      provider: provider,
      fileName: p.basename(filePath),
      expectedSizeBytes: expectedSizeBytes,
      attemptedAt: attemptedAt.toUtc(),
    );
    final store = await _restorePreferenceStore();
    final stored = await store.setString(
      unknownUploadReconciliationPreferenceKey(identity, provider),
      jsonEncode({...record.toJson(), 'sourceSha256': sourceSha256}),
    );
    if (!stored) {
      throw StateError('Backup upload reconciliation record was not persisted');
    }
  }

  Future<void> _clearUnknownUploadReconciliation(
    CloudProviderType provider,
  ) async {
    final store = await _restorePreferenceStore();
    final key = unknownUploadReconciliationPreferenceKey(
      _secureStorage.localDataIdentity,
      provider,
    );
    final removed = await store.remove(key);
    if (!removed && store.get(key) != null) {
      throw StateError('Backup upload reconciliation record was not cleared');
    }
  }

  Future<_UploadReconciliationPlan> _reconcileBeforeBackupCreation(
    List<CloudProvider> providers, {
    String? requestedFileName,
    int? requestedSizeBytes,
    String? requestedSha256,
  }) async {
    final providersToUpload = <CloudProvider>[];
    final adoptedRemoteFileIds = <CloudProviderType, String>{};
    DateTime? adoptedBackupContentCreatedAt;
    final resolvedProviders = <CloudProviderType>{};
    final failures = <BackupProviderFailure>[];

    for (final provider in providers) {
      BackupUploadReconciliationRecord? record;
      String? sourceSha256;
      try {
        record = await _capture.readUnknownUploadReconciliation(provider.type);
        if (record != null && requestedFileName != null) {
          final store = await _restorePreferenceStore();
          final encoded = store.get(
            unknownUploadReconciliationPreferenceKey(
              _secureStorage.localDataIdentity,
              provider.type,
            ),
          );
          final metadata =
              jsonDecode(encoded as String) as Map<String, dynamic>;
          sourceSha256 = metadata['sourceSha256'] as String?;
          if (sourceSha256 != null &&
              !RegExp(r'^[0-9a-f]{64}$').hasMatch(sourceSha256)) {
            throw const FormatException('Backup source identity is invalid');
          }
        }
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.backupUploadReconciliationBlocked,
          fields: {
            'provider': LogValue.name(provider.type),
            'errorCode': LogValue.errorCode(
              BackupErrorType.cloudUploadOutcomeUnknown.errorCode,
            ),
          },
          error: error,
          stackTrace: stackTrace,
        );
        failures.add((
          provider: provider.type,
          errorType: BackupErrorType.cloudUploadOutcomeUnknown,
          message: '${provider.displayName}: upload reconciliation is blocked',
        ));
        continue;
      }

      if (record == null) {
        providersToUpload.add(provider);
        continue;
      }
      if (record.provider != provider.type) {
        AppLogger.instance.event(
          LogEvents.backupUploadReconciliationBlocked,
          fields: {'provider': LogValue.name(provider.type)},
        );
        failures.add((
          provider: provider.type,
          errorType: BackupErrorType.cloudUploadOutcomeUnknown,
          message: '${provider.displayName}: upload reconciliation is blocked',
        ));
        continue;
      }

      final outcome = await _capture.reconcileUnknownUpload(
        provider: provider,
        fileName: record.fileName,
        expectedSizeBytes: record.expectedSizeBytes,
      );
      switch (outcome) {
        case BackupReconcileLanded(:final remoteFileId):
          // Composite retries can adopt the previous snapshot. A direct upload
          // must still publish the caller's requested file if it differs.
          if (requestedFileName != null &&
              (requestedFileName != record.fileName ||
                  requestedSizeBytes != record.expectedSizeBytes ||
                  sourceSha256 != null && requestedSha256 != sourceSha256)) {
            providersToUpload.add(provider);
            resolvedProviders.add(provider.type);
            continue;
          }
          if (requestedFileName != null && sourceSha256 == null) {
            // Old records identify a remote object, but cannot prove that a
            // same-name local file still contains the attempted bytes.
            const error = BackupException(
              'Backup upload reconciliation was inconclusive',
              BackupErrorType.cloudUploadOutcomeUnknown,
            );
            AppLogger.instance.event(
              LogEvents.backupUploadReconciliationBlocked,
              fields: {'reason': LogValue.token('source_identity_unavailable')},
              error: error,
            );
            failures.add((
              provider: provider.type,
              errorType: error.type,
              message: error.message,
            ));
            continue;
          }
          AppLogger.instance.event(
            LogEvents.backupUploadOk,
            fields: {
              'provider': LogValue.name(provider.type),
              'phase': LogValue.token('reconciled'),
              'byteCount': LogValue.count(record.expectedSizeBytes),
            },
          );
          adoptedRemoteFileIds[provider.type] = remoteFileId;
          if (adoptedBackupContentCreatedAt == null ||
              record.attemptedAt.isBefore(adoptedBackupContentCreatedAt)) {
            adoptedBackupContentCreatedAt = record.attemptedAt;
          }
          resolvedProviders.add(provider.type);
        case BackupReconcileConfirmedAbsent():
          providersToUpload.add(provider);
          resolvedProviders.add(provider.type);
        case BackupReconcileInconclusive():
          AppLogger.instance.event(
            LogEvents.backupUploadReconciliationBlocked,
            fields: {'provider': LogValue.name(provider.type)},
          );
          failures.add((
            provider: provider.type,
            errorType: BackupErrorType.cloudUploadOutcomeUnknown,
            message:
                '${provider.displayName}: upload reconciliation was inconclusive',
          ));
      }
    }

    if (failures.isNotEmpty) {
      return _UploadReconciliationPlan.blocked(
        adoptedRemoteFileIds: adoptedRemoteFileIds,
        adoptedBackupContentCreatedAt: adoptedBackupContentCreatedAt,
        failures: failures,
      );
    }

    for (final providerType in resolvedProviders) {
      try {
        await _clearUnknownUploadReconciliation(providerType);
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.backupUploadReconciliationBlocked,
          fields: {'provider': LogValue.name(providerType)},
          error: error,
          stackTrace: stackTrace,
        );
        final provider = providers.firstWhere(
          (candidate) => candidate.type == providerType,
        );
        failures.add((
          provider: providerType,
          errorType: BackupErrorType.cloudUploadOutcomeUnknown,
          message: '${provider.displayName}: upload reconciliation is blocked',
        ));
      }
    }
    if (failures.isNotEmpty) {
      return _UploadReconciliationPlan.blocked(
        adoptedRemoteFileIds: adoptedRemoteFileIds,
        adoptedBackupContentCreatedAt: adoptedBackupContentCreatedAt,
        failures: failures,
      );
    }
    return _UploadReconciliationPlan.ready(
      providersToUpload: providersToUpload,
      adoptedRemoteFileIds: adoptedRemoteFileIds,
      adoptedBackupContentCreatedAt: adoptedBackupContentCreatedAt,
    );
  }

  /// Upload a backup to a cloud provider.
  ///
  /// On success, the local file at [filePath] is deleted when
  /// [deleteLocalAfterUpload] is true. The remote copy is authoritative for
  /// remote-only backups. Cleanup failure is warning-only because the upload
  /// itself already succeeded.
  Future<BackupResult> uploadBackup({
    required String filePath,
    required CloudProvider provider,
    BackupProgressCallback? onProgress,
    bool deleteLocalAfterUpload = true,
    BackupCancellationToken? cancellationToken,
  }) async {
    final uploadStopwatch = Stopwatch()..start();
    var uploadDispatched = false;
    int? attemptedFileSize;
    String? attemptedSha256;
    DateTime? attemptedAt;

    try {
      _throwIfBackupCancelled(cancellationToken);
      final file = File(filePath);
      if (!await file.exists()) {
        AppLogger.instance.event(
          LogEvents.backupUploadBlocked,
          fields: {'reason': LogValue.token('file_missing')},
          error: Exception('Backup file not found: $filePath'),
          localErrorDetail: true,
        );
        return BackupResult.failure(
          'Backup file not found',
          BackupErrorType.fileAccessDenied,
        );
      }
      _throwIfBackupCancelled(cancellationToken);

      final source = await BackupBlob.inspect(
        file,
        check: () => _throwIfBackupCancelled(cancellationToken),
      );
      final fileSize = source.length;
      attemptedSha256 = source.digest;
      _throwIfBackupCancelled(cancellationToken);
      attemptedFileSize = fileSize;
      final fileName = p.basename(filePath);
      final reconciliation = await _reconcileBeforeBackupCreation(
        [provider],
        requestedFileName: fileName,
        requestedSizeBytes: fileSize,
        requestedSha256: source.digest,
      );
      _throwIfBackupCancelled(cancellationToken);
      if (reconciliation.isBlocked) {
        return BackupResult.failure(
          'Backup upload reconciliation was inconclusive',
          BackupErrorType.cloudUploadOutcomeUnknown,
          filePath: filePath,
          remoteFileIds: reconciliation.adoptedRemoteFileIds,
          perProviderFailures: reconciliation.failures,
        );
      }
      if (reconciliation.providersToUpload.isEmpty) {
        final remoteFileId =
            reconciliation.adoptedRemoteFileIds[provider.type]!;
        return BackupResult.success(
          filePath: filePath,
          cloudFileId: remoteFileId,
          remoteFileIds: reconciliation.adoptedRemoteFileIds,
          backupContentCreatedAt: reconciliation.adoptedBackupContentCreatedAt,
        );
      }

      AppLogger.instance.event(
        LogEvents.backupUploadProgress,
        fields: {
          'phase': LogValue.token('started'),
          'provider': LogValue.name(provider.type),
          'byteCount': LogValue.count(fileSize),
        },
      );

      onProgress?.call(
        const BackupProgress(stage: BackupStage.uploading, progress: 0.0),
      );

      // Stream from disk to avoid loading entire file into memory
      // (large backups with attachments can exceed 200MB)
      attemptedAt = DateTime.now().toUtc();
      if (!(cancellationToken?.markUploadDispatched() ?? true)) {
        _throwIfBackupCancelled(cancellationToken);
      }
      final CancellableBackupUploadProvider? cancellableProvider =
          provider is CancellableBackupUploadProvider
          ? provider as CancellableBackupUploadProvider
          : null;
      uploadDispatched = true;
      final uploadFuture = Future<String>.sync(
        () => cancellableProvider != null && cancellationToken != null
            ? cancellableProvider.uploadBackupFileCancellable(
                fileName: fileName,
                file: file,
                cancellationToken: cancellationToken,
                onProgress: (uploaded, total) {
                  onProgress?.call(
                    BackupProgress(
                      stage: BackupStage.uploading,
                      progress: total > 0 ? uploaded / total : 0,
                    ),
                  );
                },
              )
            : provider.uploadBackupFile(
                fileName: fileName,
                file: file,
                onProgress: (uploaded, total) {
                  onProgress?.call(
                    BackupProgress(
                      stage: BackupStage.uploading,
                      progress: total > 0 ? uploaded / total : 0,
                    ),
                  );
                },
              ),
      );
      // Cancellation cannot revoke a non-cancellable provider's publication.
      // Join its actual future before releasing the facade's account lock;
      // an empty listing before this boundary cannot establish safe absence.
      final cloudFileId = await uploadFuture;
      if (cancellationToken?.isCancellationRequested ?? false) {
        throw const BackupException(
          'Backup upload cancellation outcome is unknown',
          BackupErrorType.cloudUploadOutcomeUnknown,
        );
      }

      onProgress?.call(
        const BackupProgress(stage: BackupStage.complete, progress: 1.0),
      );

      uploadStopwatch.stop();
      AppLogger.instance.event(
        LogEvents.backupUploadOk,
        fields: {
          'provider': LogValue.name(provider.type),
          'byteCount': LogValue.count(fileSize),
          'elapsedMs': LogValue.elapsed(uploadStopwatch.elapsed),
        },
      );

      final resultFilePath = deleteLocalAfterUpload
          ? await _deleteLocalBackupAfterUpload(file, fileName)
          : filePath;

      return BackupResult.success(
        filePath: resultFilePath,
        cloudFileId: cloudFileId,
        remoteFileIds: {provider.type: cloudFileId},
      );
    } catch (e, stackTrace) {
      uploadStopwatch.stop();
      AppLogger.instance.event(
        e is BackupException &&
                e.type == BackupErrorType.cloudUploadOutcomeUnknown
            ? LogEvents.backupUploadOutcomeUnknownDegraded
            : e is BackupException && e.type == BackupErrorType.cancelled
            ? LogEvents.backupUploadCancelled
            : uploadDispatched
            ? LogEvents.backupUploadOutcomeUnknownDegraded
            : LogEvents.backupUploadFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      onProgress?.call(
        const BackupProgress(stage: BackupStage.failed, progress: 0.0),
      );

      if (e is BackupException) {
        if (e.type == BackupErrorType.cloudUploadOutcomeUnknown &&
            uploadDispatched &&
            attemptedFileSize != null &&
            attemptedSha256 != null) {
          await _recordUnknownUploadWithoutMaskingFailure(
            provider: provider.type,
            filePath: filePath,
            expectedSizeBytes: attemptedFileSize,
            sourceSha256: attemptedSha256,
            attemptedAt: attemptedAt ?? DateTime.now().toUtc(),
          );
        }
        return BackupResult.failure(e.message, e.type, filePath: filePath);
      }
      if (uploadDispatched &&
          attemptedFileSize != null &&
          attemptedSha256 != null) {
        await _recordUnknownUploadWithoutMaskingFailure(
          provider: provider.type,
          filePath: filePath,
          expectedSizeBytes: attemptedFileSize,
          sourceSha256: attemptedSha256,
          attemptedAt: attemptedAt ?? DateTime.now().toUtc(),
        );
      }
      return BackupResult.failure(
        e.toString(),
        uploadDispatched
            ? BackupErrorType.cloudUploadOutcomeUnknown
            : BackupErrorType.cloudUploadFailed,
        filePath: filePath,
      );
    }
  }

  Future<void> _recordUnknownUploadWithoutMaskingFailure({
    required CloudProviderType provider,
    required String filePath,
    required int expectedSizeBytes,
    required DateTime attemptedAt,
    required String sourceSha256,
  }) async {
    try {
      await _persistUnknownUploadReconciliation(
        provider: provider,
        filePath: filePath,
        expectedSizeBytes: expectedSizeBytes,
        attemptedAt: attemptedAt,
        sourceSha256: sourceSha256,
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupUploadReconciliationBlocked,
        fields: {'provider': LogValue.name(provider)},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Relists [provider] to classify an upload whose outcome was unknown.
  ///
  /// This method is read-only: it never uploads, deletes, adopts, or runs
  /// retention. A same-name entry with the wrong size remains inconclusive.
  Future<BackupReconcileOutcome> reconcileUnknownUpload({
    required CloudProvider provider,
    required String fileName,
    required int expectedSizeBytes,
  }) async {
    if (expectedSizeBytes < 0) {
      return const BackupReconcileOutcome.inconclusive(
        'Expected size is invalid',
      );
    }

    late final List<CloudBackupInfo> backups;
    try {
      backups = await provider.listBackups();
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.backupUploadReconciliationDegraded,
        error: error,
      );
      return BackupReconcileOutcome.inconclusive(
        'Provider listing failed (${error.runtimeType})',
      );
    }

    final exactNameMatches = backups
        .where((backup) => backup.fileName == fileName)
        .toList(growable: false);
    if (exactNameMatches.isEmpty) {
      return const BackupReconcileOutcome.confirmedAbsent();
    }

    final exactSizeMatches = exactNameMatches
        .where((backup) => backup.fileSize == expectedSizeBytes)
        .toList(growable: false);
    if (exactSizeMatches.length == 1) {
      return BackupReconcileOutcome.landed(exactSizeMatches.single.id);
    }
    if (exactSizeMatches.length > 1) {
      return const BackupReconcileOutcome.inconclusive(
        'Multiple matching remote backups were found',
      );
    }
    return const BackupReconcileOutcome.inconclusive(
      'Remote backup size did not match the attempted upload',
    );
  }

  /// Create and upload a backup in one operation.
  ///
  /// If [securityKey] is null or empty, creates an unencrypted backup.
  /// [customPath] allows specifying a custom backup directory (desktop only).
  /// When [keepLocal] is false, the temporary local backup is deleted after a
  /// successful remote upload.
  Future<BackupResult> createAndUploadBackup({
    String? securityKey,
    BackupEncryptionKeyMaterial? keyMaterial,
    required CloudProvider provider,
    BackupOptions options = BackupOptions.all,
    BackupProgressCallback? onProgress,
    String? customPath,
    bool keepLocal = false,
    BackupCancellationToken? cancellationToken,
  }) async {
    if (cancellationToken?.isCancellationRequested ?? false) {
      return _cancelledBackupResult();
    }
    final reconciliation = await _reconcileBeforeBackupCreation([provider]);
    if (cancellationToken?.isCancellationRequested ?? false) {
      return _cancelledBackupResult();
    }
    if (reconciliation.isBlocked) {
      return BackupResult.failure(
        'Backup upload reconciliation was inconclusive',
        BackupErrorType.cloudUploadOutcomeUnknown,
        remoteFileIds: reconciliation.adoptedRemoteFileIds,
        perProviderFailures: reconciliation.failures,
      );
    }
    if (reconciliation.providersToUpload.isEmpty &&
        !keepLocal &&
        customPath == null) {
      final remoteFileId = reconciliation.adoptedRemoteFileIds[provider.type]!;
      return BackupResult.success(
        cloudFileId: remoteFileId,
        remoteFileIds: reconciliation.adoptedRemoteFileIds,
        backupContentCreatedAt: reconciliation.adoptedBackupContentCreatedAt,
      );
    }

    final operation = _beginOperation();
    try {
      final createResult = await _capture.createBackup(
        securityKey: securityKey,
        keyMaterial: keyMaterial,
        options: options,
        customPath: customPath,
        cancellationToken: cancellationToken,
        onProgress: (progress) {
          onProgress?.call(
            BackupProgress(
              stage: progress.stage,
              progress: progress.progress * 0.7,
              currentItem: progress.currentItem,
              processedItems: progress.processedItems,
              totalItems: progress.totalItems,
            ),
          );
        },
      );
      final creationIdentityFailure = _backupIdentityFailure(
        operation,
        filePath: createResult.filePath,
        manifest: createResult.manifest,
      );
      if (creationIdentityFailure != null) return creationIdentityFailure;

      if (!createResult.success || createResult.filePath == null) {
        return _withAdoptedRemoteEvidence(createResult, reconciliation);
      }

      if (reconciliation.providersToUpload.isEmpty) {
        return BackupResult.success(
          filePath: createResult.filePath,
          manifest: createResult.manifest,
          skippedAttachmentIntegrity: createResult.skippedAttachmentIntegrity,
          cloudFileId: reconciliation.adoptedRemoteFileIds[provider.type],
          remoteFileIds: reconciliation.adoptedRemoteFileIds,
          backupContentCreatedAt: reconciliation.adoptedBackupContentCreatedAt,
        );
      }

      final uploadResult = await _capture.uploadBackup(
        filePath: createResult.filePath!,
        provider: provider,
        deleteLocalAfterUpload: !keepLocal,
        cancellationToken: cancellationToken,
        onProgress: (progress) {
          onProgress?.call(
            BackupProgress(
              stage: progress.stage,
              progress: 0.7 + (progress.progress * 0.3),
              currentItem: progress.currentItem,
            ),
          );
        },
      );
      final uploadIdentityFailure = _backupIdentityFailure(
        operation,
        filePath: uploadResult.filePath,
        manifest: createResult.manifest,
      );
      if (uploadIdentityFailure != null) return uploadIdentityFailure;

      if (!uploadResult.success) {
        return uploadResult;
      }

      return BackupResult.success(
        filePath: keepLocal ? createResult.filePath : uploadResult.filePath,
        cloudFileId: uploadResult.cloudFileId,
        remoteFileIds: uploadResult.remoteFileIds,
        manifest: createResult.manifest,
        skippedAttachmentIntegrity: createResult.skippedAttachmentIntegrity,
      );
    } finally {
      operation.releaseLease();
    }
  }

  /// Create one backup file, then upload it to every requested remote provider.
  Future<BackupResult> createAndUploadBackupToProviders({
    String? securityKey,
    BackupEncryptionKeyMaterial? keyMaterial,
    required List<CloudProvider> providers,
    BackupOptions options = BackupOptions.all,
    BackupProgressCallback? onProgress,
    String? customPath,
    bool keepLocal = false,
    BackupCancellationToken? cancellationToken,
  }) async {
    if (providers.isEmpty) {
      return _capture.createBackup(
        securityKey: securityKey,
        keyMaterial: keyMaterial,
        options: options,
        onProgress: onProgress,
        customPath: customPath,
        cancellationToken: cancellationToken,
      );
    }

    if (cancellationToken?.isCancellationRequested ?? false) {
      return _cancelledBackupResult();
    }
    final reconciliation = await _reconcileBeforeBackupCreation(providers);
    if (cancellationToken?.isCancellationRequested ?? false) {
      return _cancelledBackupResult();
    }
    if (reconciliation.isBlocked) {
      return BackupResult.failure(
        'Backup upload reconciliation was inconclusive',
        BackupErrorType.cloudUploadOutcomeUnknown,
        remoteFileIds: reconciliation.adoptedRemoteFileIds,
        perProviderFailures: reconciliation.failures,
      );
    }
    if (reconciliation.providersToUpload.isEmpty &&
        !keepLocal &&
        customPath == null) {
      return BackupResult.success(
        cloudFileId: reconciliation.adoptedRemoteFileIds.isEmpty
            ? null
            : reconciliation.adoptedRemoteFileIds.values.first,
        remoteFileIds: reconciliation.adoptedRemoteFileIds,
        backupContentCreatedAt: reconciliation.adoptedBackupContentCreatedAt,
      );
    }

    final operation = _beginOperation();
    try {
      final createResult = await _capture.createBackup(
        securityKey: securityKey,
        keyMaterial: keyMaterial,
        options: options,
        customPath: customPath,
        cancellationToken: cancellationToken,
        onProgress: (progress) {
          onProgress?.call(
            BackupProgress(
              stage: progress.stage,
              progress: progress.progress * 0.65,
              currentItem: progress.currentItem,
              processedItems: progress.processedItems,
              totalItems: progress.totalItems,
            ),
          );
        },
      );

      if (!createResult.success || createResult.filePath == null) {
        return _withAdoptedRemoteEvidence(createResult, reconciliation);
      }
      final creationIdentityFailure = _backupIdentityFailure(
        operation,
        filePath: createResult.filePath,
        manifest: createResult.manifest,
      );
      if (creationIdentityFailure != null) return creationIdentityFailure;

      final remoteFileIds = <CloudProviderType, String>{
        ...reconciliation.adoptedRemoteFileIds,
      };
      final failures = <BackupProviderFailure>[];

      final providersToUpload = reconciliation.providersToUpload;
      for (var i = 0; i < providersToUpload.length; i++) {
        final provider = providersToUpload[i];
        final uploadResult = await _capture.uploadBackup(
          filePath: createResult.filePath!,
          provider: provider,
          deleteLocalAfterUpload: false,
          cancellationToken: cancellationToken,
          onProgress: (progress) {
            final slice = 0.35 / providersToUpload.length;
            onProgress?.call(
              BackupProgress(
                stage: progress.stage,
                progress: 0.65 + (slice * i) + (progress.progress * slice),
                currentItem: provider.displayName,
              ),
            );
          },
        );
        final uploadIdentityFailure = _backupIdentityFailure(
          operation,
          filePath: createResult.filePath,
          manifest: createResult.manifest,
        );
        if (uploadIdentityFailure != null) return uploadIdentityFailure;

        if (uploadResult.success && uploadResult.cloudFileId != null) {
          remoteFileIds[provider.type] = uploadResult.cloudFileId!;
        } else {
          failures.add((
            provider: provider.type,
            message:
                '${provider.displayName}: '
                '${uploadResult.error ?? 'upload failed'}',
            errorType: uploadResult.errorType ?? BackupErrorType.unknown,
          ));
          if (uploadResult.errorType == BackupErrorType.cancelled) break;
        }
      }

      if (failures.isNotEmpty) {
        var aggregateErrorType = failures.first.errorType;
        for (final failure in failures) {
          if (failure.errorType.isOutcomeUnknown) {
            aggregateErrorType = failure.errorType;
            break;
          }
        }
        return BackupResult.failure(
          failures.map((failure) => failure.message).join('; '),
          aggregateErrorType,
          filePath: createResult.filePath,
          manifest: createResult.manifest,
          remoteFileIds: remoteFileIds,
          perProviderFailures: failures,
        );
      }

      final resultFilePath =
          keepLocal ||
              (reconciliation.providersToUpload.isEmpty && customPath != null)
          ? createResult.filePath
          : await _deleteLocalBackupAfterUpload(
              File(createResult.filePath!),
              p.basename(createResult.filePath!),
            );

      final cleanupIdentityFailure = _backupIdentityFailure(
        operation,
        filePath: resultFilePath,
        manifest: createResult.manifest,
      );
      if (cleanupIdentityFailure != null) return cleanupIdentityFailure;
      return BackupResult.success(
        filePath: resultFilePath,
        cloudFileId: remoteFileIds.isEmpty ? null : remoteFileIds.values.first,
        remoteFileIds: remoteFileIds,
        backupContentCreatedAt: reconciliation.adoptedBackupContentCreatedAt,
        manifest: createResult.manifest,
        skippedAttachmentIntegrity: createResult.skippedAttachmentIntegrity,
      );
    } finally {
      operation.releaseLease();
    }
  }

  BackupResult _withAdoptedRemoteEvidence(
    BackupResult result,
    _UploadReconciliationPlan reconciliation,
  ) {
    if (result.success || reconciliation.adoptedRemoteFileIds.isEmpty) {
      return result;
    }
    // Capture reports the local failure. Its aggregate result must retain the
    // independently confirmed remote target, even when local creation fails.
    return BackupResult.failure(
      result.error!,
      result.errorType!,
      filePath: result.filePath,
      manifest: result.manifest,
      remoteFileIds: {
        ...reconciliation.adoptedRemoteFileIds,
        ...result.remoteFileIds,
      },
      perProviderFailures: result.perProviderFailures,
    );
  }

  Future<String?> _deleteLocalBackupAfterUpload(
    File file,
    String fileName,
  ) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
      return null;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.backupLocalCleanupDegraded,
        fields: {'phase': LogValue.token('after_upload')},
        error: e,
        localErrorDetail: true,
      );
      return file.path;
    }
  }
}

final class _UploadReconciliationPlan {
  const _UploadReconciliationPlan._({
    required this.providersToUpload,
    required this.adoptedRemoteFileIds,
    required this.adoptedBackupContentCreatedAt,
    required this.failures,
  });

  factory _UploadReconciliationPlan.ready({
    required List<CloudProvider> providersToUpload,
    required Map<CloudProviderType, String> adoptedRemoteFileIds,
    required DateTime? adoptedBackupContentCreatedAt,
  }) => _UploadReconciliationPlan._(
    providersToUpload: providersToUpload,
    adoptedRemoteFileIds: adoptedRemoteFileIds,
    adoptedBackupContentCreatedAt: adoptedBackupContentCreatedAt,
    failures: const [],
  );

  factory _UploadReconciliationPlan.blocked({
    required Map<CloudProviderType, String> adoptedRemoteFileIds,
    required DateTime? adoptedBackupContentCreatedAt,
    required List<BackupProviderFailure> failures,
  }) => _UploadReconciliationPlan._(
    providersToUpload: const [],
    adoptedRemoteFileIds: adoptedRemoteFileIds,
    adoptedBackupContentCreatedAt: adoptedBackupContentCreatedAt,
    failures: failures,
  );

  final List<CloudProvider> providersToUpload;
  final Map<CloudProviderType, String> adoptedRemoteFileIds;
  final DateTime? adoptedBackupContentCreatedAt;
  final List<BackupProviderFailure> failures;

  bool get isBlocked => failures.isNotEmpty;
}
