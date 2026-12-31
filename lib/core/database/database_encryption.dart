// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite;

import '../../services/logging/app_logger.dart';
import '../../services/storage/secure_storage_read_cache.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../errors/exceptions.dart';
import '../local_data/local_data_identity.dart';
import '../storage/shared_secure_storage.dart';
import 'database_work_isolate.dart';
import 'database_key_durability.dart';

const _databaseKeyLogicalName = 'database_encryption_key_v1';
const _sqliteHeader = 'SQLite format 3\u0000';
final _keyPattern = RegExp(r'^[0-9a-f]{64}$');

/// Applies [keyHex] and proves that the active native library is SQLCipher.
void unlockSqlCipherDatabase(sqlite.Database database, String keyHex) {
  _validateKey(keyHex);
  final version = database.select('PRAGMA cipher_version');
  if (version.isEmpty || version.first.columnAt(0).toString().isEmpty) {
    throw const DatabaseEncryptionException(
      'SQLCipher is unavailable; refusing to open local data without encryption',
      reason: DatabaseEncryptionReason.cipherUnavailable,
    );
  }
  database.execute('PRAGMA key = "x\'$keyHex\'"');
  database.execute('PRAGMA cipher_memory_security = ON');
  database.select('SELECT count(*) FROM sqlite_schema');
}

/// Source literals survive release obfuscation and form the log contract.
enum DatabaseEncryptionReason {
  missingKey('missing_key'),
  malformedKey('malformed_key'),
  keyStoreUnreadable('key_store_unreadable'),
  keyNotDurable('key_not_durable'),
  decryptFailed('decrypt_failed'),
  migrationIncomplete('migration_incomplete'),
  cipherUnavailable('cipher_unavailable'),
  keyWriteFailed('key_write_failed'),
  keyDeleteFailed('key_delete_failed'),
  validationFailed('validation_failed'),
  exportCleanupFailed('export_cleanup_failed'),
  plaintextRejected('plaintext_rejected'),
  operationFailed('operation_failed');

  const DatabaseEncryptionReason(this.token);
  final String token;
}

@immutable
final class DatabaseEncryptionException
    with LoggableError
    implements Exception {
  const DatabaseEncryptionException(
    this.message, {
    this.reason = DatabaseEncryptionReason.operationFailed,
    this.sqliteCode,
    this.sqliteExtendedCode,
    this.cause,
    this.rollbackFailure,
    this.detachFailure,
    this.closeFailure,
    this.identity,
  });

  final String message;
  final DatabaseEncryptionReason reason;
  final int? sqliteCode;
  final int? sqliteExtendedCode;
  final Object? cause;
  final Object? rollbackFailure;
  final Object? detachFailure;
  final Object? closeFailure;

  /// Captured by the partition owner, never inferred from restored auth.
  final LocalDataIdentity? identity;

  /// Outer account opens must retain failures from their Guest preparation.
  DatabaseEncryptionException forIdentity(LocalDataIdentity owner) =>
      identity != null
      ? this
      : DatabaseEncryptionException(
          message,
          reason: reason,
          sqliteCode: sqliteCode,
          sqliteExtendedCode: sqliteExtendedCode,
          cause: cause,
          rollbackFailure: rollbackFailure,
          detachFailure: detachFailure,
          closeFailure: closeFailure,
          identity: owner,
        );

  @override
  String get errorCode => AppErrorCode.databaseEncryptionFailed;

  @override
  Map<String, LogValue> get fields => {
    'reason': LogValue.token(reason.token),
    if (sqliteCode != null) 'sqliteCode': LogValue.number(sqliteCode!),
    if (sqliteExtendedCode != null)
      'sqliteExtendedCode': LogValue.number(sqliteExtendedCode!),
    if (cause != null) 'causeType': LogValue.errorType(cause),
    if (rollbackFailure != null)
      'rollbackFailureType': LogValue.errorType(rollbackFailure),
    if (detachFailure != null)
      'detachFailureType': LogValue.errorType(detachFailure),
    if (closeFailure != null)
      'closeFailureType': LogValue.errorType(closeFailure),
  };

  @override
  String toString() => 'DatabaseEncryptionException: $message';
}

abstract interface class DatabaseEncryptionKeyStore {
  Future<String?> read(LocalDataIdentity identity);

  Future<void> write(LocalDataIdentity identity, String keyHex);
  Future<void> delete(LocalDataIdentity identity);
}

/// Raw escrow access is separate from normal validated database-key writes.
abstract interface class DatabaseEncryptionSetAsideKeyStore {
  Future<String?> readSetAside(LocalDataIdentity identity, String timestamp);
  Future<void> writeSetAside(
    LocalDataIdentity identity,
    String timestamp,
    String rawValue,
  );
}

