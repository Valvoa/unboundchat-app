// SPDX-License-Identifier: MIT
part of 'backup_service.dart';

extension _BackupRestoreTransactions on BackupService {
  String _restoreIdentityMarker(LocalDataIdentity identity) =>
      identity.isGuest ? 'guest' : identity.namespace!;

  void _runRestoreCrashPoint(BackupRestoreCrashPoint point) {
    final callback = _afterRestoreCrashPoint;
    if (callback == null) return;
    try {
      callback(point);
    } catch (error) {
      // A crashed process remembers nothing.
      BackupService._liveReportingRestores.remove(
        _secureStorage.localDataIdentity,
      );
      throw _BackupRestoreCrashInterruption(error);
    }
  }

  Future<BackupPreferenceStore> _restorePreferenceStore() async {
    return _preferenceStore ??
        _SharedPreferencesBackupStore(await SharedPreferences.getInstance());
  }

  Future<BackupPreferenceStore> _reloadedPreferenceStore() async {
    if (_preferenceStore == null) {
      await (await SharedPreferences.getInstance()).reload();
    }
    return _restorePreferenceStore();
  }

  Future<Map<String, Object?>> _managedPreferenceSnapshot(
    LocalDataIdentity identity,
  ) => ThemePreferenceFormat.serialize(() async {
    final store = await _reloadedPreferenceStore();
    return {
      for (final key in BackupService._preferenceKeys)
        BackupService._preferenceStorageKey(
          identity,
          key,
        ): _copyPreferenceValue(
          store.get(BackupService._preferenceStorageKey(identity, key)),
        ),
    };
  });

  Map<String, Object?> _restoredPreferenceSnapshot(
    LocalDataIdentity identity,
    Map<String, dynamic> preferences,
    Map<String, Object?> oldPreferences,
    List<Object?> localDeviceAnswers,
  ) {
    const reportingKey = BackupReportingChoice.key;
    final localReporting = oldPreferences[reportingKey];
    final mode = ThemePreferenceFormat.fromBackup(preferences);
    if (mode == null &&
        preferences.containsKey(ThemePreferenceFormat.legacyKey)) {
      AppLogger.instance.event(
        LogEvents.backupRestoreProgress,
        fields: {'phase': LogValue.token('ambiguous_theme_preserved')},
      );
    }
    return {
      for (final key in BackupService._preferenceKeys)
        BackupService._preferenceStorageKey(
          identity,
          key,
        ): preferences.containsKey(key)
            ? _copyPreferenceValue(preferences[key])
            : null,
      reportingKey: BackupReportingChoice.merged(
        incoming: preferences[reportingKey],
        local: localReporting,
        localAnswers: [localReporting, ...localDeviceAnswers],
      ),
      ThemePreferenceFormat.legacyKey:
          oldPreferences[ThemePreferenceFormat.legacyKey],
      ThemePreferenceFormat.legacyMarker:
          oldPreferences[ThemePreferenceFormat.legacyMarker],
      ThemePreferenceFormat.key:
          mode ??
          ThemePreferenceFormat.read(
            oldPreferences[ThemePreferenceFormat.key],
            oldPreferences[ThemePreferenceFormat.legacyKey],
            oldPreferences[ThemePreferenceFormat.legacyMarker],
          ),
    };
  }

  Map<String, Object?> _portableTransactionPreferences(
    LocalDataIdentity identity,
    Map<String, Object?> preferences,
  ) {
    final storageKeys = {
      for (final key in BackupService._preferenceKeys)
        BackupService._preferenceStorageKey(identity, key),
    };
    return {
      for (final entry in preferences.entries)
        if (storageKeys.contains(entry.key))
          entry.key: _copyPreferenceValue(entry.value),
    };
  }

  /// The staged reporting answer to write forward, decided again against the
  /// saved preimage and the current store. Call it inside the serialized write,
  /// so an older journal or a refusal made after staging is never overwritten
  /// by a yes.
  Object? _rollForwardReporting(
    BackupPreferenceStore store,
    Object? staged,
    Map<String, Object?> oldPreferences,
  ) {
    const key = BackupReportingChoice.key;
    final current = store.get(key);
    return BackupReportingChoice.merged(
      incoming: staged,
      local: current ?? oldPreferences[key],
      localAnswers: [
        current,
        oldPreferences[key],
        store.get(BackupReportingChoice.unconfirmedYesKey),
        store.get(BackupReportingChoice.legacyCrashOnlyKey),
      ],
    );
  }

  /// Saves the restored reporting answer once, just before the install, decided
  /// against what is stored now. A new yes is marked unconfirmed first, so no
  /// launch acts on it until [_settleRestoredReportingGuard]. A failure undoes
  /// nothing here: a saved no stays and a marked yes counts as no answer.
  Future<void> _saveRestoredReporting(Object? incoming, Object? snapshot) =>
      ThemePreferenceFormat.serialize(() async {
        const key = BackupReportingChoice.key;
        const markerKey = BackupReportingChoice.unconfirmedYesKey;
        var store = await _reloadedPreferenceStore();
        final current = store.get(key);
        final marker = store.get(markerKey);
        final answer = BackupReportingChoice.merged(
          incoming: incoming,
          local: current,
          localAnswers: [
            current,
            snapshot,
            marker,
            store.get(BackupReportingChoice.legacyCrashOnlyKey),
          ],
        );
        if (answer is! bool || answer == current) return;
        // Never pair an archive value with an incomplete local opt-in.
        if (answer && store.get(BackupReportingChoice.explicitYesKey) != null) {
          return;
        }
        if (answer && marker != true) {
          _requirePreferenceMutation(await store.setBool(markerKey, true));
          store = await _reloadedPreferenceStore();
          _requirePreferenceMutation(store.get(markerKey) == true);
        }
        _requirePreferenceMutation(await store.setBool(key, answer));
        store = await _reloadedPreferenceStore();
        _requirePreferenceMutation(store.get(key) == answer);
      });

