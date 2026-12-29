// SPDX-License-Identifier: MIT
part of 'attachment_sync_service.dart';

/// Durable, once-per-recovery retries without changing the database schema.
extension AttachmentSyncDownloadRevalidation on AttachmentSyncService {
  Future<String?> _installedDownloadVersion() async {
    try {
      final info = await bounded(
        Future<PackageInfo>.sync(_packageInfoLoader),
        within: _timeouts.read < InteractionBudgets.storage
            ? _timeouts.read
            : InteractionBudgets.storage,
        onTimeout: LogEvents.syncAttachmentHoldTimedOut,
        fields: {'stage': LogValue.token('version_context')},
      );
      return '${info.version}+${info.buildNumber}';
    } catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.syncAttachmentHoldTimedOut
            : LogEvents.syncAttachmentHoldDegraded,
        fields: {
          'stage': LogValue.token('version_context'),
          'errorCode': LogValue.errorCode(
            error is TimeoutException
                ? AppErrorCode.providerTimeout
                : AppErrorCode.asyncReadFailed,
          ),
        },
        error: error,
      );
      return null;
    }
  }

  Future<Map<String, dynamic>> _downloadRecoveryContext() async => {
    'pathValidator': AttachmentBlobPath.validatorVersion,
    'keyRef': await _encryption.downloadRecoveryKeyRef(),
    'retryPolicy': AttachmentSyncService._downloadRetryPolicyVersion,
    'appVersion': await (_downloadAppVersion ??= _installedDownloadVersion()),
  };

  void _downloadHoldReceipt(
    Map<String, dynamic> remote,
    Map<String, dynamic> state, {
    String? runId,
    bool fingerprintChanged = false,
    bool held = true,
    String releaseTrigger = 'none',
  }) {
    AppLogger.instance.event(
      LogEvents.syncAttachmentHoldObserved,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'attachmentRef': LogValue.token(SyncLog.ref(remote['sync_id'])),
        'entityKind': LogValue.token('attachment'),
        'stage': LogValue.token(
          AttachmentDownloadFailure.diagnosticStage(state['stage']),
        ),
        'errorCode': LogValue.errorCode(
          AttachmentDownloadFailure.diagnosticCode(
            state['errorCode'] as String? ??
                AppErrorCode.attachmentDownloadFailed,
          ),
        ),
        'httpStatus': LogValue.count(state['httpStatus'] as int? ?? 0),
        'attempt': LogValue.count(state['attempt'] as int? ?? 0),
        'holdKind': LogValue.token(
          state['next'] == null ? 'permanent' : 'timed',
        ),
        'nextRetryAt': LogValue.count(state['next'] as int? ?? 0),
        'fingerprintChanged': LogValue.flag(fingerprintChanged),
        'held': LogValue.flag(held),
        'releaseTrigger': LogValue.token(releaseTrigger),
      },
      releaseVisible: true,
    );
  }

  Future<bool> _revalidateDownloadHold(
    Map<String, dynamic> remote, {
    required bool authHeld,
    String? runId,
  }) async {
    var state = await _downloadRetry(remote, includeChanged: true);
    if (state == null && authHeld) {
      final auth =
          await (_db.select(_db.syncState)
                ..where((t) => t.entityType.equals(_downloadRetryKey('auth'))))
              .getSingleOrNull();
      state = {
        if (auth?.lastSyncCursor != null)
          ...jsonDecode(auth!.lastSyncCursor!) as Map<String, dynamic>,
        'next': auth?.lastSyncAt?.millisecondsSinceEpoch,
        'errorCode': AppErrorCode.attachmentDownloadAuthRequired,
        'stage': 'download',
      };
    }
    if (state == null) return false;
    final fingerprintChanged =
        state['fingerprint'] != null &&
        state['fingerprint'] != _downloadFingerprint(remote);
    var trigger = 'none';
    Map<String, dynamic>? context;
    final next = state['next'] as int?;
    if (!authHeld) {
      if (fingerprintChanged) {
        trigger = 'remote_changed';
      } else if (next != null) {
        if (_now().millisecondsSinceEpoch >= next) trigger = 'backoff_elapsed';
      } else {
        context = await _downloadRecoveryContext();
        final keyRelevant =
            state['errorCode'] == AppErrorCode.attachmentDecryptFailed ||
            state['errorCode'] ==
                AppErrorCode.syncEncryptionFailureUnclassified;
        if (state['errorCode'] == AppErrorCode.attachmentBlobPathInvalid &&
            state['pathValidator'] != context['pathValidator']) {
          trigger = 'path_validator_changed';
        } else if (keyRelevant && state['keyRef'] != context['keyRef']) {
          trigger = 'key_changed';
        } else if (state['retryPolicy'] != context['retryPolicy']) {
          trigger = 'policy_changed';
        } else if (context['appVersion'] != null &&
            state['appVersion'] != context['appVersion']) {
          trigger = state['appVersion'] == null
              ? 'app_context_available'
              : 'app_changed';
        } else if (state['errorCode'] ==
                AppErrorCode.attachmentDownloadUnavailable &&
            _now().millisecondsSinceEpoch >=
                (state['nextProbeAt'] as int? ?? 0)) {
          final probing = {
            ...state,
            'nextProbeAt': _now()
                .add(const Duration(hours: 6))
                .millisecondsSinceEpoch,
          };
          // The comparison and write share a transaction; simultaneous batches
          // cannot both spend this probe or a permanent recovery condition.
          if (await _claimDownloadCursor(remote, state, probing)) {
            state = probing;
            final available = await _probeHeldBlob(remote, runId: runId);
            if (available != null) {
              final wasAvailable = state['blobAvailable'] == true;
              final probed = {...state, 'blobAvailable': available};
              if (await _claimDownloadCursor(remote, state, probed)) {
                state = probed;
                if (available && !wasAvailable) trigger = 'blob_available';
              }
            }
          }
        }
      }
    }
    var held = authHeld || trigger == 'none';
    if (!held) {
      context ??= await _downloadRecoveryContext();
      final reserved = {
        ...state,
        ...context,
        if (context['appVersion'] == null) 'appVersion': state['appVersion'],
        'fingerprint': _downloadFingerprint(remote),
        if (fingerprintChanged) 'attempt': 0,
      };
      if (!await _claimDownloadCursor(remote, state, reserved)) {
        held = true;
        trigger = 'recovery_already_claimed';
      } else {
        _releasedDownloadHolds++;
      }
    }
    _downloadHoldReceipt(
      remote,
      state,
      runId: runId,
      held: held,
      fingerprintChanged: fingerprintChanged,
      releaseTrigger: trigger,
    );
    return held;
  }

  Future<bool> _claimDownloadCursor(
    Map<String, dynamic> remote,
    Map<String, dynamic> expected,
    Map<String, dynamic> next,
  ) async {
    final owner = _ownedUserId();
    return _db.transaction(() async {
      final current = await _downloadRetry(remote, includeChanged: true);
      if (jsonEncode(current) != jsonEncode(expected)) return false;
      _verifyOwner(owner);
      await _saveDownloadCursor(
        SyncStateCompanion.insert(
          entityType: _downloadRetryKey(remote['sync_id'] as String),
          lastSyncCursor: Value(jsonEncode(next)),
        ),
      );
      return true;
    });
  }

  Future<bool?> _probeHeldBlob(
    Map<String, dynamic> remote, {
    String? runId,
  }) async {
    final owner = _ownedUserId();
    final key = remote['storage_path'];
    if (key is! String ||
        AttachmentBlobPath.cipherFormat(key, owner: owner) == null ||
        key
            .split('/')
            .any((part) => part.isEmpty || part == '.' || part == '..')) {
      return false;
    }
    var knownAbsent = true;
    for (final store in {_blobStore, _legacyBlobStore}) {
      try {
        final keys = await _boundedAttachmentRead(
          () => store.listObjectKeys(prefix: path.dirname(key)),
          operationName: 'download_hold_probe',
        );
        if (keys.contains(key)) return true;
      } catch (error) {
        if (error is SyncOwnershipException) rethrow;
        knownAbsent = false;
        final failure = RemoteBlobStoreException.fromDownloadError(
          error is BoundedRemoteTimeout ? error.cause : error,
        ).withAction('list');
        AppLogger.instance.event(
          failure.subtype == RemoteBlobStoreFailureSubtype.getTimeout ||
                  failure.subtype == RemoteBlobStoreFailureSubtype.signTimeout
              ? LogEvents.syncAttachmentHoldTimedOut
              : LogEvents.syncAttachmentHoldDegraded,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'attachmentRef': LogValue.token(SyncLog.ref(remote['sync_id'])),
            'stage': LogValue.token('availability_probe'),
            'syncPhase': LogValue.token('attachment_probe'),
            'errorCode': LogValue.errorCode(failure.errorCode),
          },
          error: failure,
        );
      }
    }
    return knownAbsent ? false : null;
  }
}