final class SecureDatabaseEncryptionKeyStore
    implements DatabaseEncryptionKeyStore, DatabaseEncryptionSetAsideKeyStore {
  SecureDatabaseEncryptionKeyStore({
    FlutterSecureStorage storage = SharedSecureStorage.standard,
  }) : _storage = storage;

  final FlutterSecureStorage _storage;

  String _physicalKey(LocalDataIdentity identity) =>
      localDataPreferenceKey(identity, _databaseKeyLogicalName);

  @visibleForTesting
  String physicalKeyForTesting(LocalDataIdentity identity) =>
      _physicalKey(identity);

  @override
  Future<String?> read(LocalDataIdentity identity) =>
      SecureStorageReadCache.forStore(_storage).read(
        _physicalKey(identity),
        () => _withRetry(() => _storage.read(key: _physicalKey(identity))),
      );

  @override
  Future<void> write(LocalDataIdentity identity, String keyHex) {
    _validateKey(keyHex);
    return SecureStorageReadCache.forStore(_storage).mutate(
      _physicalKey(identity),
      () => _withRetry(
        () => _storage.write(key: _physicalKey(identity), value: keyHex),
      ),
    );
  }

  @override
  Future<void> delete(LocalDataIdentity identity) =>
      SecureStorageReadCache.forStore(_storage).mutate(
        _physicalKey(identity),
        () => _withRetry(() => _storage.delete(key: _physicalKey(identity))),
      );

  String _setAsideKey(LocalDataIdentity identity, String timestamp) {
    if (!RegExp(r'^[0-9TZ-]+$').hasMatch(timestamp)) {
      throw const FormatException('Invalid set-aside timestamp');
    }
    return '${_physicalKey(identity)}.set_aside.$timestamp';
  }

  @override
  Future<String?> readSetAside(LocalDataIdentity identity, String timestamp) =>
      _withRetry(() => _storage.read(key: _setAsideKey(identity, timestamp)));

  @override
  Future<void> writeSetAside(
    LocalDataIdentity identity,
    String timestamp,
    String rawValue,
  ) => _withRetry(
    () =>
        _storage.write(key: _setAsideKey(identity, timestamp), value: rawValue),
  );

  static Future<T> _withRetry<T>(Future<T> Function() operation) async {
    if (!Platform.isWindows) return operation();

    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        return await operation();
      } catch (error) {
        lastError = error;
        if (attempt < 2) {
          await Future<void>.delayed(Duration(milliseconds: 100 << attempt));
        }
      }
    }
    throw lastError!;
  }
}

/// Native database operations isolated behind a seam for recovery-state tests.
abstract interface class DatabaseCipherDriver {
  Future<void> ensureAvailable();

  Future<bool> canReadPlaintext(File file);

  Future<bool> canReadEncrypted(File file, String keyHex);

  Future<void> exportEncryptedCopy(
    File plaintextSource,
    File encryptedDestination,
    String keyHex,
  );

  Future<void> exportEncryptedSnapshot(
    File encryptedSource,
    File encryptedDestination,
    String keyHex,
  );

  Future<void> exportPlaintextCopy(
    File encryptedSource,
    File plaintextDestination,
    String keyHex,
  );
}

/// Read-only probe facts; native error text and SQL never enter logs.
final class DatabaseCipherProbe {
  const DatabaseCipherProbe(this.readable, {this.failure});
  final bool readable;
  final Object? failure;
  int? get sqliteCode => switch (failure) {
    sqlite.SqliteException error => error.resultCode,
    _ => null,
  };
  int? get sqliteExtendedCode => switch (failure) {
    sqlite.SqliteException error => error.extendedResultCode,
    _ => null,
  };
}

final class SqlCipherDatabaseDriver implements DatabaseCipherDriver {
  const SqlCipherDatabaseDriver();

  @override
  Future<void> ensureAvailable() => runDatabaseWork(_ensureCipherAvailable);

  @override
  Future<bool> canReadPlaintext(File file) async =>
      (await probePlaintext(file)).readable;

  @override
  Future<bool> canReadEncrypted(File file, String keyHex) async =>
      (await probeEncrypted(file, keyHex)).readable;

  Future<DatabaseCipherProbe> probePlaintext(File file) async {
    if (!await _hasPlaintextHeader(file)) {
      return const DatabaseCipherProbe(false);
    }
    final path = file.path;
    return runDatabaseWork(() => _canReadPlaintextDatabase(path));
  }

  Future<DatabaseCipherProbe> probeEncrypted(File file, String keyHex) async {
    _validateKey(keyHex);
    final path = file.path;
    return runDatabaseWork(() => _canReadEncryptedDatabase(path, keyHex));
  }

  /// Only the startup owner may authorize SQLite to roll back its hot journal.
  Future<DatabaseCipherProbe> _recoverEncryptedJournal(
    File file,
    String keyHex,
  ) async {
    _validateKey(keyHex);
    final path = file.path;
    return runDatabaseWork(
      () => _canReadEncryptedDatabase(path, keyHex, recoverJournal: true),
    );
  }

  Future<DatabaseCipherProbe> _recoverPlaintextJournal(File file) async {
    if (!await _hasPlaintextHeader(file)) {
      return const DatabaseCipherProbe(false);
    }
    final path = file.path;
    return runDatabaseWork(
      () => _canReadPlaintextDatabase(path, recoverJournal: true),
    );
  }

  Future<bool> _isEncryptedDatabaseIntact(File file, String keyHex) async {
    final path = file.path;
    return runDatabaseWork(
      () => _isEncryptedDatabaseIntactAtPath(path, keyHex),
    );
  }

  Future<bool> _isPlaintextDatabaseIntact(File file) async {
    if (!await _hasPlaintextHeader(file)) return false;
    final path = file.path;
    return runDatabaseWork(() => _isPlaintextDatabaseIntactAtPath(path));
  }