  /// Settles the legacy compatibility setting after install. This never
  /// grants permission or confirms a pending local opt-in.
  /// Call it only once the install is committed, so no rollback can return the
  /// guarded value; a refusal or a malformed value keeps the guard. A failure
  /// leaves the choice unanswered and is logged, never undoing the restore.
  Future<void> _settleRestoredReportingGuard(Object? incoming) async {
    if (incoming != true) return;
    try {
      final settled = await ThemePreferenceFormat.serialize(() async {
        final store = await _restorePreferenceStore();
        // An interrupted local opt-in may have saved both booleans. Only its
        // own writer may clear the guard that still blocks those values.
        if (store.get(BackupReportingChoice.explicitYesKey) != null ||
            store.get(BackupReportingChoice.unconfirmedYesKey) != true ||
            store.get(BackupReportingChoice.key) != true) {
          return true;
        }
        return store.remove(BackupReportingChoice.unconfirmedYesKey);
      });
      _requirePreferenceMutation(settled);
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.backupRestoreCleanupDegraded,
        fields: {'phase': LogValue.token('reporting_guard')},
        error: error,
      );
    }
  }

  Map<String, Object?> _legacyDestinationAppLockSnapshot(
    Map<String, Object?> oldPreferences,
  ) {
    return {
      for (final key in BackupService._legacyDeviceAppLockPreferenceKeys)
        if (oldPreferences.containsKey(key))
          key: _copyPreferenceValue(oldPreferences[key]),
    };
  }

  Future<_BackupRestoreTransaction> _createRestoreTransaction({
    required _BackupOperationContext operation,
    required _PreparedRestore prepared,
    required bool preferencesIncluded,
    required Map<String, dynamic> preferences,
    required Map<String, String>? apiKeys,
  }) async {
    final oldPreferences = preferencesIncluded
        ? await _managedPreferenceSnapshot(operation.identity)
        : const <String, Object?>{};
    final localStore = preferencesIncluded
        ? await _restorePreferenceStore()
        : null;
    final localDeviceAnswers = [
      localStore?.get(BackupReportingChoice.unconfirmedYesKey),
      localStore?.get(BackupReportingChoice.legacyCrashOnlyKey),
    ];
    final transaction = _BackupRestoreTransaction(
      identityMarker: _restoreIdentityMarker(operation.identity),
      phase: _BackupRestorePhase.prepared,
      portability: const _RestorePortabilityProof.fresh(),
      candidateFingerprint: prepared.databaseData.digest,
      preferencesIncluded: preferencesIncluded,
      oldPreferences: oldPreferences,
      newPreferences: preferencesIncluded
          ? _restoredPreferenceSnapshot(
              operation.identity,
              preferences,
              oldPreferences,
              localDeviceAnswers,
            )
          : const {},
      apiKeysIncluded: apiKeys != null,
      oldApiKeys: apiKeys == null
          ? const {}
          : await _secureStorage.exportAllApiKeys(),
      newApiKeys: apiKeys ?? const {},
      assets: prepared.assets,
      media: prepared.media,
      mediaPhase: prepared.media == null
          ? null
          : HermesMediaRestorePhase.prepared,
    );
    _requireCurrentOperation(operation);
    BackupService._liveReportingRestores[operation.identity] =
        transaction.assets.first.stage.path;
    await _secureStorage.writePendingBackupRestoreTransaction(
      transaction.encode(),
    );
    _requireCurrentOperation(operation);
    _runRestoreCrashPoint(BackupRestoreCrashPoint.prepared);
    return transaction;
  }

  Future<_BackupRestoreTransaction> _advanceRestoreTransaction(
    _BackupRestoreTransaction transaction,
    _BackupRestorePhase phase,
    BackupRestoreCrashPoint crashPoint,
  ) async {
    final advanced = transaction.withPhase(phase);
    await _secureStorage.writePendingBackupRestoreTransaction(
      advanced.encode(),
    );
    _runRestoreCrashPoint(crashPoint);
    return advanced;
  }

  Future<_BackupRestoreTransaction> _persistMediaPhase(
    _BackupRestoreTransaction transaction,
    HermesMediaRestorePhase phase,
  ) async {
    final advanced = transaction.withMediaPhase(phase);
    await _saveReceipt(advanced);
    return advanced;
  }

  /// A store may save a receipt and still report a fault. Recovery acts on what
  /// was saved, so the restore that is still running must do the same: undoing
  /// a recorded success would lock the account.
  Future<void> _saveReceipt(_BackupRestoreTransaction transaction) async {
    final encoded = transaction.encode();
    try {
      await _secureStorage.writePendingBackupRestoreTransaction(encoded);
    } catch (error) {
      if (await _secureStorage.readPendingBackupRestoreTransaction() !=
          encoded) {
        rethrow;
      }
      AppLogger.instance.event(
        LogEvents.backupRestoreDatabaseDegraded,
        fields: {'phase': LogValue.token('receipt_saved_with_error')},
        error: error,
      );
    }
  }

  void _mediaCrashPoint(HermesMediaRestorePhase phase) {
    final point = switch (phase) {
      HermesMediaRestorePhase.prepared => null,
      HermesMediaRestorePhase.oldPreserving =>
        BackupRestoreCrashPoint.mediaOldPreserving,
      HermesMediaRestorePhase.oldPreserved =>
        BackupRestoreCrashPoint.mediaOldPreserved,
      HermesMediaRestorePhase.candidateActivating =>
        BackupRestoreCrashPoint.mediaCandidateActivating,
      HermesMediaRestorePhase.candidateActive =>
        BackupRestoreCrashPoint.mediaCandidateActive,
      HermesMediaRestorePhase.rollbackRequested =>
        BackupRestoreCrashPoint.mediaRollbackRequested,
      HermesMediaRestorePhase.rollbackComplete =>
        BackupRestoreCrashPoint.mediaRollbackComplete,
      HermesMediaRestorePhase.committed =>
        BackupRestoreCrashPoint.mediaCommitted,
    };
    if (point != null) _runRestoreCrashPoint(point);
  }

  Future<void> _verifyInstalledMediaPair(
    _BackupRestoreTransaction transaction,
  ) async {
    final identity = _secureStorage.localDataIdentity;
    final file = await AppDatabase.getDatabaseFile(identity: identity);
    if (!transaction.ownsInstalledDatabase &&
        (await sha256.bind(file.openRead()).first).toString() !=
            transaction.candidateFingerprint) {
      throw const FormatException(
        'Installed media database fingerprint mismatch',
      );
    }
    await AppDatabase.validateRestoreCandidate(
      file,
      requireCurrentSchema:
          !transaction.ownsInstalledDatabase ||
          AppDatabase.hasInProcessInstalledRestore(file),
      encryptedIdentity: identity,
    );
    await _verifyActiveMedia(transaction);
  }

  Future<void> _verifyActiveMedia(_BackupRestoreTransaction transaction) async {
    await HermesMediaVault.activateRestoreSet(
      _secureStorage.localDataIdentity,
      transaction.media!,
      transaction.mediaPhase!,
      (_) async {
        throw StateError('Installed media unexpectedly requires publication');
      },
    );
  }

  /// A committed pair must finish forward. Partition recovery calls this after
  /// closing the database and before its generic rollback can run. An account
  /// switch has no authority over the database it closes: recovery would queue
  /// behind the switch that waits for it. The next entry into it finishes.
  Future<void> _protectCommittedMediaRestore() async {
    final encoded = await _secureStorage.readPendingBackupRestoreTransaction();
    if (encoded == null) return;
    final transaction = _BackupRestoreTransaction.decode(encoded);
    final identity = _secureStorage.localDataIdentity;
    if ((transaction.phase == _BackupRestorePhase.committed ||
            transaction.mediaPhase == HermesMediaRestorePhase.committed) &&
        (BackupService._liveRestoreStageOwners.containsKey(identity) ||
            isQuiescentMaintenanceOwned(identity))) {
      await recoverPendingRestore();
    }
  }

  Future<void> _validateRestoreAssetPaths(
    LocalDataIdentity identity,
    List<_RestoreAsset> assets,
  ) async {
    final roots = await Future.wait([
      AppDirectories.getAttachmentsDirectory(identity: identity),
      AppDirectories.getProjectVaultsDirectory(identity: identity),
      AppDirectories.getAgentWorkspacesDirectory(identity: identity),
      WorkspaceStoragePaths.forIdentity(
        identity,
      ).then((storage) => storage.root),
    ]);
    for (final asset in assets) {
      if (asset.sourceStage != null) await _restoreSourceRoot(identity, asset);
      await BackupOwnedPaths.requireUnlinked(asset.stage.path);
      await BackupOwnedPaths.requireUnlinked(asset.active.path);
      final valid = roots.any((root) {
        final rootPath = p.normalize(p.absolute(root.path));
        final stagePath = p.normalize(p.absolute(asset.stage.path));
        final activePath = p.normalize(p.absolute(asset.active.path));
        final foreignAccounts = p.join(rootPath, 'accounts');
        final foreign =
            identity.isGuest &&
            (p.equals(foreignAccounts, stagePath) ||
                p.isWithin(foreignAccounts, stagePath) ||
                p.equals(foreignAccounts, activePath) ||
                p.isWithin(foreignAccounts, activePath));
        return !foreign &&
            p.isWithin(rootPath, stagePath) &&
            p.isWithin(rootPath, activePath) &&
            p.basename(stagePath).startsWith('.restore-stage-') &&
            p.basename(p.dirname(activePath)) == 'restored';
      });
      if (!valid) {
        throw const BackupException(
          'Backup restore recovery record is invalid',
          BackupErrorType.fileAccessDenied,
        );
      }
    }
  }

  Future<void> _activateRestoreAssets(List<_RestoreAsset> assets) async {
    await _validateRestoreAssetPaths(_secureStorage.localDataIdentity, assets);
    for (final asset in assets) {
      if (await asset.active.exists()) {
        await _verifyRestoreAsset(asset, asset.active);
        if (await asset.stage.exists()) {
          await asset.stage.delete(recursive: true);
        }
        continue;
      }
      if (asset.sourceStage != null) await _copyRestoreAssetSource(asset);
      await _verifyRestoreAsset(asset, asset.stage);
      if (await asset.stage.exists()) {
        await asset.active.parent.create(recursive: true);
        await asset.stage.rename(asset.active.path);
        await _verifyRestoreAsset(asset, asset.active);
      }
    }
  }

  Future<void> _applyRestoreTransactionOutcome(
    _BackupRestoreTransaction transaction, {
    required bool rollForward,
    bool preserveAssetDirectories = false,
  }) async {
    await _validateRestoreAssetPaths(
      _secureStorage.localDataIdentity,
      transaction.assets,
    );
    final media = transaction.media;
    if (media != null) {
      var durable = transaction;
      Future<void> persist(HermesMediaRestorePhase phase) async {
        durable = await _persistMediaPhase(durable, phase);
        _mediaCrashPoint(phase);
      }

      if (rollForward) {
        await HermesMediaVault.activateRestoreSet(
          _secureStorage.localDataIdentity,
          media,
          transaction.mediaPhase!,
          persist,
        );
      } else {
        await HermesMediaVault.rollbackRestoreSet(
          _secureStorage.localDataIdentity,
          media,
          persist,
        );
      }
    }
    final store = await _restorePreferenceStore();
    final identity = _secureStorage.localDataIdentity;
    final portablePreferences = {
      ..._portableTransactionPreferences(
        identity,
        rollForward ? transaction.newPreferences : transaction.oldPreferences,
      ),
      ..._ruleBeforeOlderRestore(transaction),
    };
    final stage = transaction.assets.firstOrNull?.stage.path;
    if (stage != null &&
        stage == BackupService._liveReportingRestores[identity]) {
      portablePreferences.remove(BackupReportingChoice.key);
    }
    final legacyDestinationAppLock = _legacyDestinationAppLockSnapshot(
      transaction.oldPreferences,
    );
    if (rollForward) {
      await _activateRestoreAssets(transaction.assets);
      if (transaction.preferencesIncluded) {
        await _restorePreferenceValues(
          store,
          portablePreferences,
          rollForwardPreimage: transaction.oldPreferences,
        );
        await _restorePreferenceValues(store, legacyDestinationAppLock);
      }
      if (transaction.apiKeysIncluded) {
        await _secureStorage.importAllApiKeys(transaction.newApiKeys);
      }
    } else {
      if (transaction.apiKeysIncluded) {
        await _secureStorage.importAllApiKeys(transaction.oldApiKeys);
      }
      if (transaction.preferencesIncluded) {
        await _restorePreferenceValues(
          store,
          portablePreferences,
          keepReportingRefusal: true,
        );
        await _restorePreferenceValues(store, legacyDestinationAppLock);
      }
      if (!preserveAssetDirectories) {
        await _deleteRestoreDirectories([
          for (final asset in transaction.assets) ...[
            asset.stage,
            asset.active,
          ],
        ]);
      }
    }
    await _cleanupRestoreAssetSources(transaction.assets);
  }

  /// Reconciles an interrupted account-scoped restore before normal providers
  /// can open the partition database.
  Future<void> _recoverPendingRestore() async {
    // Only the owning replacement's rebuild/recovery may adopt a live journal.
    // Unrelated callers cannot race its install or rollback I/O.
    final owner =
        BackupService._liveRestoreStageOwners[_secureStorage.localDataIdentity];
    if (owner != null &&
        (!owner.controlledRecovery ||
            !identical(
              Zone.current[BackupService._restoreRecoveryZoneKey],
              owner,
            ))) {
      return;
    }
    final identity = _secureStorage.localDataIdentity;
    final existing = BackupService._restoreRecoveryRuns[identity];
    if (existing != null) {
      // Recursive recovery in the owner run is already covered by that run.
      if (identical(
        Zone.current[BackupService._recoveryRunZoneKey],
        existing,
      )) {
        return;
      }
      await existing.completion.future;
      return;
    }
    final run = _RestoreRecoveryRun();
    // Observers await this future; the owning call separately rethrows errors.
    run.completion.future.ignore();
    BackupService._restoreRecoveryRuns[identity] = run;
    try {
      await runZoned(() async {
        if (owner != null ||
            isQuiescentMaintenanceOwned(identity) ||
            await _secureStorage.readPendingBackupRestoreTransaction() ==
                null) {
          await _recoverPendingRestoreOwned(owner);
          return;
        }
        // The controller's own live ref and exact identity validate every
        // stage. This service ref is intentionally invalidated on rebuild.
        final hooks = _ref.read(localDataPartitionHooksProvider);
        final result = await _ref
            .read(localDataPartitionControllerProvider.notifier)
            .runQuiescentMaintenance(
              expectedIdentity: identity,
              isCurrent: () => _secureStorage.localDataIdentity == identity,
              mutate: () async {
                await hooks.closeDatabaseIfActive();
                await _recoverPendingRestoreOwned(owner);
              },
              finalize: () async {},
            );
        if (!result.success) {
          throw const BackupException(
            'Backup restore recovery remains blocked',
            BackupErrorType.databaseError,
          );
        }
      }, zoneValues: {BackupService._recoveryRunZoneKey: run});
      run.completion.complete();
    } catch (error, stackTrace) {
      run.completion.completeError(error, stackTrace);
      rethrow;
    } finally {
      if (identical(BackupService._restoreRecoveryRuns[identity], run)) {
        BackupService._restoreRecoveryRuns.remove(identity);
      }
    }
  }

  void _requireClosedRestoreOwner(_RestoreStageOwner? owner) {
    final identity = _secureStorage.localDataIdentity;
    final controlled =
        owner != null &&
        owner.controlledRecovery &&
        identical(Zone.current[BackupService._restoreRecoveryZoneKey], owner);
    if (!_ref.mounted ||
        _ref.read(localDataIdentityProvider) != identity ||
        (!controlled && !isQuiescentMaintenanceOwned(identity))) {
      throw const LocalDataWorkAdmissionException();
    }
  }

  String _portableCanonicalOwner(File file, LocalDataIdentity identity) =>
      sha256
          .convert(
            utf8.encode(
              jsonEncode([
                p.normalize(file.absolute.path),
                _restoreIdentityMarker(identity),
              ]),
            ),
          )
          .toString();

  Future<bool> _candidateHasDeviceAuthority(
    File file,
    LocalDataIdentity identity,
  ) => AppDatabase.inspectJoinedRestoreFile(file, identity, (db) async {
    if (await db.columnExists('messages', 'request_metadata')) {
      // CASE guards prevent malformed/scalar JSON from reaching json_each;
      // each enumerates duplicate and escaped keys rather than choosing one.
      final found = await db.customSelect("""
            SELECT EXISTS(SELECT 1 FROM messages WHERE
              CASE WHEN json_valid(request_metadata) = 1 THEN
                CASE WHEN json_type(request_metadata) = 'object' THEN
                  EXISTS(SELECT 1 FROM json_each(request_metadata)
                    WHERE key = 'hermesTransferBinding' COLLATE BINARY)
                ELSE 0 END ELSE 0 END) AS found
          """).getSingle();
      if (found.read<int>('found') != 0) return true;
    }
    if (await db.columnExists(
      'hermes_message_media',
      'original_transfer_authority',
    )) {
      return (await db
                  .customSelect(
                    'SELECT EXISTS(SELECT 1 FROM hermes_message_media '
                    'WHERE original_transfer_authority IS NOT NULL) AS found',
                  )
                  .getSingle())
              .read<int>('found') !=
          0;
    }
    return false;
  });

  Future<bool> _hasPortableLineageMarker(
    File file,
    LocalDataIdentity identity,
    _RestorePortabilityProof proof,
  ) => AppDatabase.inspectJoinedRestoreFile(file, identity, (db) async {
    if (!await db.tableExists('app_data_migrations')) return false;
    final marker = await db
        .customSelect(
          'SELECT status, attempts, details_json '
          'FROM app_data_migrations WHERE migration_key = ?',
          variables: [Variable<String>(proof.migrationKey)],
        )
        .getSingleOrNull();
    return marker != null &&
        marker.data['status'] == 'completed' &&
        marker.data['attempts'] == 1 &&
        marker.data['details_json'] == null;
  });

  Future<_BackupRestoreTransaction> _persistPortableRecovery(
    _BackupRestoreTransaction transaction,
    _RestorePortabilityProof proof,
    String expectedJournal, {
    String? fingerprint,
  }) async {
    if (await _secureStorage.readPendingBackupRestoreTransaction() !=
        expectedJournal) {
      throw const FormatException('Portable recovery journal changed');
    }
    final next = transaction.withPortability(proof, fingerprint: fingerprint);
    await _secureStorage.writePendingBackupRestoreTransaction(next.encode());
    return next;
  }

  Future<_BackupRestoreTransaction> _ensurePortableRecovery(
    _BackupRestoreTransaction transaction,
    File file,
    String encoded,
    _RestoreStageOwner? owner,
  ) async {
    void requireClosed() => _requireClosedRestoreOwner(owner);
    requireClosed();
    final identity = _secureStorage.localDataIdentity;
    var proof = transaction.portability;
    if (proof != null &&
        proof.canonicalOwnerDigest != null &&
        proof.canonicalOwnerDigest != _portableCanonicalOwner(file, identity)) {
      throw const FormatException('Portable recovery canonical owner changed');
    }
    if (proof?.state == _RestorePortableState.rollbackRequested ||
        proof?.state == _RestorePortableState.rolledBack) {
      final original = proof!.original!;
      if (proof.state == _RestorePortableState.rollbackRequested) {
        await AppDatabase.rollbackOwnedInstalledRestore(
          file,
          identity,
          original,
          requireClosedOwner: requireClosed,
          afterActualPhase: (phase) => _runRestoreCrashPoint(switch (phase) {
            'canonicalRemoved' =>
              BackupRestoreCrashPoint.portableCanonicalRemoved,
            'sidecarsRestored' =>
              BackupRestoreCrashPoint.portableSidecarsRestored,
            _ => BackupRestoreCrashPoint.portableOriginalRestored,
          }),
        );
        transaction = await _persistPortableRecovery(
          transaction,
          proof.withState(_RestorePortableState.rolledBack),
          encoded,
        );
        _runRestoreCrashPoint(BackupRestoreCrashPoint.portableRolledBack);
      } else if (!(await AppDatabase.captureRestoreFileProof(
        file,
      )).sameBytes(original)) {
        throw const FormatException('Original rollback byte proof changed');
      }
      return transaction;
    }
    if (!await file.exists()) return transaction;
    final actual = await AppDatabase.captureRestoreFileProof(file);
    if (proof?.state == _RestorePortableState.freshSanitized) {
      // A trusted fresh producer sanitized before encrypted publication. Its
      // original ciphertext fingerprint remains the existing ownership proof.
      return transaction;
    }
    if (proof?.state == _RestorePortableState.sanitized) {
      if (actual.main != transaction.candidateFingerprint ||
          !await _hasPortableLineageMarker(file, identity, proof!) ||
          await _candidateHasDeviceAuthority(file, identity)) {
        throw const FormatException('Sanitized candidate proof changed');
      }
      return transaction;
    }
    if (proof == null) {
      if (actual.main != transaction.candidateFingerprint) return transaction;
      // A legacy sealed candidate has no independent writer authority. Unknown
      // WAL/journal bytes cannot be adopted by its older main-file fingerprint.
      if (actual.wal != null || actual.journal != null) {
        throw const FormatException(
          'Legacy installed candidate has unknown sidecars',
        );
      }
      final hasAuthority = await _candidateHasDeviceAuthority(file, identity);
      requireClosed();
      // Clean old candidates still need the reviewed no-seed schema ladder
      // to record sanitizer lineage before lower recovery settles the files.
      final original =
          !hasAuthority ||
              transaction.mediaPhase == HermesMediaRestorePhase.committed
          ? null
          : await AppDatabase.inspectPreservedInstalledRestore(file, identity);
      proof = _RestorePortabilityProof(
        state: original == null
            ? _RestorePortableState.sanitizing
            : _RestorePortableState.rollbackRequested,
        operationId: const Uuid().v4(),
        priorJournalDigest: sha256.convert(utf8.encode(encoded)).toString(),
        canonicalOwnerDigest: _portableCanonicalOwner(file, identity),
        preimage: actual,
        original: original,
      );
      transaction = await _persistPortableRecovery(transaction, proof, encoded);
      encoded = transaction.encode();
      _runRestoreCrashPoint(
        original == null
            ? BackupRestoreCrashPoint.portableSanitizing
            : BackupRestoreCrashPoint.portableRollbackRequested,
      );
      if (original != null) {
        return _ensurePortableRecovery(transaction, file, encoded, owner);
      }
    }
    final activeProof = proof;
    if (activeProof.state != _RestorePortableState.sanitizing) {
      throw const FormatException('Unsupported portable recovery phase');
    }
    final matchingMarker = await _hasPortableLineageMarker(
      file,
      identity,
      activeProof,
    );
    requireClosed();
    if (!matchingMarker) {
      if (!actual.sameBytes(activeProof.preimage!) ||
          actual.lowerJournalSequence !=
              activeProof.preimage!.lowerJournalSequence) {
        throw const FormatException('Unproved sanitizer candidate changed');
      }
      final ownedProof = activeProof;
      await AppDatabase.editClosedRestoreCandidate(
        file,
        identity,
        (db) async {
          if (await db
                  .customSelect(
                    'SELECT 1 FROM app_data_migrations WHERE migration_key = ?',
                    variables: [Variable<String>(ownedProof.migrationKey)],
                  )
                  .getSingleOrNull() !=
              null) {
            throw const FormatException(
              'Portable migration owner already exists',
            );
          }
          await stripDeviceLocalMessageAuthority(
            db,
            requireCurrent: requireClosed,
          );
          await db.customStatement(
            'INSERT INTO app_data_migrations '
            '(migration_key, status, attempts, details_json) VALUES (?, ?, ?, NULL)',
            [ownedProof.migrationKey, 'completed', 1],
          );
        },
        requireClosedOwner: requireClosed,
        afterActualPhase: (phase) => _runRestoreCrashPoint(switch (phase) {
          'beforeCommit' => BackupRestoreCrashPoint.portableBeforeCommit,
          'committed' => BackupRestoreCrashPoint.portableCommitted,
          'checkpointed' => BackupRestoreCrashPoint.portableCheckpointed,
          _ => BackupRestoreCrashPoint.portableClosed,
        }),
      );
    } else {
      // Crash-after-commit recovery must also join a real checkpoint and close;
      // a marker from a still-held native connection is not byte settlement.
      await AppDatabase.editClosedRestoreCandidate(file, identity, (db) async {
        final marker = await db
            .customSelect(
              'SELECT status, attempts, details_json '
              'FROM app_data_migrations WHERE migration_key = ?',
              variables: [Variable<String>(activeProof.migrationKey)],
            )
            .getSingleOrNull();
        if (marker == null ||
            marker.data['status'] != 'completed' ||
            marker.data['attempts'] != 1 ||
            marker.data['details_json'] != null) {
          throw const FormatException('Portable lineage changed before close');
        }
      }, requireClosedOwner: requireClosed);
    }
    requireClosed();
    if (await _candidateHasDeviceAuthority(file, identity)) {
      throw const FormatException('Portable sanitizer left device authority');
    }
    final settled = await AppDatabase.captureRestoreFileProof(file);
    transaction = await _persistPortableRecovery(
      transaction,
      activeProof.withState(_RestorePortableState.sanitized),
      encoded,
      fingerprint: settled.main,
    );
    _runRestoreCrashPoint(BackupRestoreCrashPoint.portableSanitized);
    return transaction;
  }

  Future<void> _finishCommittedRestore(
    _BackupRestoreTransaction transaction,
    File databaseFile,
    _RestoreStageOwner? owner,
  ) async {
    final identity = _secureStorage.localDataIdentity;
    // Commitment grants cleanup only. Never replay keys or settings, or
    // roll back later writes based on the snapshot's fingerprint.
    if (AppDatabase.hasInProcessInstalledRestore(databaseFile)) {
      if (!await AppDatabase.finalizeInProcessInstalledRestores()) {
        throw StateError('Committed database cleanup is incomplete');
      }
    } else {
      final deferred = await AppDatabase.reconcilePendingEncryptedRestore(
        databaseFile,
        identity,
        preserveOlderInstall: true,
        restoreIsOnRecord: true,
      );
      if (deferred) {
        await _finishOlderDatabaseCleanup(transaction, databaseFile);
      }
      await _holdChatsOfOlderRestore(transaction, databaseFile, owner);
    }
    await _deleteRestoreDirectories([
      for (final asset in transaction.assets) asset.stage,
    ]);
    await _cleanupRestoreAssetSources(transaction.assets);
    AppLogger.instance.event(
      LogEvents.backupRestoreProgress,
      fields: {'phase': LogValue.token('committed_cleanup')},
    );
    // A controlled rebuild still borrows the installer's plaintext lifetime.
    if (owner == null) {
      await _fileService.cleanupTempDirectory(strict: true);
      await _secureStorage.deletePendingBackupRestoreTransaction();
    }
  }

  Future<void> _recoverPendingRestoreOwned(_RestoreStageOwner? owner) async {
    final encoded = await _secureStorage.readPendingBackupRestoreTransaction();
    if (encoded == null) {
      // Even controlled rebuild cannot purge the install candidate still owned
      // by _restoreDatabase's finally when no durable record remains.
      if (owner != null) return;
      await _fileService.cleanupTempDirectory(strict: true);
      return;
    }

    late _BackupRestoreTransaction transaction;
    try {
      transaction = _BackupRestoreTransaction.decode(encoded);
    } on Object catch (error) {
      throw BackupException(
        'Backup restore recovery record could not be validated',
        BackupErrorType.databaseError,
        error,
      );
    }
    final identity = _secureStorage.localDataIdentity;
    if (transaction.identityMarker != _restoreIdentityMarker(identity)) {
      throw const BackupException(
        'Backup restore recovery identity does not match the active partition',
        BackupErrorType.databaseError,
      );
    }

    await _validateRestoreAssetPaths(identity, transaction.assets);
    final databaseFile = await AppDatabase.getDatabaseFile(identity: identity);
    await AppDatabase.undoInterruptedWrite(databaseFile, identity);
    if (transaction.phase == _BackupRestorePhase.committed) {
      await _finishCommittedRestore(transaction, databaseFile, owner);
      return;
    }
    // Decide portability/rollback before lower reconcile can delete the exact
    // local original. Every effect runs under actual closed partition ownership.
    transaction = await _ensurePortableRecovery(
      transaction,
      databaseFile,
      encoded,
      owner,
    );
    final inProcess = AppDatabase.hasInProcessInstalledRestore(databaseFile);
    final workspacePair = transaction.assets.any(
      (asset) => asset.files.isNotEmpty,
    );
    if (transaction.mediaPhase == HermesMediaRestorePhase.committed) {
      try {
        await _verifyInstalledMediaPair(transaction);
      } catch (error) {
        // The restore is on record, so only the loss of its database turns it
        // back, and only while the previous database and media are both whole.
        // The steps below then finish the return, also after an interruption.
        if (inProcess ||
            !await HermesMediaVault.canRollbackRestoreSet(
              identity,
              transaction.media!,
            ) ||
            !await AppDatabase.settleLostInstalledRestore(
              databaseFile,
              identity,
            )) {
          rethrow;
        }
        AppLogger.instance.event(
          LogEvents.backupRestoreDatabaseDegraded,
          fields: {'phase': LogValue.token('installed_database_lost')},
          error: error,
        );
        transaction = await _persistMediaPhase(
          transaction,
          HermesMediaRestorePhase.rollbackRequested,
        );
        _mediaCrashPoint(HermesMediaRestorePhase.rollbackRequested);
      }
    }
    final olderInstall = await AppDatabase.reconcilePendingEncryptedRestore(
      databaseFile,
      identity,
      preserveOlderInstall: true,
      preserveInstalledRollback:
          inProcess || transaction.media != null || workspacePair,
      restoreIsOnRecord:
          transaction.mediaPhase == HermesMediaRestorePhase.committed,
    );
    // While the previous database is kept, the chats and the attachments share
    // one outcome, whatever the installed database looks like by now.
    final decidesPair =
        transaction.media != null &&
        await AppDatabase.keepsPreviousDatabase(databaseFile);
    var candidateInstalled = false;
    var fingerprintMismatch = false;
    if (olderInstall || await databaseFile.exists()) {
      final fingerprint = await sha256.bind(databaseFile.openRead()).first;
      fingerprintMismatch =
          !transaction.ownsInstalledDatabase &&
          fingerprint.toString() != transaction.candidateFingerprint;
      if (olderInstall) {
        await _commitOlderInstall(
          transaction,
          databaseFile,
          owner,
          fingerprintMismatch: fingerprintMismatch,
        );
        return;
      }
      candidateInstalled =
          decidesPair ||
          transaction.portability?.state != _RestorePortableState.rolledBack &&
              !fingerprintMismatch;
    }
    if (candidateInstalled && workspacePair) {
      try {
        await _verifyActiveRestoreAssets(transaction.assets);
      } catch (error) {
        if (transaction.mediaPhase == HermesMediaRestorePhase.committed) {
          rethrow;
        }
        AppLogger.instance.event(
          LogEvents.backupRestoreDatabaseDegraded,
          fields: {'phase': LogValue.token('workspace_validation')},
          error: error,
        );
        await AppDatabase.rollbackPreservedInstalledRestore(
          databaseFile,
          identity,
        );
        candidateInstalled = false;
      }
    }
    if (transaction.media != null) {
      if (candidateInstalled &&
          transaction.mediaPhase != HermesMediaRestorePhase.rollbackRequested &&
          transaction.mediaPhase != HermesMediaRestorePhase.rollbackComplete) {
        try {
          await _verifyInstalledMediaPair(transaction);
        } catch (error) {
          if (transaction.mediaPhase == HermesMediaRestorePhase.committed) {
            rethrow;
          }
          AppLogger.instance.event(
            LogEvents.backupRestoreDatabaseDegraded,
            fields: {'phase': LogValue.token('media_validation')},
            error: error,
          );
          transaction = await _persistMediaPhase(
            transaction,
            HermesMediaRestorePhase.rollbackRequested,
          );
          _mediaCrashPoint(HermesMediaRestorePhase.rollbackRequested);
          await AppDatabase.rollbackPreservedInstalledRestore(
            databaseFile,
            identity,
          );
          candidateInstalled = false;
        }
      } else if (candidateInstalled) {
        await AppDatabase.rollbackPreservedInstalledRestore(
          databaseFile,
          identity,
        );
        candidateInstalled = false;
      }
      if (transaction.mediaPhase == HermesMediaRestorePhase.committed &&
          !candidateInstalled) {
        throw const FormatException('Committed media database is unavailable');
      }
      await _applyRestoreTransactionOutcome(
        transaction,
        rollForward: candidateInstalled,
      );
      if (candidateInstalled) {
        if (inProcess &&
            transaction.mediaPhase != HermesMediaRestorePhase.committed) {
          return;
        }
        transaction = await _persistMediaPhase(
          transaction,
          HermesMediaRestorePhase.committed,
        );
        _mediaCrashPoint(HermesMediaRestorePhase.committed);
        if (inProcess) {
          if (!await AppDatabase.finalizeInProcessInstalledRestores()) {
            throw StateError('Committed database cleanup is incomplete');
          }
        } else {
          await AppDatabase.reconcilePendingEncryptedRestore(
            databaseFile,
            identity,
          );
        }
        await HermesMediaVault.finishRestoreSet(identity, transaction.media!);
        if (!inProcess) {
          await _holdChatsOfOlderRestore(transaction, databaseFile, owner);
        }
      } else {
        if (transaction.portability?.state ==
            _RestorePortableState.rolledBack) {
          await AppDatabase.validateRetainedRestoreOriginal(
            databaseFile,
            identity,
          );
        } else {
          await AppDatabase.validateRestoreCandidate(
            databaseFile,
            encryptedIdentity: identity,
          );
        }
      }
      await _fileService.cleanupTempDirectory(strict: true);
      await _secureStorage.deletePendingBackupRestoreTransaction();
      return;
    }
    // A successful older writer can leave this phase behind. A later
    // checkpoint changes the hash while the database still owns the files.
    final preserveAssetDirectories =
        transaction.phase == _BackupRestorePhase.databaseInstalled &&
        fingerprintMismatch;
    await _applyRestoreTransactionOutcome(
      transaction,
      rollForward: candidateInstalled,
      preserveAssetDirectories: preserveAssetDirectories,
    );
    if (!inProcess) {
      if (workspacePair && candidateInstalled) {
        await AppDatabase.reconcilePendingEncryptedRestore(
          databaseFile,
          identity,
        );
      }
      if (candidateInstalled || preserveAssetDirectories) {
        await _holdChatsOfOlderRestore(transaction, databaseFile, owner);
      }
      await _fileService.cleanupTempDirectory(strict: true);
      await _secureStorage.deletePendingBackupRestoreTransaction();
    }
  }
}

