// SPDX-License-Identifier: MIT
part of 'backup_service.dart';

// Recovery of a restore that an older app version began. That version took the
// chat cleanup rule from the backup and wrote no [RestoredChatsHold], so without
// these steps the first cleanup would delete chats under a foreign rule.
extension _BackupOlderRestore on BackupService {
  /// The cleanup rule this device had before that restore, with null for a
  /// value it did not have. Only the journal of such a version names it.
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