  @override
  Future<void> exportEncryptedCopy(
    File plaintextSource,
    File encryptedDestination,
    String keyHex,
  ) async {
    _validateKey(keyHex);
    await _deleteIfPresent(encryptedDestination);
    final sourcePath = plaintextSource.path;
    final destinationPath = encryptedDestination.path;
    await runDatabaseWork(
      () => _exportEncryptedCopy(sourcePath, destinationPath, keyHex),
    );

    await _flush(encryptedDestination);
    if (!await _isEncryptedDatabaseIntact(encryptedDestination, keyHex)) {
      await _deleteIfPresent(encryptedDestination);
      throw const DatabaseEncryptionException(
        'The encrypted database copy failed validation',
        reason: DatabaseEncryptionReason.validationFailed,
      );
    }
  }

  @override
  Future<void> exportEncryptedSnapshot(
    File encryptedSource,
    File encryptedDestination,
    String keyHex,
  ) async {
    _validateKey(keyHex);
    await _deleteIfPresent(encryptedDestination);
    final sourcePath = encryptedSource.path;
    final destinationPath = encryptedDestination.path;
    await runDatabaseWork(
      () => _exportEncryptedSnapshot(sourcePath, destinationPath, keyHex),
    );

    await _flush(encryptedDestination);
    if (!await _isEncryptedDatabaseIntact(encryptedDestination, keyHex)) {
      await _deleteIfPresent(encryptedDestination);
      throw const DatabaseEncryptionException(
        'The encrypted database snapshot failed validation',
        reason: DatabaseEncryptionReason.validationFailed,
      );
    }
  }

  @override
  Future<void> exportPlaintextCopy(
    File encryptedSource,
    File plaintextDestination,
    String keyHex,
  ) async {
    _validateKey(keyHex);
    await _deleteIfPresent(plaintextDestination);
    final sourcePath = encryptedSource.path;
    final destinationPath = plaintextDestination.path;
    await runDatabaseWork(
      () => _exportPlaintextCopy(sourcePath, destinationPath, keyHex),
    );

    await _flush(plaintextDestination);
    if (!await _isPlaintextDatabaseIntact(plaintextDestination)) {
      await _deleteIfPresent(plaintextDestination);
      throw const DatabaseEncryptionException(
        'The portable database snapshot failed validation',
        reason: DatabaseEncryptionReason.validationFailed,
      );
    }
  }
}

void _ensureCipherAvailable() {
  final database = sqlite.sqlite3.openInMemory();
  try {
    final version = database.select('PRAGMA cipher_version');
    if (version.isEmpty || version.first.columnAt(0).toString().isEmpty) {
      throw const DatabaseEncryptionException(
        'SQLCipher is unavailable; refusing to create a plaintext database',
        reason: DatabaseEncryptionReason.cipherUnavailable,
      );
    }
  } finally {
    database.close();
  }
}

DatabaseCipherProbe _canReadPlaintextDatabase(
  String path, {
  bool recoverJournal = false,
}) {
  sqlite.Database? database;
  try {
    database = sqlite.sqlite3.open(
      path,
      mode: recoverJournal
          ? sqlite.OpenMode.readWrite
          : sqlite.OpenMode.readOnly,
    );
    database.select('SELECT count(*) FROM sqlite_schema');
    return const DatabaseCipherProbe(true);
  } on Object catch (error) {
    return DatabaseCipherProbe(false, failure: error);
  } finally {
    database?.close();
  }
}

DatabaseCipherProbe _canReadEncryptedDatabase(
  String path,
  String keyHex, {
  bool recoverJournal = false,
}) {
  sqlite.Database? database;
  try {
    database = sqlite.sqlite3.open(
      path,
      mode: recoverJournal
          ? sqlite.OpenMode.readWrite
          : sqlite.OpenMode.readOnly,
    );
    unlockSqlCipherDatabase(database, keyHex);
    return const DatabaseCipherProbe(true);
  } on Object catch (error) {
    return DatabaseCipherProbe(false, failure: error);
  } finally {
    database?.close();
  }
}

bool _isEncryptedDatabaseIntactAtPath(String path, String keyHex) {
  sqlite.Database? database;
  try {
    database = sqlite.sqlite3.open(path, mode: sqlite.OpenMode.readOnly);
    unlockSqlCipherDatabase(database, keyHex);
    return _passesQuickCheck(database);
  } on Object {
    return false;
  } finally {
    database?.close();
  }
}

bool _isPlaintextDatabaseIntactAtPath(String path) {
  sqlite.Database? database;
  try {
    database = sqlite.sqlite3.open(path, mode: sqlite.OpenMode.readOnly);
    return _passesQuickCheck(database);
  } on Object {
    return false;
  } finally {
    database?.close();
  }
}

bool _passesQuickCheck(sqlite.Database database) {
  final rows = database.select('PRAGMA quick_check');
  return rows.length == 1 && rows.single.columnAt(0) == 'ok';
}

void _exportEncryptedCopy(
  String plaintextSourcePath,
  String encryptedDestinationPath,
  String keyHex,
) {
  _withExportSource(plaintextSourcePath, (source) {
    _requireCipher(source);
    source.select('SELECT count(*) FROM sqlite_schema');
    source.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    source.select('PRAGMA journal_mode = DELETE');

    final destinationPath = _quotedSqlString(encryptedDestinationPath);
    source.execute(
      'ATTACH DATABASE $destinationPath AS encrypted KEY "x\'$keyHex\'"',
    );
    _exportAttachedDatabase(source, 'encrypted');
  });
}