final class _PreparedRestore {
  const _PreparedRestore({
    required this.databaseData,
    required this.assets,
    this.media,
  });

  final HermesMediaRestoreSet? media;

  final BackupBlob databaseData;
  final List<_RestoreAsset> assets;
}

final class _RestoreAsset {
  const _RestoreAsset({
    required this.stage,
    required this.active,
    this.files = const {},
    this.sourceStage,
  });

  final Directory? sourceStage;
  final Directory stage;
  final Directory active;
  final Map<String, BackupWorkspaceEntry> files;

  Map<String, Object> toJson() => {
    'stage': stage.path,
    'active': active.path,
    if (sourceStage != null) 'sourceStage': sourceStage!.path,
    'files': files.map((key, value) => MapEntry(key, value.toJson())),
  };

  static _RestoreAsset fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        value['stage'] is! String ||
        value['active'] is! String ||
        value.containsKey('sourceStage') && value['sourceStage'] is! String) {
      throw const FormatException('Invalid restore asset record');
    }
    final promises = <String, BackupWorkspaceEntry>{};
    if (value.containsKey('files')) {
      final rawFiles = value['files'];
      if (rawFiles is! Map<String, dynamic>) {
        throw const FormatException('Invalid workspace restore inventory');
      }
      for (final entry in rawFiles.entries) {
        final raw = entry.value;
        if (p.posix.isAbsolute(entry.key) ||
            entry.key.contains('\\') ||
            entry.key.contains(':') ||
            entry.key
                .split('/')
                .any((part) => part.isEmpty || part == '.' || part == '..') ||
            raw is! Map<String, dynamic> ||
            raw['sha256'] is! String ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(raw['sha256'] as String) ||
            raw['size'] is! int ||
            (raw['size'] as int) < 0) {
          throw const FormatException('Invalid workspace restore promise');
        }
        promises[entry.key] = BackupWorkspaceEntry(
          digest: raw['sha256'] as String,
          size: raw['size'] as int,
        );
      }
    }
    return _RestoreAsset(
      sourceStage: value.containsKey('sourceStage')
          ? Directory(value['sourceStage'] as String)
          : null,
      stage: Directory(value['stage'] as String),
      active: Directory(value['active'] as String),
      files: promises,
    );
  }
}

