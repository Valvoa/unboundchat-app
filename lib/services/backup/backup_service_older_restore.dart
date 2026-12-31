// SPDX-License-Identifier: MIT
part of 'backup_service.dart';

// Recovery of restores that an older app version began.
extension _BackupOlderRestore on BackupService {
  // The lower journal accepted an older installation only for opening or
  // committing it. Never send it through rollback, or replay keys and settings
  // that the writer already applied before replacing the database.
  Future<void> _commitOlderInstall(
    _BackupRestoreTransaction transaction,
    File databaseFile,
    _RestoreStageOwner? owner, {
    required bool fingerprintMismatch,
  }) async {
    final media = transaction.media;
    final mediaCommitted =
        transaction.mediaPhase == HermesMediaRestorePhase.committed;
    if (transaction.portability?.state !=
            _RestorePortableState.freshSanitized ||
        transaction.phase != _BackupRestorePhase.apiKeysApplied &&
            transaction.phase != _BackupRestorePhase.databaseInstalled ||
        media != null &&
            !mediaCommitted &&
            transaction.mediaPhase != HermesMediaRestorePhase.candidateActive) {
      throw const DatabaseRestoreException(
        'The restore receipts do not prove an older installation',
        recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
      );
    }
    // A rebuild can checkpoint a write before the next receipt. Without the
    // retained copy a changed file might be the previous database back in place.
    if (fingerprintMismatch &&
        !await AppDatabase.keepsPreviousDatabase(databaseFile)) {
      throw const DatabaseRestoreException(
        'The older installed database cannot be identified',
        recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
      );
    }
    await _verifyActiveRestoreAssets(transaction.assets);
    if (media != null) {
      if (!mediaCommitted) {
        await _verifyActiveMedia(transaction);
        transaction = await _persistMediaPhase(
          transaction,
          HermesMediaRestorePhase.committed,
        );
      }
      _mediaCrashPoint(HermesMediaRestorePhase.committed);
      // The vault checks even partially cleaned retained files. Keep the
      // previous database until that check and the recorded media commit.
      await HermesMediaVault.finishRestoreSet(
        _secureStorage.localDataIdentity,
        media,
      );
    }
    final committed = transaction.withPhase(_BackupRestorePhase.committed);
    await _saveReceipt(committed);
    await _finishCommittedRestore(committed, databaseFile, owner);
  }

  // The backup commit can precede lower cleanup. Keep the previous database
  // until every promised file and any remaining media have been verified.
  Future<void> _finishOlderDatabaseCleanup(
    _BackupRestoreTransaction transaction,
    File databaseFile,
  ) async {
    final identity = _secureStorage.localDataIdentity;
    final media = transaction.media;
    if (media != null &&
        transaction.mediaPhase != HermesMediaRestorePhase.committed) {
      throw const DatabaseRestoreException(
        'The media receipt contradicts the committed restore',
        recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
      );
    }
    if (await AppDatabase.keepsPreviousDatabase(databaseFile)) {
      await _verifyActiveRestoreAssets(transaction.assets);
      if (media != null) {
        await HermesMediaVault.finishRestoreSet(identity, media);
      }
    }
    await AppDatabase.reconcilePendingEncryptedRestore(
      databaseFile,
      identity,
      restoreIsOnRecord: true,
    );
  }

  /// Versions that imported the chat cleanup rule without a [RestoredChatsHold]
  /// recorded the previous local rule here, with null for an absent value.
  Map<String, Object?> _ruleBeforeOlderRestore(
    _BackupRestoreTransaction transaction,
  ) {
    final before = transaction.oldPreferences;
    return {
      for (final key in BackupService._ignoredPreferenceKeys.map(
        (key) => localDataPreferenceKey(_secureStorage.localDataIdentity, key),
      ))
        if (before.containsKey(key)) key: before[key],
    };
  }

  /// Makes the chats of a restore that stays wait for the automatic cleanup.
  ///
  /// The commit is recorded first. The wait changes the database file, and an
  /// interrupted recovery would no longer recognize it as the restored one.
  Future<void> _holdChatsOfOlderRestore(
    _BackupRestoreTransaction transaction,
    File databaseFile,
    _RestoreStageOwner? owner,
  ) async {
    final rule = _ruleBeforeOlderRestore(transaction);
    // A restore without settings leaves no trace of the version that began it.
    if (rule.isEmpty && transaction.preferencesIncluded) return;
    // Here the previous database is back, and it must stay byte for byte.
    if (transaction.portability?.state == _RestorePortableState.rolledBack) {
      return;
    }
    if (!await databaseFile.exists()) return;
    final committed = transaction.phase == _BackupRestorePhase.committed;
    if (!committed) {
      await _secureStorage.writePendingBackupRestoreTransaction(
        transaction.withPhase(_BackupRestorePhase.committed).encode(),
      );
    }
    await AppDatabase.editClosedRestoreCandidate(
      databaseFile,
      _secureStorage.localDataIdentity,
      (database) => RestoredChatsHold.beginIfAbsent(database, DateTime.now()),
      requireClosedOwner: () => _requireClosedRestoreOwner(owner),
    );
    if (!committed) return;
    // The app may have run since the commit. A rule changed after it stays.
    final store = await _restorePreferenceStore();
    final fromBackup = transaction.newPreferences;
    final unchanged = rule.entries.every(
      (entry) =>
          [entry.value, fromBackup[entry.key]].contains(store.get(entry.key)),
    );
    if (unchanged) await _restorePreferenceValues(store, rule);
  }
}