void _exportEncryptedSnapshot(
  String encryptedSourcePath,
  String encryptedDestinationPath,
  String keyHex,
) {
  _withExportSource(encryptedSourcePath, (source) {
    unlockSqlCipherDatabase(source, keyHex);
    final destinationPath = _quotedSqlString(encryptedDestinationPath);
    source.execute(
      'ATTACH DATABASE $destinationPath AS snapshot KEY "x\'$keyHex\'"',
    );
    _exportAttachedDatabase(source, 'snapshot');
  });
}

void _exportPlaintextCopy(
  String encryptedSourcePath,
  String plaintextDestinationPath,
  String keyHex,
) {
  _withExportSource(encryptedSourcePath, (source) {
    unlockSqlCipherDatabase(source, keyHex);
    final destinationPath = _quotedSqlString(plaintextDestinationPath);
    source.execute("ATTACH DATABASE $destinationPath AS plaintext KEY ''");
    _exportAttachedDatabase(source, 'plaintext');
  });
}

void _withExportSource(
  String path,
  void Function(sqlite.Database source) export,
) {
  final source = sqlite.sqlite3.open(path);
  try {
    export(source);
  } on Object catch (error, stack) {
    try {
      source.close();
    } on Object catch (closeError) {
      Error.throwWithStackTrace(
        _exportCleanupFailure(error, closeFailure: closeError),
        stack,
      );
    }
    Error.throwWithStackTrace(error, stack);
  }
  source.close();
}

void _exportAttachedDatabase(sqlite.Database source, String destination) {
  try {
    // sqlcipher_export executes schema and data writes separately. Keep them
    // and the destination version in one durable transaction.
    source.execute('BEGIN DEFERRED');
    source.select("SELECT sqlcipher_export('$destination')");
    final version = source.select('PRAGMA main.user_version').first.columnAt(0);
    source.execute('PRAGMA $destination.user_version = $version');
    source.execute('COMMIT');
  } on Object catch (error, stack) {
    try {
      if (!source.autocommit) source.execute('ROLLBACK');
    } on Object catch (rollbackError) {
      final failure = _exportCleanupFailure(
        error,
        rollbackFailure: rollbackError,
      );
      _detachAfterExportFailure(source, destination, failure, stack);
      Error.throwWithStackTrace(failure, stack);
    }
    _detachAfterExportFailure(source, destination, error, stack);
    Error.throwWithStackTrace(error, stack);
  }
  source.execute('DETACH DATABASE $destination');
}

void _detachAfterExportFailure(
  sqlite.Database source,
  String destination,
  Object error,
  StackTrace stack,
) {
  try {
    source.execute('DETACH DATABASE $destination');
  } on Object catch (detachError) {
    Error.throwWithStackTrace(
      _exportCleanupFailure(error, detachFailure: detachError),
      stack,
    );
  }
}

DatabaseEncryptionException _exportCleanupFailure(
  Object error, {
  Object? rollbackFailure,
  Object? detachFailure,
  Object? closeFailure,
}) {
  final previous = error is DatabaseEncryptionException ? error : null;
  return DatabaseEncryptionException(
    'Database export failed and native cleanup also failed',
    reason: DatabaseEncryptionReason.exportCleanupFailed,
    cause: previous?.cause ?? error,
    rollbackFailure: rollbackFailure ?? previous?.rollbackFailure,
    detachFailure: detachFailure ?? previous?.detachFailure,
    closeFailure: closeFailure ?? previous?.closeFailure,
  );
}

void _requireCipher(sqlite.Database database) {
  final version = database.select('PRAGMA cipher_version');
  if (version.isEmpty || version.first.columnAt(0).toString().isEmpty) {
    throw const DatabaseEncryptionException(
      'SQLCipher is unavailable',
      reason: DatabaseEncryptionReason.cipherUnavailable,
    );
  }
}

/// Creates and recovers account-scoped encrypted local databases.
final class DatabaseEncryptionManager {
  /// Recovery may have no guest file. Any existing file must be readable,
  /// even when it is too short to contain the SQLite header.
  static Future<bool> hasPlaintextHeader(File file) async {
    try {
      return await _readPlaintextHeader(file);
      // log-hygiene: ignore absence is normal, recovery reports other failures
    } on PathNotFoundException {
      return false;
    }
  }

  DatabaseEncryptionManager({
    DatabaseEncryptionKeyStore? keyStore,
    DatabaseCipherDriver? driver,
    Random? random,
    DatabaseKeyDurability? durability,
  }) : _keyStore = keyStore ?? SecureDatabaseEncryptionKeyStore(),
       _driver = driver ?? const SqlCipherDatabaseDriver(),
       _random = random ?? Random.secure(),
       _durability = durability ?? DatabaseKeyDurability();

  static final instance = DatabaseEncryptionManager();
  static Future<void> _preparationTail = Future<void>.value();

  final DatabaseEncryptionKeyStore _keyStore;
  final DatabaseCipherDriver _driver;
  final Random _random;
  final DatabaseKeyDurability _durability;
  // A failed commit can leave a readable key in plugin memory. Retry must
  // commit that same key before allowing any database to be created.
  final _pendingDurability = <LocalDataIdentity>{};