enum _BackupRestorePhase {
  prepared,
  assetsActivated,
  preferencesApplied,
  apiKeysApplied,
  databaseInstalled,
  committed,
}

final class _BackupRestoreTransaction {
  const _BackupRestoreTransaction({
    required this.identityMarker,
    required this.phase,
    required this.candidateFingerprint,
    required this.preferencesIncluded,
    required this.oldPreferences,
    required this.newPreferences,
    required this.apiKeysIncluded,
    required this.oldApiKeys,
    required this.newApiKeys,
    required this.assets,
    this.media,
    this.mediaPhase,
    this.portability,
  });

  final String identityMarker;
  final _BackupRestorePhase phase;
  final String candidateFingerprint;
  final bool preferencesIncluded;
  final Map<String, Object?> oldPreferences;
  final Map<String, Object?> newPreferences;
  final bool apiKeysIncluded;
  final Map<String, String> oldApiKeys;
  final Map<String, String> newApiKeys;
  final List<_RestoreAsset> assets;
  final HermesMediaRestoreSet? media;
  final HermesMediaRestorePhase? mediaPhase;
  final _RestorePortabilityProof? portability;

  /// The commit receipt was saved with the restored database in place, and
  /// nothing replaces that file afterwards. The app's own first writes change
  /// its bytes, so the fingerprint no longer speaks for it. A candidate that
  /// still needs its transfer authority removed never gets this trust.
  bool get ownsInstalledDatabase =>
      mediaPhase == HermesMediaRestorePhase.committed &&
      portability?.state == _RestorePortableState.freshSanitized;