  Future<String?> readKey(LocalDataIdentity identity, {File? file}) async {
    final facts = file == null
        ? <String, LogValue>{'identityKind': LogValue.name(identity.kind)}
        : await _databaseFacts(file, identity);
    AppLogger.instance.event(
      LogEvents.storageDatabaseKeyReadStarted,
      fields: facts,
    );
    String? key;
    try {
      key = await _keyStore.read(identity);
    } on Object catch (error, stack) {
      final failure = DatabaseEncryptionException(
        'The database key store could not be read',
        reason: DatabaseEncryptionReason.keyStoreUnreadable,
        cause: error,
        identity: identity,
      );
      AppLogger.instance.event(
        LogEvents.storageDatabaseKeyReadFailed,
        fields: {...facts, 'keyPresence': LogValue.token('unreadable')},
        error: failure,
        stackTrace: stack,
      );
      Error.throwWithStackTrace(failure, stack);
    }
    AppLogger.instance.event(
      LogEvents.storageDatabaseKeyReadOk,
      fields: {
        ...facts,
        'keyPresence': LogValue.token(key == null ? 'absent' : 'present'),
      },
    );
    try {
      if (key != null) _validateKey(key);
    } on DatabaseEncryptionException catch (error, stack) {
      Error.throwWithStackTrace(error.forIdentity(identity), stack);
    }
    return key;
  }

  /// Escrows the raw malformed value before retiring its active slot.
  /// On retry, an absent active slot is valid only with a verified escrow.
  Future<void> setAsideMalformedKey(
    LocalDataIdentity identity,
    String timestamp, {
    Future<void> Function(String step)? afterStep,
  }) async {
    final store = _keyStore;
    if (store is! DatabaseEncryptionSetAsideKeyStore) {
      throw StateError('Key store has no set-aside support');
    }
    final escrow = store as DatabaseEncryptionSetAsideKeyStore;
    final active = await store.read(identity);
    var saved = await escrow.readSetAside(identity, timestamp);
    if (active == null && saved == null) {
      throw StateError('Malformed key escrow is missing');
    }
    if (active != null) {
      if (_keyPattern.hasMatch(active) || (saved != null && saved != active)) {
        throw StateError('Active key changed during set-aside');
      }
      if (saved == null) {
        await escrow.writeSetAside(identity, timestamp, active);
        await afterStep?.call('key_copied');
      }
    }
    if (!await _durability.flush()) {
      throw StateError('Key escrow durability unconfirmed');
    }
    saved = await escrow.readSetAside(identity, timestamp);
    if (saved == null || (active != null && saved != active)) {
      throw StateError('Key escrow verification failed');
    }
    await afterStep?.call('key_verified');
    if (active != null) await store.delete(identity);
    await afterStep?.call('active_key_retired');
    if (!await _durability.flush() || await store.read(identity) != null) {
      throw StateError('Active key retirement unconfirmed');
    }
    _pendingDurability.remove(identity);
    await afterStep?.call('key_retirement_committed');
  }

  Future<void> deleteKey(LocalDataIdentity identity) async {
    await _keyStore.delete(identity);
    if (await _keyStore.read(identity) != null) {
      throw const DatabaseEncryptionException(
        'The database encryption key could not be deleted',
        reason: DatabaseEncryptionReason.keyDeleteFailed,
      );
    }
  }