  _BackupRestoreTransaction withPhase(_BackupRestorePhase next) {
    return _BackupRestoreTransaction(
      identityMarker: identityMarker,
      phase: next,
      candidateFingerprint: candidateFingerprint,
      preferencesIncluded: preferencesIncluded,
      oldPreferences: oldPreferences,
      newPreferences: newPreferences,
      apiKeysIncluded: apiKeysIncluded,
      oldApiKeys: oldApiKeys,
      newApiKeys: newApiKeys,
      assets: assets,
      media: media,
      mediaPhase: mediaPhase,
      portability: portability,
    );
  }

  _BackupRestoreTransaction withCandidateFingerprint(String fingerprint) {
    return _BackupRestoreTransaction(
      identityMarker: identityMarker,
      phase: phase,
      candidateFingerprint: fingerprint,
      preferencesIncluded: preferencesIncluded,
      oldPreferences: oldPreferences,
      newPreferences: newPreferences,
      apiKeysIncluded: apiKeysIncluded,
      oldApiKeys: oldApiKeys,
      newApiKeys: newApiKeys,
      assets: assets,
      media: media,
      mediaPhase: mediaPhase,
      portability: portability,
    );
  }

  _BackupRestoreTransaction withMediaPhase(HermesMediaRestorePhase next) =>
      _BackupRestoreTransaction(
        identityMarker: identityMarker,
        phase: phase,
        candidateFingerprint: candidateFingerprint,
        preferencesIncluded: preferencesIncluded,
        oldPreferences: oldPreferences,
        newPreferences: newPreferences,
        apiKeysIncluded: apiKeysIncluded,
        oldApiKeys: oldApiKeys,
        newApiKeys: newApiKeys,
        assets: assets,
        media: media,
        mediaPhase: next,
        portability: portability,
      );