  Future<String> prepare(
    File file,
    LocalDataIdentity identity, {
    String? existingKey,
  }) {
    return _serialized(() async {
      final watch = Stopwatch()..start();
      final facts = await _databaseFacts(file, identity);
      AppLogger.instance.event(
        LogEvents.storageDatabaseKeyPrepareStarted,
        fields: facts,
      );
      try {
        final key = await () async {
          await _driver.ensureAvailable();
          var key = existingKey ?? await readKey(identity, file: file);
          if (key != null) {
            _validateKey(key);
            // A cold process has no in-memory pending set. Reconfirm surviving
            // key bytes before allowing a new database to depend on them.
            if (_durability.isRequired &&
                (!await file.exists() || await file.length() == 0)) {
              _pendingDurability.add(identity);
            }
            await _flushPendingKey(identity, key);
          }

          if (key == null &&
              await _hasDatabaseRecoveryArtifacts(file) &&
              (!await _hasPlaintextHeader(file) ||
                  await _hasDatabaseGenerationArtifacts(
                    File('${file.path}.encryption-staging'),
                  ) ||
                  await _hasDatabaseGenerationArtifacts(
                    File('${file.path}.encryption-rollback'),
                  ))) {
            throw const DatabaseEncryptionException(
              'Database recovery files require the missing device key',
              reason: DatabaseEncryptionReason.missingKey,
            );
          }
          await _recoverInterruptedMigration(file, key);
          if (!await file.exists() || await file.length() == 0) {
            key ??= await _createAndPersistKey(identity);
            return key;
          }

          final encryptedProbe = key == null
              ? null
              : await _probeEncrypted(file, key);
          if (encryptedProbe?.readable == true) {
            return key!;
          }

          final plaintextProbe = await _probePlaintext(file);
          if (!plaintextProbe.readable) {
            throw DatabaseEncryptionException(
              key == null
                  ? 'The local database is encrypted but its device key is unavailable'
                  : 'The local database could not be decrypted with its device key',
              reason: key == null
                  ? DatabaseEncryptionReason.missingKey
                  : DatabaseEncryptionReason.decryptFailed,
              cause: encryptedProbe?.failure ?? plaintextProbe.failure,
              sqliteCode:
                  encryptedProbe?.sqliteCode ?? plaintextProbe.sqliteCode,
              sqliteExtendedCode:
                  encryptedProbe?.sqliteExtendedCode ??
                  plaintextProbe.sqliteExtendedCode,
            );
          }

          if (key == null) {
            key = await _createAndPersistKey(identity);
          } else if (_durability.isRequired) {
            // Migration creates ciphertext even though the main file is not
            // empty. A surviving key needs the same durable confirmation.
            _pendingDurability.add(identity);
            await _flushPendingKey(identity, key);
          }
          await _migratePlaintext(file, key);
          return key;
        }();
        AppLogger.instance.event(
          LogEvents.storageDatabaseKeyPrepareOk,
          fields: {...facts, 'elapsedMs': LogValue.elapsed(watch.elapsed)},
        );
        return key;
      } on Object catch (error, stack) {
        final failure = error is DatabaseEncryptionException
            ? error.forIdentity(identity)
            : error;
        AppLogger.instance.event(
          LogEvents.storageDatabaseKeyPrepareFailed,
          fields: {
            ...facts,
            'elapsedMs': LogValue.elapsed(watch.elapsed),
            // The typed exception carries its code in the logger's envelope.
            // Keep the field budget available for SQLite and recovery facts.
            if (error is! DatabaseEncryptionException)
              'errorCode': LogValue.errorCode(
                AppErrorCode.databaseEncryptionFailed,
              ),
            if (error is DatabaseEncryptionException &&
                const {
                  DatabaseEncryptionReason.missingKey,
                  DatabaseEncryptionReason.malformedKey,
                  DatabaseEncryptionReason.decryptFailed,
                }.contains(error.reason)) ...{
              'recoveryDisposition': LogValue.token('preserved'),
              'emptinessProof': LogValue.token('unavailable'),
            },
          },
          error: failure,
          stackTrace: stack,
        );
        Error.throwWithStackTrace(failure, stack);
      }
    });
  }

  Future<DatabaseCipherProbe> _probeEncrypted(File file, String key) async {
    final driver = _driver;
    if (driver is! SqlCipherDatabaseDriver) {
      return DatabaseCipherProbe(await driver.canReadEncrypted(file, key));
    }
    final probe = await driver.probeEncrypted(file, key);
    if (probe.sqliteExtendedCode !=
            sqlite.SqlExtendedError.SQLITE_READONLY_ROLLBACK ||
        await _hasPlaintextHeader(file)) {
      return probe;
    }
    return _recoverHotJournal(
      probe,
      () => driver._recoverEncryptedJournal(file, key),
      plaintext: false,
    );
  }

  Future<DatabaseCipherProbe> _recoverHotJournal(
    DatabaseCipherProbe probe,
    Future<DatabaseCipherProbe> Function() recover, {
    required bool plaintext,
  }) async {
    // A read-only probe cannot recover an interrupted transaction. This is
    // evidence of a hot journal, not of a missing key. Let SQLite recover its
    // own journal without replacing the database or generating another key.
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.storageDatabaseJournalRecoveryStarted,
      fields: {
        'reason': LogValue.token(
          plaintext ? 'plaintext_hot_rollback_journal' : 'hot_rollback_journal',
        ),
        'sqliteCode': LogValue.number(probe.sqliteCode!),
        'sqliteExtendedCode': LogValue.number(probe.sqliteExtendedCode!),
      },
    );
    final recovered = await recover();
    if (!recovered.readable) {
      final failure = DatabaseEncryptionException(
        'The interrupted database transaction could not be recovered',
        reason: DatabaseEncryptionReason.decryptFailed,
        cause: recovered.failure,
        sqliteCode: recovered.sqliteCode,
        sqliteExtendedCode: recovered.sqliteExtendedCode,
      );
      AppLogger.instance.event(
        LogEvents.storageDatabaseJournalRecoveryFailed,
        fields: {
          'reason': LogValue.token('journal_recovery_failed'),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
        error: failure,
      );
      throw failure;
    }
    AppLogger.instance.event(
      LogEvents.storageDatabaseJournalRecoveryOk,
      fields: {'elapsedMs': LogValue.elapsed(watch.elapsed)},
    );
    return recovered;
  }

  Future<DatabaseCipherProbe> _probePlaintext(File file) async {
    final driver = _driver;
    if (driver is! SqlCipherDatabaseDriver) {
      return DatabaseCipherProbe(await driver.canReadPlaintext(file));
    }
    final probe = await driver.probePlaintext(file);
    if (probe.sqliteExtendedCode !=
            sqlite.SqlExtendedError.SQLITE_READONLY_ROLLBACK ||
        !await _hasPlaintextHeader(file)) {
      return probe;
    }
    return _recoverHotJournal(
      probe,
      () => driver._recoverPlaintextJournal(file),
      plaintext: true,
    );
  }