  _BackupRestoreTransaction withPortability(
    _RestorePortabilityProof next, {
    String? fingerprint,
  }) => _BackupRestoreTransaction(
    identityMarker: identityMarker,
    phase: phase,
    candidateFingerprint: fingerprint ?? candidateFingerprint,
    preferencesIncluded: preferencesIncluded,
    oldPreferences: oldPreferences,
    newPreferences: newPreferences,
    apiKeysIncluded: apiKeysIncluded,
    oldApiKeys: oldApiKeys,
    newApiKeys: newApiKeys,
    assets: assets,
    media: media,
    mediaPhase: mediaPhase,
    portability: next,
  );

  String encode() => jsonEncode({
    'version': portability == null ? 3 : 4,
    if (portability != null) 'portability': portability!.toJson(),
    if (media != null) 'media': media!.toJson(),
    if (media != null) 'mediaPhase': mediaPhase!.name,
    'identity': identityMarker,
    'phase': phase.name,
    'candidateFingerprint': candidateFingerprint,
    'preferencesIncluded': preferencesIncluded,
    'oldPreferences': oldPreferences,
    'newPreferences': newPreferences,
    'apiKeysIncluded': apiKeysIncluded,
    'oldApiKeys': oldApiKeys,
    'newApiKeys': newApiKeys,
    'assets': assets.map((asset) => asset.toJson()).toList(growable: false),
  });

  static _BackupRestoreTransaction decode(String encoded) {
    final dynamic value;
    try {
      value = jsonDecode(encoded);
    } on FormatException {
      // The parser's own error quotes the journal, which holds API keys.
      throw const FormatException('Invalid backup restore transaction');
    }
    if (value is! Map<String, dynamic> ||
        (value['version'] != 1 &&
            value['version'] != 2 &&
            value['version'] != 3 &&
            value['version'] != 4) ||
        value['identity'] is! String ||
        value['phase'] is! String ||
        value['candidateFingerprint'] is! String ||
        value['preferencesIncluded'] is! bool ||
        value['oldPreferences'] is! Map<String, dynamic> ||
        value['newPreferences'] is! Map<String, dynamic> ||
        value['apiKeysIncluded'] is! bool ||
        value['oldApiKeys'] is! Map<String, dynamic> ||
        value['newApiKeys'] is! Map<String, dynamic> ||
        value['assets'] is! List<dynamic>) {
      throw const FormatException('Invalid backup restore transaction');
    }
    final portability = value['version'] == 4
        ? _RestorePortabilityProof.fromJson(value['portability'])
        : null;
    if (portability != null &&
        portability.state != _RestorePortableState.freshSanitized &&
        portability.state != _RestorePortableState.sanitized &&
        portability.preimage!.main != value['candidateFingerprint']) {
      throw const FormatException(
        'Portable candidate preimage does not match journal',
      );
    }
    if (value['version'] != 4 && value.containsKey('portability')) {
      throw const FormatException('Legacy journal contains portability proof');
    }
    HermesMediaRestoreSet? media;
    HermesMediaRestorePhase? mediaPhase;
    if (value['version'] == 2 ||
        (value['version'] == 3 || value['version'] == 4) &&
            value.containsKey('media')) {
      media = HermesMediaRestoreSet.fromJson(value['media']);
      mediaPhase = HermesMediaRestorePhase.values
          .where((phase) => phase.name == value['mediaPhase'])
          .firstOrNull;
      if (mediaPhase == null) {
        throw const FormatException('Invalid media restore phase');
      }
    } else if (value.containsKey('media') || value.containsKey('mediaPhase')) {
      throw const FormatException(
        'Legacy restore journal cannot contain media',
      );
    }
    if (value['version'] != 3 &&
        value['version'] != 4 &&
        (value['assets'] as List).any(
          (asset) =>
              asset is Map &&
              (asset.containsKey('sourceStage') || asset.containsKey('files')),
        )) {
      throw const FormatException(
        'Legacy restore journal has new byte obligations',
      );
    }
    if ((value['version'] == 3 || value['version'] == 4) &&
        (value['assets'] as List).any(
          (asset) =>
              asset is! Map<String, dynamic> ||
              asset['files'] is! Map<String, dynamic>,
        )) {
      throw const FormatException('Restore byte promises are missing');
    }
    final phaseName = value['phase'] as String;
    final phase = _BackupRestorePhase.values
        .where((candidate) => candidate.name == phaseName)
        .firstOrNull;
    final fingerprint = value['candidateFingerprint'] as String;
    final oldPreferences = Map<String, Object?>.from(
      value['oldPreferences'] as Map<String, dynamic>,
    );
    final newPreferences = Map<String, Object?>.from(
      value['newPreferences'] as Map<String, dynamic>,
    );
    if (phase == null ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(fingerprint) ||
        [...oldPreferences.values, ...newPreferences.values].any(
          (entry) =>
              entry != null &&
              entry is! bool &&
              entry is! num &&
              entry is! String &&
              (entry is! List<dynamic> || entry.any((item) => item is! String)),
        )) {
      throw const FormatException('Invalid backup restore transaction values');
    }
    Map<String, String> stringMap(String key) {
      final source = value[key] as Map<String, dynamic>;
      if (source.values.any((entry) => entry is! String)) {
        throw const FormatException('Invalid backup restore credentials');
      }
      return source.map((key, entry) => MapEntry(key, entry as String));
    }

    return _BackupRestoreTransaction(
      media: media,
      mediaPhase: mediaPhase,
      portability: portability,
      identityMarker: value['identity'] as String,
      phase: phase,
      candidateFingerprint: fingerprint,
      preferencesIncluded: value['preferencesIncluded'] as bool,
      oldPreferences: oldPreferences,
      newPreferences: newPreferences,
      apiKeysIncluded: value['apiKeysIncluded'] as bool,
      oldApiKeys: stringMap('oldApiKeys'),
      newApiKeys: stringMap('newApiKeys'),
      assets: (value['assets'] as List<dynamic>)
          .map(_RestoreAsset.fromJson)
          .toList(growable: false),
    );
  }
}