  static Future<T> _serialized<T>(Future<T> Function() operation) {
    final predecessor = _preparationTail;
    final release = Completer<void>();
    _preparationTail = release.future;
    return () async {
      await predecessor;
      try {
        return await operation();
      } finally {
        release.complete();
      }
    }();
  }

  Future<void> createPortableSnapshot(
    File source,
    File destination,
    LocalDataIdentity identity,
  ) async {
    final key = await readKey(identity);
    if (key == null) {
      throw const DatabaseEncryptionException(
        'The database encryption key is unavailable',
        reason: DatabaseEncryptionReason.missingKey,
      );
    }
    await _driver.ensureAvailable();
    await destination.parent.create(recursive: true);
    final token = '$pid-${DateTime.now().microsecondsSinceEpoch}';
    final staged = File('${destination.path}.snapshot-staging-$token');
    try {
      await _driver.exportPlaintextCopy(source, staged, key);
      if (await destination.exists()) await destination.delete();
      await staged.rename(destination.path);
    } finally {
      await _deleteIfPresent(staged);
    }
  }

  Future<void> createEncryptedSnapshot(
    File source,
    File destination,
    LocalDataIdentity identity,
  ) async {
    final key = await readKey(identity);
    if (key == null) {
      throw const DatabaseEncryptionException(
        'The database encryption key is unavailable',
        reason: DatabaseEncryptionReason.missingKey,
      );
    }
    await _driver.ensureAvailable();
    await destination.parent.create(recursive: true);
    final token = '$pid-${DateTime.now().microsecondsSinceEpoch}';
    final staged = File('${destination.path}.snapshot-staging-$token');
    try {
      await _driver.exportEncryptedSnapshot(source, staged, key);
      if (await destination.exists()) await destination.delete();
      await staged.rename(destination.path);
    } finally {
      await _deleteIfPresent(staged);
    }
  }

  Future<String> createEncryptedCopy(
    File plaintextSource,
    File encryptedDestination,
    LocalDataIdentity identity,
  ) async {
    final key = await readKey(identity);
    if (key == null) {
      throw const DatabaseEncryptionException(
        'The database encryption key is unavailable',
        reason: DatabaseEncryptionReason.missingKey,
      );
    }
    await _driver.ensureAvailable();
    await encryptedDestination.parent.create(recursive: true);
    await _driver.exportEncryptedCopy(
      plaintextSource,
      encryptedDestination,
      key,
    );
    return key;
  }

  Future<bool> canReadEncrypted(File file, String keyHex) async {
    await _driver.ensureAvailable();
    return _driver.canReadEncrypted(file, keyHex);
  }

  Future<void> _recoverInterruptedMigration(File file, String? key) async {
    final staged = File('${file.path}.encryption-staging');
    final rollback = File('${file.path}.encryption-rollback');
    final canonicalExists = await file.exists();
    final rollbackExists = await rollback.exists();
    final stagedExists = await staged.exists();

    if (rollbackExists) {
      if (!canonicalExists) {
        await rollback.rename(file.path);
        await _deleteIfPresent(staged);
        return;
      }

      if (key != null && await _driver.canReadEncrypted(file, key)) {
        await _deleteIfPresent(rollback);
        await _deleteIfPresent(staged);
        return;
      }

      if (key == null) {
        throw const DatabaseEncryptionException(
          'Database migration recovery requires the missing device key',
          reason: DatabaseEncryptionReason.missingKey,
        );
      }

      await _deleteIfPresent(file);
      await rollback.rename(file.path);
      await _deleteIfPresent(staged);
      return;
    }

    if (!stagedExists) return;
    if (canonicalExists) {
      await _deleteIfPresent(staged);
      return;
    }
    if (key != null && await _driver.canReadEncrypted(staged, key)) {
      await staged.rename(file.path);
      return;
    }
    throw const DatabaseEncryptionException(
      'Database migration recovery state is incomplete',
      reason: DatabaseEncryptionReason.migrationIncomplete,
    );
  }

  Future<void> _migratePlaintext(File file, String keyHex) async {
    final staged = File('${file.path}.encryption-staging');
    final rollback = File('${file.path}.encryption-rollback');
    await _deleteIfPresent(staged);
    if (await rollback.exists()) {
      throw const DatabaseEncryptionException(
        'Database migration recovery state is ambiguous',
        reason: DatabaseEncryptionReason.migrationIncomplete,
      );
    }

    await _driver.exportEncryptedCopy(file, staged, keyHex);
    await file.rename(rollback.path);
    try {
      await _deleteSidecars(file);
      await staged.rename(file.path);
      if (!await _driver.canReadEncrypted(file, keyHex)) {
        throw const DatabaseEncryptionException(
          'The installed encrypted database failed validation',
          reason: DatabaseEncryptionReason.validationFailed,
        );
      }
      await _deleteIfPresent(rollback);
    } on Object {
      await _deleteIfPresent(file);
      if (await rollback.exists()) await rollback.rename(file.path);
      await _deleteIfPresent(staged);
      rethrow;
    }
  }

  Future<String> _createAndPersistKey(LocalDataIdentity identity) async {
    final bytes = List<int>.generate(32, (_) => _random.nextInt(256));
    final key = bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    if (_durability.isRequired) _pendingDurability.add(identity);
    try {
      try {
        await _keyStore.write(identity, key);
      } on Object catch (error) {
        throw DatabaseEncryptionException(
          'The database key store could not be written',
          reason: DatabaseEncryptionReason.keyWriteFailed,
          cause: error,
        );
      }
      if (await readKey(identity) != key) {
        throw const DatabaseEncryptionException(
          'The database encryption key could not be persisted',
          reason: DatabaseEncryptionReason.keyNotDurable,
        );
      }
    } on Object catch (error, stack) {
      AppLogger.instance.event(
        LogEvents.storageDatabaseKeyDurabilityFailed,
        error: error,
        stackTrace: stack,
      );
      rethrow;
    }
    await _flushPendingKey(identity, key);
    return key;
  }

  Future<void> _flushPendingKey(
    LocalDataIdentity identity,
    String expectedKey,
  ) async {
    if (!_pendingDurability.contains(identity)) return;
    final watch = Stopwatch()..start();
    AppLogger.instance.event(LogEvents.storageDatabaseKeyDurabilityStarted);
    try {
      if (!await _durability.flush()) {
        throw const DatabaseEncryptionException(
          'The database key did not reach durable storage',
          reason: DatabaseEncryptionReason.keyNotDurable,
        );
      }
      if (await readKey(identity) != expectedKey) {
        throw const DatabaseEncryptionException(
          'The database key changed during durable verification',
          reason: DatabaseEncryptionReason.keyNotDurable,
        );
      }
    } on Object catch (error, stack) {
      final failure = error is DatabaseEncryptionException
          ? error
          : DatabaseEncryptionException(
              'The database key durability channel is unavailable',
              reason: DatabaseEncryptionReason.keyNotDurable,
              cause: error,
            );
      AppLogger.instance.event(
        LogEvents.storageDatabaseKeyDurabilityFailed,
        fields: {'elapsedMs': LogValue.elapsed(watch.elapsed)},
        error: failure,
        stackTrace: stack,
      );
      Error.throwWithStackTrace(failure, stack);
    }
    _pendingDurability.remove(identity);
    AppLogger.instance.event(
      LogEvents.storageDatabaseKeyDurabilityOk,
      fields: {'elapsedMs': LogValue.elapsed(watch.elapsed)},
    );
  }
}

void _validateKey(String keyHex) {
  if (!_keyPattern.hasMatch(keyHex)) {
    throw const DatabaseEncryptionException(
      'The database encryption key is malformed',
      reason: DatabaseEncryptionReason.malformedKey,
    );
  }
}

String _quotedSqlString(String value) => "'${value.replaceAll("'", "''")}'";

Future<bool> _hasPlaintextHeader(File file) async {
  if (!await file.exists() || await file.length() < _sqliteHeader.length) {
    return false;
  }
  return _readPlaintextHeader(file);
}

Future<bool> _readPlaintextHeader(File file) async {
  final handle = await file.open();
  try {
    final bytes = await handle.read(_sqliteHeader.length);
    return String.fromCharCodes(bytes) == _sqliteHeader;
  } finally {
    await handle.close();
  }
}

Future<bool> _hasDatabaseRecoveryArtifacts(File file) async {
  // An empty or missing main file does not prove an empty partition: committed
  // content may survive only in a sidecar or an interrupted migration copy.
  for (final generation in const [
    '',
    '.encryption-staging',
    '.encryption-rollback',
  ]) {
    if (await _hasDatabaseGenerationArtifacts(
      File('${file.path}$generation'),
      includeMain: generation.isNotEmpty,
    )) {
      return true;
    }
  }
  return false;
}

Future<bool> _hasDatabaseGenerationArtifacts(
  File file, {
  bool includeMain = true,
}) async {
  for (final suffix in const ['', '-wal', '-shm', '-journal']) {
    if (suffix.isEmpty && !includeMain) continue;
    if (await File('${file.path}$suffix').exists()) return true;
  }
  return false;
}

Future<void> _deleteSidecars(File file) async {
  for (final suffix in const ['-wal', '-shm', '-journal']) {
    await _deleteIfPresent(File('${file.path}$suffix'));
  }
}

Future<void> _deleteIfPresent(File file) async {
  if (await file.exists()) await file.delete();
}

Future<void> _flush(File file) async {
  final normalized = File(p.normalize(file.absolute.path));
  final handle = await normalized.open(mode: FileMode.append);
  try {
    await handle.flush();
  } finally {
    await handle.close();
  }
}

Future<Map<String, LogValue>> _databaseFacts(
  File file,
  LocalDataIdentity identity,
) async {
  final exists = await file.exists();
  return {
    'identityKind': LogValue.name(identity.kind),
    'databaseExists': LogValue.flag(exists),
    'databaseBytes': LogValue.count(exists ? await file.length() : 0),
    'walPresent': LogValue.flag(await File('${file.path}-wal').exists()),
    'shmPresent': LogValue.flag(await File('${file.path}-shm').exists()),
    'journalPresent': LogValue.flag(
      await File('${file.path}-journal').exists(),
    ),
    'stagingPresent': LogValue.flag(
      await _hasDatabaseGenerationArtifacts(
        File('${file.path}.encryption-staging'),
      ),
    ),
    'rollbackPresent': LogValue.flag(
      await _hasDatabaseGenerationArtifacts(
        File('${file.path}.encryption-rollback'),
      ),
    ),
  };
}
