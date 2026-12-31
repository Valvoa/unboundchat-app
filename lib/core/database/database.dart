// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:isolate';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/drift.dart';
// DatabaseConnection accepts a custom stream store whose type drift does not
// export; only its close is overridden (see _CutoverStreamQueryStore).
// ignore: implementation_imports
import 'package:drift/src/runtime/executor/stream_queries.dart';
import 'package:drift/isolate.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite;

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../errors/exceptions.dart';
import '../local_data/local_data_identity.dart';
import '../utils/app_directories.dart';
import 'built_in_prompts.dart';
import 'database_encryption.dart';
import 'database_indexes.dart';
import 'database_open_outcome.dart';
import 'local_file_cleanup.dart';
import 'hermes_unread_index.dart';
import 'database_work_isolate.dart';
import 'migrations/backfills.dart';
import 'migrations/repairs.dart';
import 'migrations/migration_steps.dart';
import 'migrations/migration_v50.dart';
import 'migrations/migration_v54.dart';
import 'restore_open_guard.dart';
import 'schema_migration_errors.dart';
import 'tables.dart';

export 'migrations/backfills.dart';
export 'migrations/repairs.dart';

part 'database.g.dart';

/// Database file name
const String _databaseFileName = 'chatapp.sqlite';
const String _authenticatedDatabaseFilePrefix = 'chatapp.account.';

enum DatabaseRestoreRecoveryState {
  previousDatabaseAvailable,
  recoveryBlocked,
  recoveryOutcomeUnknown,
}

/// A staged database failed restore validation or installation.
class DatabaseRestoreException with LoggableError implements Exception {
  const DatabaseRestoreException(
    this.message, {
    required this.recoveryState,
    this.rollbackFailureStage,
    this.rollbackFailure,
  });

  final String message;
  final DatabaseRestoreRecoveryState recoveryState;
  final String? rollbackFailureStage;
  final Object? rollbackFailure;

  bool get canResumePreviousDatabase =>
      recoveryState == DatabaseRestoreRecoveryState.previousDatabaseAvailable;

  @override
  String get errorCode => switch (recoveryState) {
    DatabaseRestoreRecoveryState.previousDatabaseAvailable =>
      AppErrorCode.databaseRestorePreviousDatabaseAvailable,
    DatabaseRestoreRecoveryState.recoveryBlocked =>
      AppErrorCode.databaseRestoreRecoveryUnavailable,
    DatabaseRestoreRecoveryState.recoveryOutcomeUnknown =>
      AppErrorCode.databaseRestoreRecoveryOutcomeUnknown,
  };

  @override
  Map<String, LogValue> get fields => {
    'recoveryState': LogValue.name(recoveryState),
    'canResumePreviousDatabase': LogValue.flag(canResumePreviousDatabase),
    if (rollbackFailureStage != null)
      'rollbackFailureStage': LogValue.token(rollbackFailureStage!),
    if (rollbackFailure != null)
      'rollbackFailureType': LogValue.errorType(rollbackFailure),
  };

  @override
  String toString() => 'DatabaseRestoreException: $message';
}

/// Durable restore milestones exposed only so focused tests can simulate a
/// process terminating immediately after each filesystem transition.
enum DatabaseRestoreCrashPoint {
  prepared,
  liveFilesMoved,
  rollbackReady,
  replacementPublished,
  installed,
}

enum _DatabaseRestorePhase { prepared, rollbackReady, installed }

enum _CustomIndexGroup {
  hermes,
  conversationList,
  agentRuntime,
  agentRuntimeV2,
  agentTrace,
  // Separate: very old databases can reach v57 without a projects table.
  agentRuntimeV2Projects,
  // Separate: v58 creates them before its reconciliation on a v57 upgrade.
  workspaceRevisionLegacy,
  agentArtifactRevision,
  project,
  connector,
  agentMemory,
}

final class _DatabaseRestoreJournal {
  const _DatabaseRestoreJournal({
    required this.sequence,
    required this.phase,
    this.salt,
  });

  final int sequence;
  final _DatabaseRestorePhase phase;

  /// Tells the installed database from any other in its place.
  final String? salt;
}

final class _DatabaseRestoreJournalRead {
  const _DatabaseRestoreJournalRead({
    required this.record,
    required this.hasStateFiles,
  });

  final _DatabaseRestoreJournal? record;
  final bool hasStateFiles;
}

final class _DatabaseRestoreFiles {
  _DatabaseRestoreFiles(File canonical)
    : canonical = File(p.normalize(canonical.absolute.path)),
      staged = File('${p.normalize(canonical.absolute.path)}.restore-staged'),
      rollback = File(
        '${p.normalize(canonical.absolute.path)}.restore-rollback',
      ),
      journalSlots = List<File>.unmodifiable([
        File('${p.normalize(canonical.absolute.path)}.restore-journal.0'),
        File('${p.normalize(canonical.absolute.path)}.restore-journal.1'),
      ]);

  final File canonical;
  final File staged;
  final File rollback;
  final List<File> journalSlots;

  Iterable<File> get rollbackSidecars sync* {
    for (final suffix in const ['-wal', '-shm', '-journal']) {
      yield File('${rollback.path}$suffix');
    }
  }

  Iterable<File> get canonicalSidecars sync* {
    for (final suffix in const ['-wal', '-shm', '-journal']) {
      yield File('${canonical.path}$suffix');
    }
  }
}

/// Immutable byte ownership proof. SHM is a disposable SQLite coordination file;
/// durable database, WAL and rollback-journal bytes remain separately owned.
final class DatabaseRestoreFileProof {
  const DatabaseRestoreFileProof({
    required this.main,
    this.wal,
    this.journal,
    this.lowerJournalSequence,
  });
  final String main;
  final String? wal;
  final String? journal;
  final int? lowerJournalSequence;

  Map<String, Object?> toJson() => {
    'main': main,
    'wal': wal,
    'journal': journal,
    'lowerJournalSequence': lowerJournalSequence,
  };

  factory DatabaseRestoreFileProof.fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        value.length != 4 ||
        (value['lowerJournalSequence'] != null &&
            (value['lowerJournalSequence'] is! int ||
                (value['lowerJournalSequence'] as int) < 0)) ||
        value['main'] is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(value['main'] as String) ||
        ['wal', 'journal'].any(
          (key) =>
              value[key] != null &&
              (value[key] is! String ||
                  !RegExp(r'^[0-9a-f]{64}$').hasMatch(value[key] as String)),
        )) {
      throw const FormatException('Invalid restore byte proof');
    }
    return DatabaseRestoreFileProof(
      main: value['main'] as String,
      wal: value['wal'] as String?,
      journal: value['journal'] as String?,
      lowerJournalSequence: value['lowerJournalSequence'] as int?,
    );
  }

  bool sameBytes(DatabaseRestoreFileProof other) =>
      main == other.main && wal == other.wal && journal == other.journal;
}

// Drift's terminateAll acknowledgement can precede server native close.
// This executor owns the actual SQLite handle and acknowledges its real close;
// the parent additionally waits for this exact worker's physical isolate exit.
final class _RestoreAcknowledgedExecutor extends QueryExecutor {
  _RestoreAcknowledgedExecutor(this._delegate, this._connection, this._receipt);
  final QueryExecutor _delegate;
  final sqlite.Database _connection;
  final SendPort _receipt;
  @override
  SqlDialect get dialect => _delegate.dialect;
  @override
  Future<bool> ensureOpen(QueryExecutorUser user) => _delegate.ensureOpen(user);
  @override
  Future<List<Map<String, Object?>>> runSelect(
    String sql,
    List<Object?> args,
  ) => _delegate.runSelect(sql, args);
  @override
  Future<int> runInsert(String sql, List<Object?> args) =>
      _delegate.runInsert(sql, args);
  @override
  Future<int> runUpdate(String sql, List<Object?> args) =>
      _delegate.runUpdate(sql, args);
  @override
  Future<int> runDelete(String sql, List<Object?> args) =>
      _delegate.runDelete(sql, args);
  @override
  Future<void> runCustom(String sql, [List<Object?>? args]) =>
      _delegate.runCustom(sql, args);
  @override
  Future<void> runBatched(BatchedStatements statements) =>
      _delegate.runBatched(statements);
  @override
  TransactionExecutor beginTransaction() => _delegate.beginTransaction();
  @override
  QueryExecutor beginExclusive() => _delegate.beginExclusive();
  @override
  Future<void> close() async {
    try {
      await _delegate.close();
      // Explicit handle ownership also covers failure before ensureOpen: a
      // lazy executor's close can be a no-op despite an already-open handle.
      _connection.close();
      _receipt.send(true);
    } catch (error) {
      _receipt.send(false);
      rethrow;
    }
  }
}

// The worker receives only immutable sendable fields, never a parent ref/port.
final class _RestoreWorkerArguments {
  const _RestoreWorkerArguments(
    this.path,
    this.key,
    this.receipt,
    this.readOnly,
    this.enableMigrations,
  );
  final String path;
  final String? key;
  final SendPort receipt;
  final bool readOnly;
  final bool enableMigrations;
}

void _startOwnedRestoreWorker(_RestoreWorkerArguments args) {
  sqlite.Database? ownedConnection;
  try {
    final connection = ownedConnection = sqlite.sqlite3.open(
      args.path,
      mode: args.readOnly
          ? sqlite.OpenMode.readOnly
          : sqlite.OpenMode.readWrite,
    );
    if (args.key != null) unlockSqlCipherDatabase(connection, args.key!);
    final worker = DriftIsolate.inCurrent(
      () => _RestoreAcknowledgedExecutor(
        NativeDatabase.opened(
          connection,
          closeUnderlyingOnClose: false,
          enableMigrations: args.enableMigrations,
        ),
        connection,
        args.receipt,
      ),
      killIsolateWhenDone: true,
    );
    args.receipt.send(worker.connectPort);
  } on Object {
    try {
      ownedConnection?.close();
      // Startup failed, but its absent/actually closed handle is settled.
      args.receipt.send(true);
    } on Object {
      args.receipt.send(false);
      rethrow;
    }
    rethrow;
  }
}

final class _RestoreWorkerStartupFailure implements Exception {
  const _RestoreWorkerStartupFailure(this.nativeCloseProved);
  final bool nativeCloseProved;
}

final class _JoinedRestoreWorker {
  _JoinedRestoreWorker(
    this.worker,
    this.receipt,
    this.nativeExited,
    this.invalidateCloseProof,
  );
  final DriftIsolate worker;
  final ReceivePort receipt;
  final Future<bool> nativeExited;
  final bool Function()? invalidateCloseProof;

  static Future<_JoinedRestoreWorker> spawn(
    File file,
    String? key, {
    bool readOnly = false,
    bool enableMigrations = false,
    bool Function()? invalidateCloseProof,
  }) async {
    final receipt = ReceivePort('owned restore native retirement');
    final exited = Completer<bool>();
    final ready = Completer<DriftIsolate>();
    var acknowledged = false;
    var failed = false;
    receipt.listen((message) {
      if (message is SendPort && !ready.isCompleted) {
        ready.complete(DriftIsolate.fromConnectPort(message, serialize: false));
      }
      if (message is bool) acknowledged = message;
      if (message is List) failed = true; // Never surface raw native errors.
      if (message == null && !exited.isCompleted) {
        exited.complete(acknowledged && !failed);
      }
    });
    final args = _RestoreWorkerArguments(
      file.path,
      key,
      receipt.sendPort,
      readOnly,
      enableMigrations,
    );
    try {
      await Isolate.spawn(
        _startOwnedRestoreWorker,
        args,
        onExit: receipt.sendPort,
        onError: receipt.sendPort,
      );
      final worker = await Future.any([
        ready.future,
        exited.future.then<DriftIsolate>(
          (_) => throw _RestoreWorkerStartupFailure(acknowledged),
        ),
      ]);
      return _JoinedRestoreWorker(
        worker,
        receipt,
        exited.future,
        invalidateCloseProof,
      );
    } catch (error) {
      receipt.close();
      rethrow;
    }
  }

  Future<void> close(AppDatabase? database) async {
    try {
      if (database == null) {
        await worker.shutdownAll();
      } else {
        await database.close();
      }
    } finally {
      // A close RPC returning is not native retirement. Missing/failed close
      // acknowledgement or abnormal exit remains explicit recovery debt.
      final closed = await nativeExited;
      receipt.close();
      // A test adapter can lose a real receipt, never invent successful close.
      if (!closed || (invalidateCloseProof?.call() ?? false)) {
        throw StateError('Restore native close could not be proved');
      }
    }
  }
}

final class _DatabaseRestoreCrashInterruption implements Exception {
  const _DatabaseRestoreCrashInterruption(this.cause);

  final Object cause;
}

final class _RestoreValidationResult {
  const _RestoreValidationResult({
    required this.integrityPassed,
    required this.foreignKeysPassed,
    required this.schemaVersion,
    required this.hasRequiredTables,
  });

  final bool integrityPassed;
  final bool foreignKeysPassed;
  final int schemaVersion;
  final bool hasRequiredTables;
}

// An app update can separate publication from recovery. Check the version
// without migrating either copy until recovery has chosen which one to keep.
bool _supportsRestoreSchema(Object? version, bool requireCurrentSchema) =>
    version is int &&
    version > 0 &&
    version <= AppDatabase.currentSchemaVersion &&
    (!requireCurrentSchema || version == AppDatabase.currentSchemaVersion);

bool _hasRestoreTables(sqlite.Database database) {
  final tables = database
      .select("SELECT name FROM sqlite_schema WHERE type = 'table'")
      .map((row) => row.columnAt(0) as String)
      .toSet();
  return tables.containsAll(const {'conversations', 'messages'});
}

_RestoreValidationResult _validateRestoreCandidateInWorker(
  String path,
  String? encryptionKeyHex,
  bool requireCurrentSchema,
) {
  sqlite.Database? database;
  try {
    database = sqlite.sqlite3.open(path, mode: sqlite.OpenMode.readOnly);
    if (encryptionKeyHex != null) {
      unlockSqlCipherDatabase(database, encryptionKeyHex);
    }

    final quickCheck = database.select('PRAGMA quick_check');
    if (quickCheck.isEmpty ||
        quickCheck.any((row) => row.columnAt(0) != 'ok')) {
      return const _RestoreValidationResult(
        integrityPassed: false,
        foreignKeysPassed: false,
        schemaVersion: -1,
        hasRequiredTables: false,
      );
    }

    if (database.select('PRAGMA foreign_key_check').isNotEmpty) {
      return const _RestoreValidationResult(
        integrityPassed: true,
        foreignKeysPassed: false,
        schemaVersion: -1,
        hasRequiredTables: false,
      );
    }

    final version =
        database.select('PRAGMA user_version').single.columnAt(0) as int;
    if (!_supportsRestoreSchema(version, requireCurrentSchema)) {
      return _RestoreValidationResult(
        integrityPassed: true,
        foreignKeysPassed: true,
        schemaVersion: version,
        hasRequiredTables: false,
      );
    }

    return _RestoreValidationResult(
      integrityPassed: true,
      foreignKeysPassed: true,
      schemaVersion: version,
      hasRequiredTables: _hasRestoreTables(database),
    );
  } finally {
    database?.close();
  }
}

/// What a database in its final place says about itself. Only [lost] proves
/// that it is gone. A busy file, a failed read or any other doubt is [unknown]
/// and never leads to a deletion.
enum _PublishedDatabase {
  current,
  older,
  lost,
  unknown;

  bool get isWhole => this == current || this == older;
}

_PublishedDatabase _inspectPublishedDatabaseInWorker(
  String path,
  String? keyHex,
  bool requireEncryption,
  bool requireCurrentSchema,
) {
  final found = _readPublishedDatabase(path, keyHex, requireCurrentSchema);
  if (keyHex == null || requireEncryption || found != _PublishedDatabase.lost) {
    return found;
  }
  final plain = _readPublishedDatabase(path, null, requireCurrentSchema);
  return plain.isWhole ? plain : found;
}

_PublishedDatabase _readPublishedDatabase(
  String path,
  String? keyHex,
  bool requireCurrentSchema, {
  bool undoesInterruptedWrite = false,
}) {
  sqlite.Database? database;
  try {
    final file = File(path);
    if (!file.existsSync() || file.lengthSync() == 0) {
      return _PublishedDatabase.lost;
    }
    database = sqlite.sqlite3.open(
      path,
      mode: undoesInterruptedWrite
          ? sqlite.OpenMode.readWrite
          : sqlite.OpenMode.readOnly,
    );
    if (keyHex != null) unlockSqlCipherDatabase(database, keyHex);
    final check = database
        .select('PRAGMA quick_check')
        .map((row) => row.columnAt(0))
        .join('\n');
    if (check != 'ok') {
      return quickCheckProvesDamage(check)
          ? _PublishedDatabase.lost
          : _PublishedDatabase.unknown;
    }
    final version = database.select('PRAGMA user_version').single.columnAt(0);
    if (database.select('PRAGMA foreign_key_check').isNotEmpty ||
        !_supportsRestoreSchema(version, requireCurrentSchema) ||
        !_hasRestoreTables(database)) {
      return _PublishedDatabase.unknown;
    }
    return version == AppDatabase.currentSchemaVersion
        ? _PublishedDatabase.current
        : _PublishedDatabase.older;
  } on sqlite.SqliteException catch (error) {
    // SQLITE_READONLY_ROLLBACK: a write was cut off, and only a connection that
    // may write can undo it.
    if (error.extendedResultCode == 776 && !undoesInterruptedWrite) {
      database?.close();
      database = null;
      return _readPublishedDatabase(
        path,
        keyHex,
        requireCurrentSchema,
        undoesInterruptedWrite: true,
      );
    }
    return const {11, 26}.contains(error.resultCode)
        ? _PublishedDatabase.lost
        : _PublishedDatabase.unknown;
  } on Object {
    return _PublishedDatabase.unknown;
  } finally {
    database?.close();
  }
}

/// SQLite reports a page it could not read as a finding, not as an error. The
/// cipher then refuses every later page with code 1, whatever the first cause
/// was, so that code alone proves nothing.
@visibleForTesting
bool quickCheckProvesDamage(String findings) {
  final codes = RegExp(
    r'error code[ =](\d+)',
  ).allMatches(findings).map((match) => int.parse(match[1]!) & 0xff).toSet();
  return codes.isEmpty ||
      codes.contains(11) && codes.difference(const {1, 11, 26}).isEmpty;
}

Future<void> _copyPlaintextSnapshotInWorker(
  String sourcePath,
  String stagedPath,
) async {
  sqlite.Database? sourceDatabase;
  sqlite.Database? stagedDatabase;
  try {
    sourceDatabase = sqlite.sqlite3.open(
      sourcePath,
      mode: sqlite.OpenMode.readOnly,
    );
    stagedDatabase = sqlite.sqlite3.open(stagedPath);
    await sourceDatabase.backup(stagedDatabase, nPage: -1).drain<void>();
    stagedDatabase.close();
    stagedDatabase = null;
    sourceDatabase.close();
    sourceDatabase = null;
  } finally {
    stagedDatabase?.close();
    sourceDatabase?.close();
  }
}

@DriftDatabase(
  tables: [
    Folders,
    SystemPrompts,
    Conversations,
    ConversationPreferences,
    SshTargets,
    SshChatGrants,
    Messages,
    Attachments,
    Citations,
    SearchImages,
    SyncQueue,
    SyncState,
    SubscriptionCache,
    WorkspaceOwners,
    ToolData,
    CostEvents,
    Projects,
    AgentRuns,
    AgentPermissionPauses,
    AgentRunSteps,
    AgentWorkspaceFiles,
    AgentArtifactRevisions,
    AgentRunSources,
    AgentSkillRecipes,
    AgentMemories,
    ProjectFiles,
    ProjectFileRevisions,
    ConnectorAccounts,
    ConnectorItems,
    ConnectorSyncCursors,
    LegacyMigrationStash,
    ConversationListStates,
    HermesConversationMutations,
    HermesGatewayAccounts,
    HermesChannelBindings,
    HermesMessageBindings,
    HermesMessageTombstones,
    HermesMessageRichStates,
    HermesMessagePromptStates,
    HermesOutboxItems,
    HermesHistoryGaps,
    HermesMediaAssets,
    HermesMessageMedia,
    PrivateFileObjects,
    PrivateFileReferences,
    PrivateFileOperations,
    PrivateFileLeases,
    AgentTraceRecords,
    AgentSessions,
    AgentSessionMessages,
    AgentSkills,
    AgentSkillFiles,
    AgentSkillVersions,
    AgentLearningJobs,
    Tasks,
    WorkspaceFiles,
    WorkspaceFileRevisions,
    AgentScheduleJobs,
    AgentScheduleOccurrences,
    AgentScheduledDeliveries,
    AppDataMigrations,
    RuntimeV2SyncAliases,
    RuntimeV2FileCleanupIntents,
    LocalFileCleanupIntents,
    ConversationReadCursors,
    WorkspacePublicationStages,
    SyncGenerationReconciliations,
  ],
)
class AppDatabase extends _$AppDatabase with DatabaseOpenOutcome {
  // A failed close receipt is not permission for another owner to delete or
  // reuse that candidate. Physical process retirement ends this in-process
  // fence; a fresh process then uses the existing restore reconciliation.
  static final Set<String> _restoreNativeCloseDebts = <String>{};

  /// Invalidates an actual native-close and isolate-exit receipt in tests.
  /// Each preparation worker captures this adapter; it cannot invent proof.
  @visibleForTesting
  static bool Function()? invalidateRestoreNativeCloseProofForTesting;

  /// Whether this fixture root contains candidate close debt that forbids its
  /// removal until the owning process physically retires.
  @visibleForTesting
  static bool hasRestoreNativeCloseDebtWithinForTesting(Directory directory) {
    final root = p.normalize(directory.absolute.path);
    return _restoreNativeCloseDebts.any(
      (path) => path == root || p.isWithin(root, path),
    );
  }

  static void _requireSettledRestoreCandidate(File candidate) {
    if (_restoreNativeCloseDebts.contains(
      p.normalize(candidate.absolute.path),
    )) {
      throw const DatabaseRestoreException(
        'Restore candidate native close could not be proved',
        recoveryState: DatabaseRestoreRecoveryState.recoveryOutcomeUnknown,
      );
    }
  }

  static Future<void> _closePreparedRestoreWorker(
    _JoinedRestoreWorker worker,
    AppDatabase? database,
    File candidate,
  ) async {
    try {
      await worker.close(database);
    } on Object catch (error) {
      _restoreNativeCloseDebts.add(p.normalize(candidate.absolute.path));
      throw DatabaseRestoreException(
        'Restore candidate native close could not be proved',
        recoveryState: DatabaseRestoreRecoveryState.recoveryOutcomeUnknown,
        rollbackFailureStage: 'candidate_native_close',
        rollbackFailure: error,
      );
    }
  }

  static Future<_JoinedRestoreWorker> _spawnPreparedRestoreWorker(
    File candidate,
    String? encryptionKeyHex,
  ) async {
    _requireSettledRestoreCandidate(candidate);
    try {
      return await _JoinedRestoreWorker.spawn(
        candidate,
        encryptionKeyHex,
        enableMigrations: true,
        invalidateCloseProof: invalidateRestoreNativeCloseProofForTesting,
      );
    } on _RestoreWorkerStartupFailure catch (error) {
      if (!error.nativeCloseProved) {
        _restoreNativeCloseDebts.add(p.normalize(candidate.absolute.path));
      }
      throw DatabaseRestoreException(
        'Restore candidate worker could not be opened safely',
        recoveryState: error.nativeCloseProved
            ? DatabaseRestoreRecoveryState.previousDatabaseAvailable
            : DatabaseRestoreRecoveryState.recoveryOutcomeUnknown,
        rollbackFailureStage: 'candidate_worker_start',
        rollbackFailure: error,
      );
    }
  }

  static final _inProcessInstalledRestores =
      <String, ({LocalDataIdentity? identity, String salt})>{};

  /// The random salt that starts every encrypted database. Later writes keep
  /// it, and a database created anew at the same path gets another one.
  static Future<String> _databaseSalt(File file) async =>
      base64Encode(await file.openRead(0, 16).expand((part) => part).toList());

  /// Whether [file] is not the database [journal] installed, or lost its first
  /// bytes. Nothing tells which, so that proves no loss either.
  static Future<bool> _isAnotherDatabase(
    File file,
    _DatabaseRestoreJournal journal,
  ) async {
    if (journal.salt == null || !await file.exists()) return false;
    final salt = await _databaseSalt(file);
    return salt.isNotEmpty && salt != journal.salt;
  }

  AppDatabase({LocalDataIdentity identity = const LocalDataIdentity.guest()})
    : localDataIdentity = identity,
      _beforeRestoreInstall = null,
      _beforeRestoreRollback = null,
      _afterRestoreCrashPoint = null,
      _databaseFileOverride = null,
      _usesManagedEncryption = true,
      _reclaimsLocalFilesOnOpen = true,
      super(
        _withCutoverStreams(RestoreGuard(identity, _openConnection(identity))),
      );
  @visibleForTesting
  AppDatabase.unencryptedForTesting({
    LocalDataIdentity identity = const LocalDataIdentity.guest(),
  }) : localDataIdentity = identity,
       _beforeRestoreInstall = null,
       _beforeRestoreRollback = null,
       _afterRestoreCrashPoint = null,
       _databaseFileOverride = null,
       _usesManagedEncryption = false,
       _reclaimsLocalFilesOnOpen = true,
       super(_withCutoverStreams(_openUnencryptedConnection(identity)));

  /// Constructor for testing with a custom executor (e.g. in-memory DB).
  AppDatabase.forTesting(
    QueryExecutor e, {
    this.localDataIdentity = const LocalDataIdentity.guest(),
    void Function()? beforeRestoreInstall,
    void Function()? beforeRestoreRollback,
    void Function(DatabaseRestoreCrashPoint)? afterRestoreCrashPoint,
    File? databaseFileOverride,
  }) : _beforeRestoreInstall = beforeRestoreInstall,
       _beforeRestoreRollback = beforeRestoreRollback,
       _afterRestoreCrashPoint = afterRestoreCrashPoint,
       _usesManagedEncryption = false,
       _reclaimsLocalFilesOnOpen = false,
       _databaseFileOverride = databaseFileOverride,
       super(_withCutoverStreams(e));

  final LocalDataIdentity localDataIdentity;
  final void Function()? _beforeRestoreInstall;
  final void Function()? _beforeRestoreRollback;
  final void Function(DatabaseRestoreCrashPoint)? _afterRestoreCrashPoint;
  final File? _databaseFileOverride;
  final bool _usesManagedEncryption;
  // Detached restore/backup/custom executors never acquire native authority.
  final bool _reclaimsLocalFilesOnOpen;

  static final Object _transactionOwnersKey = Object();

  /// Native retirement must wait for the caller's outermost SQL commit.
  /// Zone ownership also covers nested transactions on another database.
  bool get isInsideTransaction =>
      (Zone.current[_transactionOwnersKey] as Set<AppDatabase>?)?.contains(
        this,
      ) ??
      false;

  @override
  Future<T> transaction<T>(
    Future<T> Function() action, {
    bool requireNew = false,
  }) {
    final parents = Zone.current[_transactionOwnersKey] as Set<AppDatabase>?;
    return super.transaction(
      () => runZoned(
        action,
        zoneValues: {
          _transactionOwnersKey: {...?parents, this},
        },
      ),
      requireNew: requireNew,
    );
  }

  /// Get the database file path
  /// On Windows: %APPDATA%\UnboundChat\data\chatapp.sqlite
  /// On mobile: App-specific internal storage
  static Future<File> getDatabaseFile({
    LocalDataIdentity identity = const LocalDataIdentity.guest(),
  }) async {
    final dbFolder = await AppDirectories.getDatabaseDirectory();
    final fileName = identity.isGuest
        ? _databaseFileName
        : '$_authenticatedDatabaseFilePrefix${identity.namespace}.sqlite';
    return File(p.join(dbFolder.path, fileName));
  }

  /// Get the database file path as string
  static Future<String> getDatabasePath({
    LocalDataIdentity identity = const LocalDataIdentity.guest(),
  }) async {
    final file = await getDatabaseFile(identity: identity);
    return file.path;
  }

  static Future<void> deleteEncryptionKey(LocalDataIdentity identity) =>
      DatabaseEncryptionManager.instance.deleteKey(identity);

  static Future<bool> reconcilePendingEncryptedRestore(
    File databaseFile,
    LocalDataIdentity identity, {
    bool preserveInstalledRollback = false,
    bool preserveOlderInstall = false,
    bool restoreIsOnRecord = false,
  }) async {
    if (!await databaseFile.exists() ||
        await _hasPlaintextSqliteHeader(databaseFile)) {
      return reconcilePendingRestore(
        databaseFile,
        preserveInstalledRollback: preserveInstalledRollback,
        preserveOlderInstall: preserveOlderInstall,
        restoreIsOnRecord: restoreIsOnRecord,
        requireEncryption: true,
      );
    }
    final encryptionKey = await DatabaseEncryptionManager.instance.readKey(
      identity,
    );
    return reconcilePendingRestore(
      databaseFile,
      preserveInstalledRollback: preserveInstalledRollback,
      preserveOlderInstall: preserveOlderInstall,
      restoreIsOnRecord: restoreIsOnRecord,
      encryptionKeyHex: encryptionKey,
      requireEncryption: true,
    );
  }

  /// Resolve the file captured by this immutable database instance.
  Future<File> resolveDatabaseFile() async =>
      _databaseFileOverride ??
      await getDatabaseFile(identity: localDataIdentity);

  /// Reconciles a durable replacement journal before the canonical database is
  /// handed to Drift. All artifact names are fixed derivations of [databaseFile];
  /// journal contents never supply filesystem paths. With [restoreIsOnRecord]
  /// only the installed database itself may be in place. Returns true when
  /// [preserveOlderInstall] deferred cleanup of a validated older installation
  /// so the caller can settle it together with the backup journal.
  static Future<bool> reconcilePendingRestore(
    File databaseFile, {
    bool preserveInstalledRollback = false,
    bool preserveOlderInstall = false,
    bool restoreIsOnRecord = false,
    String? encryptionKeyHex,
    bool requireEncryption = false,
  }) async {
    final files = _DatabaseRestoreFiles(databaseFile);
    _requireSettledRestoreCandidate(files.canonical);
    _requireSettledRestoreCandidate(files.staged);
    final journalRead = await _readRestoreJournal(files);
    final journal = journalRead.record;
    final canonicalExists = await files.canonical.exists();
    final rollbackExists = await files.rollback.exists();
    final stagedExists = await files.staged.exists();
    final rollbackSidecarsExist = await _anyExists(files.rollbackSidecars);

    if (journal == null) {
      if (rollbackExists) {
        if (canonicalExists) {
          throw const DatabaseRestoreException(
            'Database recovery state is ambiguous',
            recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
          );
        }
        await _restoreRollback(files);
        await _deleteRequired(files.staged);
        await _clearRestoreJournal(files);
        return false;
      }
      if (rollbackSidecarsExist ||
          (!canonicalExists && stagedExists) ||
          (journalRead.hasStateFiles && !canonicalExists)) {
        throw const DatabaseRestoreException(
          'Database recovery state is incomplete',
          recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
        );
      }
      // Media cleanup can outlive both lower slots. The recorded pair still
      // needs the same no-replay decision as one with an installed receipt.
      if (preserveOlderInstall && restoreIsOnRecord && canonicalExists) {
        final installed = await _inspectPublishedDatabase(
          files.canonical,
          encryptionKeyHex,
          requireEncryption,
        );
        if (!installed.isWhole) {
          throw const DatabaseRestoreException(
            'The committed database failed recovery validation',
            recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
          );
        }
        if (installed == _PublishedDatabase.older) return true;
      }
      if (canonicalExists && stagedExists) {
        await _deleteRequired(files.staged);
      }
      if (canonicalExists && journalRead.hasStateFiles) {
        await _clearRestoreJournal(files);
      }
      return false;
    }

    switch (journal.phase) {
      case _DatabaseRestorePhase.prepared:
      case _DatabaseRestorePhase.rollbackReady:
        if (restoreIsOnRecord && canonicalExists && rollbackExists) {
          // A torn installed receipt can reveal the earlier rollbackReady slot.
          // It cannot authorize replacing a database already committed above.
          throw const DatabaseRestoreException(
            'The restore receipts disagree about installation',
            recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
          );
        }
        if (rollbackExists) {
          await _restoreRollback(files);
        } else if (!canonicalExists || rollbackSidecarsExist) {
          throw const DatabaseRestoreException(
            'The previous database cannot be recovered safely',
            recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
          );
        }
        await _deleteRequired(files.staged);
        await _clearRestoreJournal(files);
        return false;
      case _DatabaseRestorePhase.installed:
        // The restore that installed this file still runs here. Only its own
        // failure path puts the previous database back, so it reports that.
        Future<void> revert() => hasInProcessInstalledRestore(files.canonical)
            ? throw const DatabaseRestoreException(
                'The installed database failed its check',
                recoveryState:
                    DatabaseRestoreRecoveryState.previousDatabaseAvailable,
              )
            : _restoreRollback(files);
        final installed = await _inspectPublishedDatabase(
          files.canonical,
          encryptionKeyHex,
          requireEncryption,
        );
        final isAnother = await _isAnotherDatabase(files.canonical, journal);
        if (!canonicalExists) {
          if (!rollbackExists) {
            throw const DatabaseRestoreException(
              'The installed database and recovery copy are unavailable',
              recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
            );
          }
          await revert();
        } else if (requireEncryption &&
            encryptionKeyHex == null &&
            !await _hasPlaintextSqliteHeader(files.canonical)) {
          throw const DatabaseRestoreException(
            'Database recovery requires the missing device encryption key',
            recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
          );
        } else if (installed == _PublishedDatabase.lost &&
            !isAnother &&
            await _isCurrentDatabase(
              files.rollback,
              encryptionKeyHex: encryptionKeyHex,
              requireEncryption: requireEncryption,
            )) {
          // The same key opens the previous one, so it is no wrong key either.
          await revert();
        } else if (!installed.isWhole ||
            // Without a recovery copy and a recorded success, the previous
            // database may be back in place already.
            isAnother && (rollbackExists || restoreIsOnRecord)) {
          throw const DatabaseRestoreException(
            'The installed database failed recovery validation',
            recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
          );
        } else {
          if (preserveOlderInstall && installed == _PublishedDatabase.older) {
            return true;
          }
          if (preserveInstalledRollback && rollbackExists) return false;
          await _deleteRequired(files.rollback);
          for (final sidecar in files.rollbackSidecars) {
            await _deleteRequired(sidecar);
          }
        }
        await _deleteRequired(files.staged);
        await _clearRestoreJournal(files);
        return false;
    }
  }

  /// Decides whether each replacement stays. Its caller asks before it records
  /// that the restore worked. A refusal keeps the recovery copy, so the caller
  /// can put the previous database back and report the failure.
  static Future<void> requireValidInProcessInstalledRestores() async {
    for (final MapEntry(key: path, value: (:identity, salt: _))
        in _inProcessInstalledRestores.entries.toList(growable: false)) {
      if (!await _isCurrentDatabase(
        File(path),
        encryptionKeyHex: identity == null
            ? null
            : await DatabaseEncryptionManager.instance.readKey(identity),
        requireEncryption: identity != null,
      )) {
        throw const DatabaseRestoreException(
          'The installed database failed its last check',
          recoveryState: DatabaseRestoreRecoveryState.previousDatabaseAvailable,
        );
      }
    }
  }

  /// Deletes the recovery copies of replacements that
  /// [requireValidInProcessInstalledRestores] accepted. It never puts one back:
  /// the restore is recorded by now. Cleanup failure is safe and retried on
  /// next open.
  static Future<bool> finalizeInProcessInstalledRestores() async {
    var complete = true;
    for (final entry in _inProcessInstalledRestores.entries.toList(
      growable: false,
    )) {
      try {
        final files = _DatabaseRestoreFiles(File(entry.key));
        if (await _databaseSalt(files.canonical) != entry.value.salt) {
          throw StateError('The installed database is missing');
        }
        for (final file in [
          files.rollback,
          ...files.rollbackSidecars,
          files.staged,
        ]) {
          await _deleteRequired(file);
        }
        await _clearRestoreJournal(files);
        _inProcessInstalledRestores.remove(entry.key);
      } on Object {
        complete = false;
      }
    }
    return complete;
  }

  /// Rolls back a retained installed candidate after paired media validation
  /// fails on restart. The backup journal and closed-partition barrier own this.
  static Future<void> rollbackPreservedInstalledRestore(
    File databaseFile,
    LocalDataIdentity identity,
  ) async {
    final expected = await getDatabaseFile(identity: identity);
    if (p.normalize(databaseFile.absolute.path) !=
        p.normalize(expected.absolute.path)) {
      throw const DatabaseRestoreException(
        'Paired restore database identity mismatch',
        recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
      );
    }
    final files = _DatabaseRestoreFiles(databaseFile);
    final journal = (await _readRestoreJournal(files)).record;
    if (journal?.phase != _DatabaseRestorePhase.installed ||
        !await files.rollback.exists()) {
      throw const DatabaseRestoreException(
        'Paired restore rollback is unavailable',
        recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
      );
    }
    final key = await _pairedRestoreKey(identity);
    if (!await _isCurrentDatabase(
      files.rollback,
      encryptionKeyHex: key,
      requireEncryption: identity.isAuthenticated,
    )) {
      throw const DatabaseRestoreException(
        'Paired restore rollback failed validation',
        recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
      );
    }
    await _rollbackInProcessInstalledRestore(files);
  }

  /// Whether the installed database is provably lost while the previous one is
  /// whole. The same key has to open the previous one, so a wrong key is never
  /// taken for a loss. Then also removes what SQLite left beside a missing
  /// database: it would be applied to the previous one.
  static Future<bool> settleLostInstalledRestore(
    File databaseFile,
    LocalDataIdentity identity,
  ) async {
    final files = _DatabaseRestoreFiles(databaseFile);
    final journal = (await _readRestoreJournal(files)).record;
    if (journal?.phase != _DatabaseRestorePhase.installed ||
        await _isAnotherDatabase(files.canonical, journal!)) {
      return false;
    }
    final key = await _pairedRestoreKey(identity);
    if (await _inspectPublishedDatabase(files.canonical, key, true) !=
            _PublishedDatabase.lost ||
        !await _isCurrentDatabase(
          files.rollback,
          encryptionKeyHex: key,
          requireEncryption: true,
        )) {
      return false;
    }
    if (!await files.canonical.exists()) {
      for (final sidecar in files.canonicalSidecars) {
        await _deleteRequired(sidecar);
      }
    }
    return true;
  }

  /// Undoes a write to the installed database that the last stop cut off, as
  /// SQLite does at any open. The checks of recovery only read and cannot.
  static Future<void> undoInterruptedWrite(
    File databaseFile,
    LocalDataIdentity identity,
  ) async {
    if (!await File('${databaseFile.path}-journal').exists()) return;
    await _inspectPublishedDatabase(
      databaseFile,
      await _pairedRestoreKey(identity),
      identity.isAuthenticated,
    );
  }

  /// Whether a restore still keeps the previous database beside the new one.
  static Future<bool> keepsPreviousDatabase(File databaseFile) =>
      _DatabaseRestoreFiles(databaseFile).rollback.exists();

  static Future<String?> _pairedRestoreKey(LocalDataIdentity identity) =>
      DatabaseEncryptionManager.instance.readKey(identity);

  static Future<void> _requireRestorePartition(
    File file,
    LocalDataIdentity identity,
  ) async {
    final expected = await getDatabaseFile(identity: identity);
    if (p.normalize(file.absolute.path) !=
        p.normalize(expected.absolute.path)) {
      throw const DatabaseRestoreException(
        'Restore partition mismatch',
        recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
      );
    }
  }

  static Future<String?> _restoreFileDigest(File file) async =>
      await file.exists()
      ? (await sha256.bind(file.openRead()).first).toString()
      : null;

  static Future<DatabaseRestoreFileProof> captureRestoreFileProof(
    File file,
  ) async {
    final main = await _restoreFileDigest(file);
    if (main == null) {
      throw const FileSystemException('Restore database unavailable');
    }
    return DatabaseRestoreFileProof(
      main: main,
      wal: await _restoreFileDigest(File('${file.path}-wal')),
      journal: await _restoreFileDigest(File('${file.path}-journal')),
      lowerJournalSequence: (await _readRestoreJournal(
        _DatabaseRestoreFiles(file),
      )).record?.sequence,
    );
  }

  static Future<T> inspectJoinedRestoreFile<T>(
    File file,
    LocalDataIdentity identity,
    Future<T> Function(AppDatabase) inspect,
  ) async {
    String? key;
    if (!await _hasPlaintextSqliteHeader(file)) {
      key = await DatabaseEncryptionManager.instance.readKey(identity);
      if (key == null) {
        throw const DatabaseEncryptionException(
          'Restore inspection key unavailable',
          reason: DatabaseEncryptionReason.missingKey,
        );
      }
    } else if (identity.isAuthenticated) {
      throw const DatabaseEncryptionException(
        'Restore inspection is not encrypted',
        reason: DatabaseEncryptionReason.plaintextRejected,
      );
    }
    final worker = await _JoinedRestoreWorker.spawn(file, key, readOnly: true);
    _RestoreValidationDatabase? database;
    try {
      database = _RestoreValidationDatabase(
        await worker.worker.connect(singleClientMode: true),
      );
      return await inspect(database);
    } finally {
      await worker.close(database);
    }
  }

  /// Read-only supported-old validation never relabels or migrates an original.
  static Future<void> validateRetainedRestoreOriginal(
    File file,
    LocalDataIdentity identity,
  ) async {
    if (identity.isAuthenticated && await _hasPlaintextSqliteHeader(file)) {
      throw const DatabaseEncryptionException(
        'Retained original is not encrypted',
        reason: DatabaseEncryptionReason.plaintextRejected,
      );
    }
    await inspectJoinedRestoreFile(file, identity, (db) async {
      final version = (await db.customSelect('PRAGMA user_version').getSingle())
          .read<int>('user_version');
      final check = await db.customSelect('PRAGMA quick_check').get();
      if (version < 1 ||
          version > currentSchemaVersion ||
          check.length != 1 ||
          check.single.data.values.single != 'ok' ||
          (await db.customSelect('PRAGMA foreign_key_check').get())
              .isNotEmpty ||
          !await db.tableExists('messages') ||
          !await db.tableExists('conversations')) {
        throw const DatabaseRestoreException(
          'Retained original failed validation',
          recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
        );
      }
    });
  }

  /// Null means no proved original. Unknown or corrupt originals are not
  /// silently converted into absent originals and must retain recovery debt.
  static Future<DatabaseRestoreFileProof?> inspectPreservedInstalledRestore(
    File file,
    LocalDataIdentity identity,
  ) async {
    await _requireRestorePartition(file, identity);
    final files = _DatabaseRestoreFiles(file);
    final journal = (await _readRestoreJournal(files)).record;
    if (journal == null && !await files.rollback.exists()) return null;
    if (journal?.phase != _DatabaseRestorePhase.installed) {
      throw const DatabaseRestoreException(
        'Original restore ownership is unknown',
        recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
      );
    }
    if (!await files.rollback.exists()) return null;
    await validateRetainedRestoreOriginal(files.rollback, identity);
    final proof = await captureRestoreFileProof(files.rollback);
    return DatabaseRestoreFileProof(
      main: proof.main,
      wal: proof.wal,
      journal: proof.journal,
      lowerJournalSequence: journal!.sequence,
    );
  }

  /// Resumes the exact durable original even if a crash split its sidecars
  /// across the old and canonical names. Never adopts another file's bytes.
  static Future<void> rollbackOwnedInstalledRestore(
    File file,
    LocalDataIdentity identity,
    DatabaseRestoreFileProof original, {
    required void Function() requireClosedOwner,
    void Function(String phase)? afterActualPhase,
  }) async {
    requireClosedOwner();
    await _requireRestorePartition(file, identity);
    final files = _DatabaseRestoreFiles(file);
    final main = await _restoreFileDigest(files.rollback);
    if (main == null) {
      if (!(await captureRestoreFileProof(file)).sameBytes(original)) {
        throw const DatabaseRestoreException(
          'Restored original changed',
          recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
        );
      }
    } else {
      final journal = (await _readRestoreJournal(files)).record;
      if (main != original.main ||
          journal?.phase != _DatabaseRestorePhase.installed ||
          journal?.sequence != original.lowerJournalSequence) {
        throw const DatabaseRestoreException(
          'Retained original ownership changed',
          recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
        );
      }
      for (final entry in {
        '-wal': original.wal,
        '-journal': original.journal,
      }.entries) {
        final source = File('${files.rollback.path}${entry.key}');
        final destination = File('${file.path}${entry.key}');
        final sourceDigest = await _restoreFileDigest(source);
        final destinationDigest = await _restoreFileDigest(destination);
        if (entry.value == null) {
          if (sourceDigest != null) {
            throw const FormatException('Unexpected original sidecar');
          }
        } else if (sourceDigest != entry.value &&
            !(sourceDigest == null && destinationDigest == entry.value)) {
          throw const FormatException('Original sidecar changed');
        }
      }
      requireClosedOwner();
      await _deleteRequired(file);
      afterActualPhase?.call('canonicalRemoved');
      for (final entry in {
        '-wal': original.wal,
        '-journal': original.journal,
      }.entries) {
        final source = File('${files.rollback.path}${entry.key}');
        final destination = File('${file.path}${entry.key}');
        if (await source.exists()) {
          await _deleteRequired(destination);
          await source.rename(destination.path);
        } else if (entry.value == null) {
          await _deleteRequired(destination);
        }
      }
      await _deleteRequired(File('${file.path}-shm'));
      await _deleteRequired(File('${files.rollback.path}-shm'));
      afterActualPhase?.call('sidecarsRestored');
      await files.rollback.rename(file.path);
      await _flushFile(file);
      afterActualPhase?.call('mainRestored');
    }
    requireClosedOwner();
    if (!(await captureRestoreFileProof(file)).sameBytes(original)) {
      throw const FormatException('Original byte settlement changed');
    }
    await validateRetainedRestoreOriginal(file, identity);
    await _deleteRequired(files.staged);
    await _clearRestoreJournal(files);
    _inProcessInstalledRestores.remove(p.normalize(file.absolute.path));
  }

  /// Identity-keyed mutation of an already-owned, closed portable candidate.
  /// No normal opener, runtime seeds or lower restore reconciliation run here.
  /// The callback and approved migration ladder share one native transaction.
  static Future<T> editClosedRestoreCandidate<T>(
    File file,
    LocalDataIdentity identity,
    Future<T> Function(AppDatabase) edit, {
    required void Function() requireClosedOwner,
    void Function(String phase)? afterActualPhase,
  }) async {
    requireClosedOwner();
    await _requireRestorePartition(file, identity);
    String? key;
    if (!await _hasPlaintextSqliteHeader(file)) {
      key = await DatabaseEncryptionManager.instance.readKey(identity);
      if (key == null) {
        throw const DatabaseEncryptionException(
          'Restore key unavailable',
          reason: DatabaseEncryptionReason.missingKey,
        );
      }
    } else if (identity.isAuthenticated) {
      throw const DatabaseEncryptionException(
        'Owned restore candidate is not encrypted',
        reason: DatabaseEncryptionReason.plaintextRejected,
      );
    }
    final ownedKey = key;
    final worker = await _JoinedRestoreWorker.spawn(file, ownedKey);
    _RestoreValidationDatabase? database;
    late T result;
    try {
      database = _RestoreValidationDatabase(
        await worker.worker.connect(singleClientMode: true),
      );
      final db = database;
      final version = (await db.customSelect('PRAGMA user_version').getSingle())
          .read<int>('user_version');
      if (version < 1 || version > currentSchemaVersion) {
        throw const FormatException('Unsupported owned restore schema');
      }
      await db.customStatement('PRAGMA foreign_keys = OFF');
      if ((await db.customSelect('PRAGMA foreign_keys').getSingle()).read<int>(
            'foreign_keys',
          ) !=
          0) {
        throw StateError('Restore migration foreign keys remain active');
      }
      result = await db.transaction(() async {
        requireClosedOwner();
        if (version < currentSchemaVersion) {
          await db._runMigrationAtomically(
            db.createMigrator(),
            from: version,
            to: currentSchemaVersion,
          );
          await db.customStatement(
            'PRAGMA user_version = $currentSchemaVersion',
          );
        }
        final result = await edit(db);
        requireClosedOwner();
        if ((await db.customSelect('PRAGMA foreign_key_check').get())
            .isNotEmpty) {
          throw const FormatException('Owned restore foreign keys failed');
        }
        afterActualPhase?.call('beforeCommit');
        return result;
      });
      afterActualPhase?.call('committed');
      requireClosedOwner();
      final checkpoint = await db
          .customSelect('PRAGMA wal_checkpoint(TRUNCATE)')
          .getSingle();
      if (checkpoint.read<int>('busy') != 0 ||
          checkpoint.read<int>('log') != checkpoint.read<int>('checkpointed')) {
        throw StateError('Owned restore checkpoint did not settle');
      }
      afterActualPhase?.call('checkpointed');
    } finally {
      await worker.close(database);
    }
    afterActualPhase?.call('closed');
    requireClosedOwner();
    return result;
  }

  static bool hasInProcessInstalledRestore(File databaseFile) {
    return _inProcessInstalledRestores.containsKey(
      p.normalize(databaseFile.absolute.path),
    );
  }

  /// The same for an account, without resolving a path.
  static bool hasInstalledRestoreOf(LocalDataIdentity identity) =>
      _inProcessInstalledRestores.values.any((r) => r.identity == identity);

  /// Whether a failure may still put the previous database back.
  static bool restoreMayRevert = false;

  /// The last step before a restore records that it worked; from then on it only
  /// finishes. The checks before this one may have read a file that was already
  /// open and has since vanished from the disk or been emptied.
  static Future<void> beginInProcessRestoreCommit() async {
    for (final MapEntry(:key, :value)
        in _inProcessInstalledRestores.entries.toList(growable: false)) {
      if (await _databaseSalt(File(key)) != value.salt) {
        throw const DatabaseRestoreException(
          'The installed database is missing',
          recoveryState: DatabaseRestoreRecoveryState.previousDatabaseAvailable,
        );
      }
    }
    restoreMayRevert = false;
  }

  /// Records that a failed restore ends with the previous database, before any
  /// step that can fail or be cut off. The next start then finishes the return.
  static Future<void> abandonInProcessInstalledRestores() async {
    if (!restoreMayRevert) return;
    restoreMayRevert = false;
    try {
      for (final path in _inProcessInstalledRestores.keys.toList()) {
        final files = _DatabaseRestoreFiles(File(path));
        if (!await files.rollback.exists()) continue;
        await _writeRestoreJournal(files, _DatabaseRestorePhase.rollbackReady);
      }
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.backupRestoreDatabaseDegraded,
        fields: {'phase': LogValue.token('return_not_recorded')},
        error: error,
      );
    }
  }

  /// Restores every durable rollback retained by an in-process replacement.
  ///
  /// Database replacement sagas call this when provider-graph or transaction
  /// finalization fails before the replacement is committed.
  static Future<Set<String>> rollbackInProcessInstalledRestores({
    bool preserveRecoveryMarkers = false,
  }) async {
    final restoredPaths = <String>{};
    for (final entry in _inProcessInstalledRestores.entries.toList(
      growable: false,
    )) {
      restoredPaths.add(entry.key);
      await _rollbackInProcessInstalledRestore(
        _DatabaseRestoreFiles(File(entry.key)),
        preserveRecoveryMarker: preserveRecoveryMarkers,
      );
    }
    return restoredPaths;
  }

  static void clearInProcessInstalledRestoreMarkers(
    Iterable<String> databasePaths,
  ) {
    for (final path in databasePaths) {
      _inProcessInstalledRestores.remove(path);
    }
  }

  static Future<void> _rollbackInProcessInstalledRestore(
    _DatabaseRestoreFiles files, {
    bool preserveRecoveryMarker = false,
  }) async {
    await _restoreRollback(files);
    await _deleteRequired(files.staged);
    await _clearRestoreJournal(files);
    if (!preserveRecoveryMarker) {
      _inProcessInstalledRestores.remove(
        p.normalize(files.canonical.absolute.path),
      );
    }
  }

  static Future<_DatabaseRestoreJournalRead> _readRestoreJournal(
    _DatabaseRestoreFiles files,
  ) async {
    _DatabaseRestoreJournal? newest;
    var hasStateFiles = false;
    for (final slot in files.journalSlots) {
      final temporary = File('${slot.path}.tmp');
      if (await temporary.exists()) hasStateFiles = true;
      if (!await slot.exists()) continue;
      hasStateFiles = true;
      try {
        final decoded = jsonDecode(await slot.readAsString());
        if (decoded is! Map<String, dynamic>) continue;
        final version = decoded['version'];
        final sequence = decoded['sequence'];
        final phaseName = decoded['phase'];
        final integrity = decoded['integrity'];
        if (version != 1 ||
            sequence is! int ||
            sequence < 1 ||
            phaseName is! String ||
            integrity is! String) {
          continue;
        }
        final phase = _DatabaseRestorePhase.values
            .where((candidate) => candidate.name == phaseName)
            .firstOrNull;
        if (phase == null) continue;
        final salt = decoded['salt'] as String?;
        final payload = '$version|$sequence|$phaseName${salt ?? ''}';
        if (sha256.convert(utf8.encode(payload)).toString() != integrity) {
          continue;
        }
        if (newest == null || sequence > newest.sequence) {
          newest = _DatabaseRestoreJournal(
            sequence: sequence,
            phase: phase,
            salt: salt,
          );
        }
      } on FileSystemException {
        rethrow;
      } on Object {
        // A second valid slot remains authoritative after a torn state write.
      }
    }
    return _DatabaseRestoreJournalRead(
      record: newest,
      hasStateFiles: hasStateFiles,
    );
  }

  static Future<_DatabaseRestoreJournal> _writeRestoreJournal(
    _DatabaseRestoreFiles files,
    _DatabaseRestorePhase phase, {
    String? salt,
  }) async {
    final current = (await _readRestoreJournal(files)).record;
    final sequence = (current?.sequence ?? 0) + 1;
    final slot = files.journalSlots[sequence % files.journalSlots.length];
    final temporary = File('${slot.path}.tmp');
    final payload = '1|$sequence|${phase.name}${salt ?? ''}';
    final contents = jsonEncode({
      'version': 1,
      'sequence': sequence,
      'phase': phase.name,
      'salt': ?salt,
      'integrity': sha256.convert(utf8.encode(payload)).toString(),
    });
    await _deleteRequired(temporary);
    await temporary.writeAsString(contents, flush: true);
    await _deleteRequired(slot);
    await temporary.rename(slot.path);
    return _DatabaseRestoreJournal(sequence: sequence, phase: phase);
  }

  static Future<void> _clearRestoreJournal(_DatabaseRestoreFiles files) async {
    for (final slot in files.journalSlots) {
      await _deleteRequired(File('${slot.path}.tmp'));
      await _deleteRequired(slot);
    }
  }

  static Future<void> _restoreRollback(_DatabaseRestoreFiles files) async {
    if (!await files.rollback.exists()) {
      throw const DatabaseRestoreException(
        'The database recovery copy is unavailable',
        recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
      );
    }
    final canonicalSidecars = files.canonicalSidecars.toList();
    if (await files.canonical.exists()) {
      // The replacement was installed after every previous file had moved, so
      // these are its own. SQLite would apply them to the previous database.
      for (final sidecar in canonicalSidecars) {
        await _deleteRequired(sidecar);
      }
      await files.canonical.delete();
    }
    final rollbackSidecars = files.rollbackSidecars.toList();
    for (var index = 0; index < rollbackSidecars.length; index++) {
      final rollbackSidecar = rollbackSidecars[index];
      if (!await rollbackSidecar.exists()) continue;
      final canonicalSidecar = canonicalSidecars[index];
      if (await canonicalSidecar.exists()) {
        await canonicalSidecar.delete();
      }
      await rollbackSidecar.rename(canonicalSidecar.path);
    }
    await files.rollback.rename(files.canonical.path);
    await _flushFile(files.canonical);
  }

  // An older schema can be opened after recovery. It must never be the
  // evidence that authorizes replacing a different file during recovery.
  static Future<bool> _isCurrentDatabase(
    File file, {
    String? encryptionKeyHex,
    bool requireEncryption = false,
  }) async =>
      await _inspectPublishedDatabase(
        file,
        encryptionKeyHex,
        requireEncryption,
      ) ==
      _PublishedDatabase.current;

  static Future<_PublishedDatabase> _inspectPublishedDatabase(
    File file,
    String? encryptionKeyHex,
    bool requireEncryption,
  ) {
    final path = file.path;
    final requireCurrentSchema = hasInProcessInstalledRestore(file);
    return runDatabaseWork(
      () => _inspectPublishedDatabaseInWorker(
        path,
        encryptionKeyHex,
        requireEncryption,
        requireCurrentSchema,
      ),
    );
  }

  static Future<void> _flushFile(File file) async {
    final handle = await file.open(mode: FileMode.append);
    try {
      await handle.flush();
    } finally {
      await handle.close();
    }
  }

  static Future<bool> _anyExists(Iterable<File> files) async {
    for (final file in files) {
      if (await file.exists()) return true;
    }
    return false;
  }

  static Future<void> _deleteRequired(File file) async {
    if (await file.exists()) await file.delete();
  }

  /// Creates a transactionally consistent standalone snapshot of this live
  /// connection. SQLite's online VACUUM snapshot includes committed WAL pages
  /// without reading the mutable database files directly.
  Future<void> createConsistentSnapshot(File destination) async {
    if (_usesManagedEncryption) {
      await DatabaseEncryptionManager.instance.createPortableSnapshot(
        await resolveDatabaseFile(),
        destination,
        localDataIdentity,
      );
    } else {
      if (await destination.exists()) {
        await destination.delete();
      }
      await destination.parent.create(recursive: true);
      await customStatement('VACUUM INTO ?', [destination.path]);
    }
    await validateRestoreCandidate(destination, requireCurrentSchema: true);
  }

  /// Creates a durable recovery snapshot that remains encrypted at rest.
  ///
  /// Custom test executors retain the existing plaintext snapshot behavior.
  Future<void> createAtRestRecoverySnapshot(File destination) async {
    if (!_usesManagedEncryption) {
      await createConsistentSnapshot(destination);
      return;
    }
    await createEncryptedConsistentSnapshot(
      await resolveDatabaseFile(),
      destination,
      localDataIdentity,
      requireCurrentSchema: true,
    );
  }

  /// Copies an encrypted database to a standalone encrypted snapshot.
  static Future<void> createEncryptedConsistentSnapshot(
    File source,
    File destination,
    LocalDataIdentity identity, {
    bool requireCurrentSchema = false,
  }) async {
    await DatabaseEncryptionManager.instance.prepare(source, identity);
    await DatabaseEncryptionManager.instance.createEncryptedSnapshot(
      source,
      destination,
      identity,
    );
    await validateRestoreCandidate(
      destination,
      requireCurrentSchema: requireCurrentSchema,
      encryptedIdentity: identity,
    );
  }

  /// Creates a transactionally consistent snapshot of an existing database
  /// through a read-only connection. The source is never migrated or mutated,
  /// and committed WAL pages are included in the standalone destination.
  static Future<void> createReadOnlyConsistentSnapshot(
    File source,
    File destination, {
    LocalDataIdentity? encryptedIdentity,
  }) async {
    if (!await source.exists()) {
      throw const DatabaseRestoreException(
        'The source database does not exist',
        recoveryState: DatabaseRestoreRecoveryState.previousDatabaseAvailable,
      );
    }
    if (encryptedIdentity != null && !await _hasPlaintextSqliteHeader(source)) {
      final encryption = DatabaseEncryptionManager.instance;
      final key = await encryption.readKey(encryptedIdentity);
      if (key != null && await encryption.canReadEncrypted(source, key)) {
        await encryption.createPortableSnapshot(
          source,
          destination,
          encryptedIdentity,
        );
        await validateRestoreCandidate(destination);
        return;
      }
    }
    await destination.parent.create(recursive: true);
    final token = '$pid-${DateTime.now().microsecondsSinceEpoch}';
    final staged = File('${destination.path}.snapshot-staging-$token');
    final sourcePath = source.path;
    final stagedPath = staged.path;
    try {
      await runDatabaseWork(
        () => _copyPlaintextSnapshotInWorker(sourcePath, stagedPath),
      );

      await validateRestoreCandidate(staged);
      if (await destination.exists()) {
        await destination.delete();
      }
      await staged.rename(destination.path);
    } finally {
      if (await staged.exists()) {
        await staged.delete();
      }
    }
  }

  final _connectionResources = <Type, Object>{};

  /// Owns one lazily created buffer/service of each type per connection.
  /// Resources never cross account partitions or outlive native close.
  T connectionResource<T extends Object>(T Function() create) {
    final existing = _connectionResources[T];
    if (existing is T) return existing;
    final resource = create();
    _connectionResources[T] = resource;
    return resource;
  }

  final _beforeCloseHooks = <Future<void> Function()>[];
  final _privateTraceCleanupHooks = <void Function(String?, Set<String>)>[];
  Future<void>? _closingDatabase;

  /// Registers database-bound buffers that must settle before native close.
  void addBeforeCloseHook(Future<void> Function() hook) {
    _beforeCloseHooks.add(hook);
  }

  /// Registers private trace buffers that must also forget deleted records.
  void addPrivateTraceCleanupHook(void Function(String?, Set<String>) hook) {
    _privateTraceCleanupHooks.add(hook);
  }

  /// Invalidates queued traces before SQL cleanup can remove their chat.
  /// A null identity invalidates all traces, including chatless runs.
  void invalidatePrivateTraces([
    String? conversationId,
    Set<String> runIds = const {},
  ]) {
    for (final hook in _privateTraceCleanupHooks) {
      hook(conversationId, runIds);
    }
  }

  /// Erases private traces and invalidates their pending buffers. Account
  /// transitions and full wipes call this before releasing the partition.
  Future<void> clearPrivateAgentTraces() async {
    invalidatePrivateTraces();
    await delete(agentTraceRecords).go();
  }

  @override
  Future<void> close() => _closingDatabase ??= _closeWithBuffers();

  Future<void> _closeWithBuffers() async {
    try {
      for (final hook in _beforeCloseHooks) {
        await hook();
      }
    } finally {
      await super.close();
      _connectionResources.clear();
      _beforeCloseHooks.clear();
      _privateTraceCleanupHooks.clear();
    }
  }

  /// Current on-disk schema version.
  static const currentSchemaVersion = 74;

  /// Validates and installs a restored database without deleting the live file
  /// first. The candidate is copied and validated in the live database
  /// directory before the current database is closed, then installed by rename.
  /// [editPreparedCandidate] may atomically edit the migrated staged copy before
  /// its final validation, fingerprint, journal, and publication.
  /// If installation fails after the live file is moved aside, the original is
  /// restored before the error is surfaced. The durable rollback remains until
  /// the replacement provider graph rebuilds and explicitly finalizes it.
  Future<bool> closeAndReplace(
    File newDatabaseFile, {
    Future<void> Function(AppDatabase candidate)? editPreparedCandidate,
    Future<void> Function(String fingerprint)? onPreparedCandidate,
  }) async {
    await validateRestoreCandidate(newDatabaseFile);

    final files = _DatabaseRestoreFiles(await resolveDatabaseFile());
    await files.canonical.parent.create(recursive: true);
    String? encryptionKeyHex;
    if (_usesManagedEncryption) {
      encryptionKeyHex = await DatabaseEncryptionManager.instance.readKey(
        localDataIdentity,
      );
      if (encryptionKeyHex == null) {
        throw const DatabaseEncryptionException(
          'The database encryption key is unavailable',
          reason: DatabaseEncryptionReason.missingKey,
        );
      }
    }
    if (_inProcessInstalledRestores.containsKey(
      p.normalize(files.canonical.absolute.path),
    )) {
      await _rollbackInProcessInstalledRestore(files);
    } else {
      await reconcilePendingRestore(
        files.canonical,
        encryptionKeyHex: encryptionKeyHex,
        requireEncryption: _usesManagedEncryption,
      );
    }
    final liveFileExisted = await files.canonical.exists();
    var journalPublished = false;

    try {
      await _deleteRequired(files.staged);
      if (_usesManagedEncryption) {
        encryptionKeyHex = await DatabaseEncryptionManager.instance
            .createEncryptedCopy(
              newDatabaseFile,
              files.staged,
              localDataIdentity,
            );
      } else {
        await newDatabaseFile.copy(files.staged.path);
      }
      await _prepareRestoreCandidate(
        files.staged,
        encryptionKeyHex: encryptionKeyHex,
      );
      if (editPreparedCandidate != null) {
        await _editPreparedRestoreCandidate(
          files.staged,
          editPreparedCandidate,
          encryptionKeyHex: encryptionKeyHex,
        );
      }
      await validateRestoreCandidate(
        files.staged,
        requireCurrentSchema: true,
        encryptedIdentity: _usesManagedEncryption ? localDataIdentity : null,
      );
      await _flushFile(files.staged);
      final salt = await _databaseSalt(files.staged);
      if (onPreparedCandidate != null) {
        final fingerprint = await sha256.bind(files.staged.openRead()).first;
        await onPreparedCandidate(fingerprint.toString());
      }
      await _writeRestoreJournal(files, _DatabaseRestorePhase.prepared);
      journalPublished = true;
      _runRestoreCrashPoint(DatabaseRestoreCrashPoint.prepared);

      await close();
      if (await files.canonical.exists()) {
        await files.canonical.rename(files.rollback.path);
      }
      final canonicalSidecars = files.canonicalSidecars.toList();
      final rollbackSidecars = files.rollbackSidecars.toList();
      for (var index = 0; index < canonicalSidecars.length; index++) {
        final sidecar = canonicalSidecars[index];
        if (!await sidecar.exists()) continue;
        await sidecar.rename(rollbackSidecars[index].path);
      }
      _runRestoreCrashPoint(DatabaseRestoreCrashPoint.liveFilesMoved);

      await _writeRestoreJournal(files, _DatabaseRestorePhase.rollbackReady);
      _runRestoreCrashPoint(DatabaseRestoreCrashPoint.rollbackReady);
      _beforeRestoreInstall?.call();
      await files.staged.rename(files.canonical.path);
      await _flushFile(files.canonical);
      _runRestoreCrashPoint(DatabaseRestoreCrashPoint.replacementPublished);
      await _writeRestoreJournal(
        files,
        _DatabaseRestorePhase.installed,
        salt: salt,
      );
      _runRestoreCrashPoint(DatabaseRestoreCrashPoint.installed);

      _inProcessInstalledRestores[p.normalize(
        files.canonical.absolute.path,
      )] = (
        identity: _usesManagedEncryption ? localDataIdentity : null,
        salt: salt,
      );
      return true;
    } catch (error) {
      if (error is _DatabaseRestoreCrashInterruption) {
        throw error.cause;
      }
      if (!journalPublished) {
        // Failed native settlement retains the exact candidate and blocks
        // same-process reconciliation; it is not ordinary validation failure.
        _requireSettledRestoreCandidate(files.staged);
        await _deleteRequired(files.staged);
        rethrow;
      }

      var rollbackSucceeded = !liveFileExisted;
      Object? rollbackFailure;
      String? rollbackFailureStage;
      DatabaseRestoreRecoveryState? rollbackFailureState;
      if (liveFileExisted) {
        var rollbackStage = 'before_restore_rollback';
        try {
          _beforeRestoreRollback?.call();
          rollbackStage = 'inspect_rollback_files';
          if (await files.rollback.exists()) {
            rollbackStage = 'restore_rollback';
            await _restoreRollback(files);
          } else if (!await files.canonical.exists()) {
            throw const DatabaseRestoreException(
              'The previous database is unavailable',
              recoveryState: DatabaseRestoreRecoveryState.recoveryBlocked,
            );
          }
          rollbackSucceeded = true;
        } on Object catch (error) {
          rollbackSucceeded = false;
          rollbackFailure = error;
          rollbackFailureStage = rollbackStage;
          rollbackFailureState =
              error is DatabaseRestoreException &&
                  error.recoveryState ==
                      DatabaseRestoreRecoveryState.recoveryBlocked
              ? DatabaseRestoreRecoveryState.recoveryBlocked
              : DatabaseRestoreRecoveryState.recoveryOutcomeUnknown;
        }
      }
      if (rollbackSucceeded) {
        try {
          await _deleteRequired(files.staged);
          await _clearRestoreJournal(files);
        } on Object {
          // The restored canonical file is authoritative. A later opener can
          // idempotently finish deleting the durable recovery state.
        }
      }
      throw DatabaseRestoreException(
        rollbackSucceeded && liveFileExisted
            ? 'The restored database could not be installed safely'
            : 'Database restore failed; the recovery copy was preserved',
        recoveryState: rollbackSucceeded && liveFileExisted
            ? DatabaseRestoreRecoveryState.previousDatabaseAvailable
            : rollbackFailureState ??
                  DatabaseRestoreRecoveryState.recoveryBlocked,
        rollbackFailureStage: rollbackFailureStage,
        rollbackFailure: rollbackFailure,
      );
    }
  }

  void _runRestoreCrashPoint(DatabaseRestoreCrashPoint point) {
    final callback = _afterRestoreCrashPoint;
    if (callback == null) return;
    try {
      callback(point);
    } catch (error) {
      throw _DatabaseRestoreCrashInterruption(error);
    }
  }

  static Future<int> _readSchemaVersion(AppDatabase database) async {
    final row = await database.customSelect('PRAGMA user_version').getSingle();
    return row.data.values.single as int;
  }

  static Future<Set<String>> _readTableNames(AppDatabase database) async {
    final rows = await database
        .customSelect("SELECT name FROM sqlite_schema WHERE type = 'table'")
        .get();
    return rows.map((row) => row.read<String>('name')).toSet();
  }

  static Future<List<String>> _readSchemaRows(
    AppDatabase database,
    String query, {
    Set<String> ignoredColumns = const {},
    bool normalizeSql = false,
  }) async {
    final rows = await database.customSelect(query).get();
    final signatures = <String>[];
    for (final row in rows) {
      final values = Map<String, Object?>.from(row.data)
        ..removeWhere((key, _) => ignoredColumns.contains(key));
      if (normalizeSql && values['sql'] is String) {
        values['sql'] = _normalizeSchemaSql(values['sql'] as String);
      }
      final keys = values.keys.toList()..sort();
      signatures.add(jsonEncode({for (final key in keys) key: values[key]}));
    }
    signatures.sort();
    return signatures;
  }

  static String _normalizeSchemaSql(String sql) {
    return sql
        // SQLite preserves whether simple identifiers were submitted quoted.
        // Quoting does not change the index, trigger, view, or FTS definition.
        .replaceAllMapped(
          RegExp(r'"([a-zA-Z_][a-zA-Z0-9_$]*)"'),
          (match) => match.group(1)!,
        )
        .toLowerCase()
        .replaceAll(RegExp(r'\bif\s+not\s+exists\b'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'\s*;\s*$'), '')
        .trim();
  }

  static Future<List<String>> _readCustomSchemaObjects(AppDatabase database) {
    return _readSchemaRows(
      database,
      "SELECT type, name, tbl_name, sql FROM sqlite_schema "
      "WHERE sql IS NOT NULL AND "
      "(type IN ('index', 'trigger', 'view') OR name = 'messages_fts')",
      normalizeSql: true,
    );
  }

  static bool _sameRows(List<String> left, List<String> right) {
    if (left.length != right.length) return false;
    for (var index = 0; index < left.length; index++) {
      if (left[index] != right[index]) return false;
    }
    return true;
  }

  /// Names the first schema object present in only one of the two dumps, as
  /// `type:name`. Field diagnosis depends on this: the mismatch event is the
  /// only artifact a stuck install sends home, and a bare `sqlite_schema`
  /// cannot say which object drifted.
  static String _firstSchemaObjectMismatch(
    List<String> actual,
    List<String> expected,
  ) {
    final expectedSet = expected.toSet();
    final actualSet = actual.toSet();
    var row = actual.firstWhere(
      (candidate) => !expectedSet.contains(candidate),
      orElse: () => expected.firstWhere(
        (candidate) => !actualSet.contains(candidate),
        orElse: () => '',
      ),
    );
    if (row.isEmpty) return 'sqlite_schema';
    try {
      final decoded = jsonDecode(row) as Map<String, dynamic>;
      final type = decoded['type'];
      final name = decoded['name'];
      if (type is String && name is String) return '$type:$name';
      // log-hygiene: ignore diagnostic-label fallback on our own jsonEncode output; caller logs the mismatch
    } on FormatException {
      // Fall through to the bounded raw prefix.
    }
    return row.length <= 64 ? row : row.substring(0, 64);
  }

  static Future<void> _prepareRestoreCandidate(
    File candidate, {
    String? encryptionKeyHex,
  }) async {
    final worker = await _spawnPreparedRestoreWorker(
      candidate,
      encryptionKeyHex,
    );
    AppDatabase? database;
    AppDatabase? expectedDatabase;
    int? version;
    try {
      database = AppDatabase.forTesting(
        await worker.worker.connect(singleClientMode: true),
      );
      expectedDatabase = AppDatabase.forTesting(NativeDatabase.memory());
      await database.customSelect('SELECT 1').get();
      await expectedDatabase.customSelect('SELECT 1').get();

      version = await _readSchemaVersion(database);
      if (version != currentSchemaVersion) {
        AppLogger.instance.event(
          LogEvents.storageRestoreCandidateValidationFailed,
          fields: restoreValidationFields(
            check: 'version_mismatch',
            expectedVersion: currentSchemaVersion,
            actualVersion: version,
          ),
        );
        throw const DatabaseRestoreException(
          'The backup database could not be upgraded safely',
          recoveryState: DatabaseRestoreRecoveryState.previousDatabaseAvailable,
        );
      }

      final tableNames = await _readTableNames(database);
      final expectedTables = expectedDatabase.allTables
          .map((table) => table.actualTableName)
          .toSet();
      if (!tableNames.containsAll(expectedTables)) {
        final missingTables = expectedTables.difference(tableNames).toList()
          ..sort();
        AppLogger.instance.event(
          LogEvents.storageRestoreCandidateValidationFailed,
          fields: restoreValidationFields(
            check: 'missing_tables',
            expectedVersion: currentSchemaVersion,
            actualVersion: version,
            tableName: missingTables.first,
          ),
        );
        throw const DatabaseRestoreException(
          'The backup database could not be upgraded safely',
          recoveryState: DatabaseRestoreRecoveryState.previousDatabaseAvailable,
        );
      }

      // The onUpgrade-side reconvergence never runs for a candidate already
      // at the current schema version (from == to skips the ladder) — the
      // exact shape of a re-staged legacy import. Converge here, where the
      // strict object comparison is about to demand pristine indexes; the
      // version and table checks above guarantee the columns it needs.
      await database._reconvergeCustomIndexes();

      for (final table in expectedDatabase.allTables) {
        final tableName = table.actualTableName;
        final actualColumns = await _readSchemaRows(
          database,
          'PRAGMA table_info($tableName)',
          ignoredColumns: const {'cid'},
        );
        final expectedColumns = await _readSchemaRows(
          expectedDatabase,
          'PRAGMA table_info($tableName)',
          ignoredColumns: const {'cid'},
        );
        final actualForeignKeys = await _readSchemaRows(
          database,
          'PRAGMA foreign_key_list($tableName)',
          ignoredColumns: const {'id'},
        );
        final expectedForeignKeys = await _readSchemaRows(
          expectedDatabase,
          'PRAGMA foreign_key_list($tableName)',
          ignoredColumns: const {'id'},
        );
        if (!_sameRows(actualColumns, expectedColumns) ||
            !_sameRows(actualForeignKeys, expectedForeignKeys)) {
          AppLogger.instance.event(
            LogEvents.storageRestoreCandidateValidationFailed,
            fields: restoreValidationFields(
              check: 'table_shape_mismatch',
              expectedVersion: currentSchemaVersion,
              actualVersion: version,
              tableName: tableName,
            ),
          );
          throw const DatabaseRestoreException(
            'The backup database could not be upgraded safely',
            recoveryState:
                DatabaseRestoreRecoveryState.previousDatabaseAvailable,
          );
        }
      }
      final actualSchemaObjects = await _readCustomSchemaObjects(database);
      final expectedSchemaObjects = await _readCustomSchemaObjects(
        expectedDatabase,
      );
      if (!_sameRows(actualSchemaObjects, expectedSchemaObjects)) {
        AppLogger.instance.event(
          LogEvents.storageRestoreCandidateValidationFailed,
          fields: restoreValidationFields(
            check: 'schema_objects_mismatch',
            expectedVersion: currentSchemaVersion,
            actualVersion: version,
            tableName: _firstSchemaObjectMismatch(
              actualSchemaObjects,
              expectedSchemaObjects,
            ),
          ),
        );
        throw const DatabaseRestoreException(
          'The backup database could not be upgraded safely',
          recoveryState: DatabaseRestoreRecoveryState.previousDatabaseAvailable,
        );
      }
    } on DatabaseRestoreException {
      rethrow;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.storageRestoreCandidateValidationFailed,
        fields: restoreValidationFields(
          check: 'open_or_validation_error',
          expectedVersion: currentSchemaVersion,
          actualVersion: version ?? -1,
          error: error,
        ),
        error: error,
        stackTrace: stackTrace,
      );
      throw const DatabaseRestoreException(
        'The backup database could not be upgraded safely',
        recoveryState: DatabaseRestoreRecoveryState.previousDatabaseAvailable,
      );
    } finally {
      Object? candidateCloseError;
      StackTrace? candidateCloseStack;
      try {
        await _closePreparedRestoreWorker(worker, database, candidate);
      } on Object catch (error, stack) {
        candidateCloseError = error;
        candidateCloseStack = stack;
        AppLogger.instance.event(
          LogEvents.storageRestoreCandidateValidationFailed,
          fields: {
            'check': LogValue.token('candidate_native_close_failed'),
            'errorType': LogValue.errorType(error),
          },
        );
      }
      try {
        await expectedDatabase?.close();
      } on Object catch (error) {
        // Native candidate uncertainty dominates an independent memory close
        // failure. Both closes have been attempted before either is surfaced.
        if (candidateCloseError == null) rethrow;
        AppLogger.instance.event(
          LogEvents.storageRestoreCandidateValidationFailed,
          fields: {
            'check': LogValue.token('expected_memory_close_failed'),
            'errorType': LogValue.errorType(error),
          },
        );
      }
      if (candidateCloseError != null) {
        Error.throwWithStackTrace(candidateCloseError, candidateCloseStack!);
      }
    }
  }

  static Future<void> _editPreparedRestoreCandidate(
    File candidate,
    Future<void> Function(AppDatabase database) edit, {
    String? encryptionKeyHex,
  }) async {
    final worker = await _spawnPreparedRestoreWorker(
      candidate,
      encryptionKeyHex,
    );
    AppDatabase? database;
    try {
      database = AppDatabase.forTesting(
        await worker.worker.connect(singleClientMode: true),
      );
      await database.customSelect('SELECT 1').getSingle();
      await edit(database);
      await database.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
    } finally {
      await _closePreparedRestoreWorker(worker, database, candidate);
    }
  }

  /// Runs staged restore preparation and its optional post-migration edit
  /// directly for focused lifecycle tests.
  @visibleForTesting
  static Future<void> prepareRestoreCandidateForTesting(
    File candidate, {
    String? encryptionKeyHex,
    Future<void> Function(AppDatabase database)? editPreparedCandidate,
  }) async {
    await _prepareRestoreCandidate(
      candidate,
      encryptionKeyHex: encryptionKeyHex,
    );
    if (editPreparedCandidate != null) {
      await _editPreparedRestoreCandidate(
        candidate,
        editPreparedCandidate,
        encryptionKeyHex: encryptionKeyHex,
      );
      if (encryptionKeyHex == null) {
        await validateRestoreCandidate(candidate, requireCurrentSchema: true);
      } else {
        await _prepareRestoreCandidate(
          candidate,
          encryptionKeyHex: encryptionKeyHex,
        );
      }
    }
  }

  /// Verifies that [candidate] is an intact UnboundChat SQLite database whose
  /// schema can be upgraded by this build.
  static Future<void> validateRestoreCandidate(
    File candidate, {
    bool requireCurrentSchema = false,
    LocalDataIdentity? encryptedIdentity,
  }) async {
    if (!await candidate.exists() || await candidate.length() == 0) {
      throw const DatabaseRestoreException(
        'The backup does not contain a database',
        recoveryState: DatabaseRestoreRecoveryState.previousDatabaseAvailable,
      );
    }

    try {
      String? encryptionKeyHex;
      if (encryptedIdentity != null &&
          !await _hasPlaintextSqliteHeader(candidate)) {
        encryptionKeyHex = await DatabaseEncryptionManager.instance.readKey(
          encryptedIdentity,
        );
      }
      final candidatePath = candidate.path;
      final result = await runDatabaseWork(
        () => _validateRestoreCandidateInWorker(
          candidatePath,
          encryptionKeyHex,
          requireCurrentSchema,
        ),
      );
      if (!result.integrityPassed) {
        throw const DatabaseRestoreException(
          'The backup database failed its integrity check',
          recoveryState: DatabaseRestoreRecoveryState.previousDatabaseAvailable,
        );
      }
      if (!result.foreignKeysPassed) {
        throw const DatabaseRestoreException(
          'The backup database contains broken relationships',
          recoveryState: DatabaseRestoreRecoveryState.previousDatabaseAvailable,
        );
      }
      final version = result.schemaVersion;
      if (!_supportsRestoreSchema(version, requireCurrentSchema)) {
        throw const DatabaseRestoreException(
          'The backup database schema is not supported',
          recoveryState: DatabaseRestoreRecoveryState.previousDatabaseAvailable,
        );
      }
      if (!result.hasRequiredTables) {
        throw const DatabaseRestoreException(
          'The backup does not contain an UnboundChat database',
          recoveryState: DatabaseRestoreRecoveryState.previousDatabaseAvailable,
        );
      }
    } on DatabaseRestoreException {
      rethrow;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.storageRestoreCandidateValidationFailed,
        fields: restoreValidationFields(
          check: 'open_or_validation_error',
          expectedVersion: currentSchemaVersion,
          actualVersion: -1,
          error: error,
        ),
        error: error,
        stackTrace: stackTrace,
      );
      throw const DatabaseRestoreException(
        'The backup database is invalid',
        recoveryState: DatabaseRestoreRecoveryState.previousDatabaseAvailable,
      );
    }
  }

  /// Run a read-only inspection without opening the normal migration or seed
  /// hooks. Used for legacy-workspace detection so the Guest database remains
  /// byte-for-byte untouched.
  static Future<T> inspectFileReadOnly<T>(
    File file,
    Future<T> Function(AppDatabase database) inspect, {
    LocalDataIdentity? encryptedIdentity,
  }) async {
    String? encryptionKeyHex;
    if (encryptedIdentity != null && !await _hasPlaintextSqliteHeader(file)) {
      final encryption = DatabaseEncryptionManager.instance;
      final key = await encryption.readKey(encryptedIdentity);
      if (key != null && await encryption.canReadEncrypted(file, key)) {
        encryptionKeyHex = key;
      }
    }
    final worker = await runDatabaseWork(
      () => DriftIsolate.spawn(() {
        final connection = _openFileReadOnly(file, encryptionKeyHex);
        return NativeDatabase.opened(connection, enableMigrations: false);
      }),
    );
    _RestoreValidationDatabase? database;
    try {
      database = _RestoreValidationDatabase(
        await worker.connect(singleClientMode: true),
      );
      return await inspect(database);
    } finally {
      if (database == null) {
        await worker.shutdownAll();
      } else {
        await database.close();
      }
    }
  }

  static sqlite.Database _openFileReadOnly(File file, String? key) {
    if (key != null) {
      final database = sqlite.sqlite3.open(
        file.path,
        mode: sqlite.OpenMode.readOnly,
      );
      try {
        unlockSqlCipherDatabase(database, key);
        return database;
      } on Object {
        database.close();
        rethrow;
      }
    }
    return sqlite.sqlite3.open(file.path, mode: sqlite.OpenMode.readOnly);
  }

  /// Applies backup-only redaction to a standalone snapshot without running
  /// normal migration or seed hooks.
  static Future<T> editBackupSnapshot<T>(
    File file,
    Future<T> Function(AppDatabase database) edit,
  ) async {
    _RestoreValidationDatabase? database;
    try {
      database = _RestoreValidationDatabase(
        NativeDatabase(file, enableMigrations: false),
      );
      await database.customSelect('SELECT 1').getSingle();
      return await edit(database);
    } finally {
      await database?.close();
    }
  }

  @override
  int get schemaVersion => currentSchemaVersion;

  /// Proves the schema the app is about to use actually exists.
  ///
  /// One `PRAGMA table_info` per declared table is enough to catch that: a
  /// missing table reports no columns at all, and a partially-applied step
  /// shows up as a declared column the file does not have. There are no row
  /// scans, and this runs only on upgrade — never on a normal open.
  ///
  /// Partial databases are real — an interrupted upgrade from a build whose
  /// ladder was not atomic, or an upgrade from a build whose ladder never
  /// created a table (see the note in `migration_v35.dart`). The two findings
  /// are handled differently:
  ///
  /// * A **missing table** is created. An empty table is strictly better than
  ///   a database that cannot be opened at all.
  /// * A **missing column on a table that does exist** — the signature of a
  ///   half-applied `ALTER TABLE` — is reported and fails the open. Synthesising
  ///   it could invent a value for every existing row, while returning would
  ///   let Drift stamp a provably incomplete schema as current.
  /// * Once every existing table has its full current columns, each **custom
  ///   index** is dropped and recreated from its canonical DDL. Indexes carry
  ///   no row data, so this safely repairs missing objects and historical
  ///   `sqlite_schema` text without weakening restore checks.
  ///
  /// Both findings are emitted at warning level, so a schema that drifted in
  /// the field is visible from here rather than surfacing later as an
  /// unexplained query failure.
  Future<void> _verifyPostMigrationSchema({
    required int from,
    required int to,
  }) async {
    final migrator = createMigrator();
    ({String tableName, List<String> columns})? firstMissingColumns;
    for (final table in allTables) {
      final name = table.actualTableName;
      final rows = await customSelect('PRAGMA table_info($name)').get();

      if (rows.isEmpty) {
        // No columns reported means the table itself is absent.
        await migrator.createTable(table);
        AppLogger.instance.event(
          LogEvents.storageSchemaRepairDegraded,
          fields: migrationRepairFields(
            fromVersion: from,
            toVersion: to,
            tableName: name,
            check: 'missing_table',
            repaired: true,
          ),
        );
        continue;
      }

      final actual = rows.map((row) => row.read<String>('name')).toSet();
      final missingColumns = table.$columns
          .map((column) => column.name)
          .where((column) => !actual.contains(column))
          .toList(growable: false);
      if (missingColumns.isNotEmpty) {
        firstMissingColumns ??= (tableName: name, columns: missingColumns);
        AppLogger.instance.event(
          LogEvents.storageSchemaRepairDegraded,
          fields: migrationRepairFields(
            fromVersion: from,
            toVersion: to,
            tableName: name,
            check: 'missing_column',
            repaired: false,
          ),
        );
      }
    }
    if (firstMissingColumns case final missing?) {
      throw SchemaMigrationIncompleteException(
        fromVersion: from,
        toVersion: to,
        tableName: missing.tableName,
        missingColumns: missing.columns,
      );
    }
    await _reconvergeCustomIndexes();
  }

  /// Runs the complete ladder and its schema verification as one SQLite unit.
  ///
  /// Drift 2.34's `Migrator.alterTable` disables foreign keys before opening
  /// its own transaction. SQLite ignores that PRAGMA inside a transaction, so
  /// v35 would rebuild `system_prompts` with enforcement unexpectedly left on
  /// if this method started the outer transaction first. Disable enforcement
  /// before the transaction instead; `alterTable` then uses Drift's nested
  /// transaction support, which maps to a SQLite savepoint.
  Future<void> _runMigrationAtomically(
    Migrator migrator, {
    required int from,
    required int to,
  }) async {
    final foreignKeyRow = await customSelect('PRAGMA foreign_keys').getSingle();
    final restoreForeignKeys = foreignKeyRow.read<int>('foreign_keys') == 1;
    if (restoreForeignKeys) {
      await customStatement('PRAGMA foreign_keys = OFF');
      final disabled = await customSelect('PRAGMA foreign_keys').getSingle();
      if (disabled.read<int>('foreign_keys') != 0) {
        throw StateError(
          'Cannot start an atomic schema migration with foreign keys enabled',
        );
      }
    }

    try {
      await transaction(() async {
        await runMigrationSteps(migrator, this, from, emitSuccessEvent: false);
        await _verifyPostMigrationSchema(from: from, to: to);
        // Install v71 unread triggers only after schema repair has created
        // any missing dependency tables in sparse old files.
        if (from < 71) await createHermesUnreadIndexTriggers(this);
        // The schema repair above may create agent_runs for sparse old files.
        await createAgentPauseTerminalCleanupTrigger(this);
        // Drift stamps the version after onUpgrade returns. Commit it here
        // with the validated schema so a process death cannot replay charges.
        await customStatement('PRAGMA user_version = $to');
      });
    } finally {
      if (restoreForeignKeys) {
        await customStatement('PRAGMA foreign_keys = ON');
      }
    }
    AppLogger.instance.event(
      LogEvents.storageSchemaMigrationOk,
      fields: migrationBoundaryFields(
        fromVersion: from,
        toVersion: to,
        step: to,
      ),
    );
  }

  /// Check if a column exists in a table (for idempotent migrations)
  Future<bool> columnExists(String tableName, String columnName) async {
    final result = await customSelect('PRAGMA table_info($tableName)').get();
    return result.any((row) => row.read<String>('name') == columnName);
  }

  /// Check if a table exists (for idempotent migrations)
  Future<bool> tableExists(String tableName) async {
    final result = await customSelect(
      "SELECT name FROM sqlite_master "
      "WHERE type='table' AND name=?",
      variables: [Variable.withString(tableName)],
    ).get();
    return result.isNotEmpty;
  }

  @override
  MigrationStrategy get migration {
    final migrationStopwatch = Stopwatch()..start();
    return MigrationStrategy(
      onCreate: (Migrator m) async {
        // Schema, seeds and custom objects form one creation unit. Separate
        // DDL commits needlessly flush every table/index on a disk-backed root
        // and can leave a partial schema if a later creation step fails.
        await transaction(() async {
          await m.createAll();
          await createHermesUnreadIndexTriggers(this);
          await createAgentPauseTerminalCleanupTrigger(this);
          await createHermesMediaConstraints(this);
          // Insert built-in system prompts on fresh install
          await insertBuiltInPrompts();
          await backfillSystemPromptSyncIds();
          // Create FTS5 full-text search (not managed by Drift)
          await _createFtsTable();
          // Create custom indexes (not managed by Drift schema)
          await _createCustomIndexes();
          await customStatement('PRAGMA user_version = $schemaVersion');
        });
      },
      onUpgrade: (Migrator m, int from, int to) async {
        // Drift routes downgrades here too: `hadUpgrade` is
        // `!wasCreated && versionBefore != versionNow`, so installing an
        // OLDER build calls onUpgrade(m, newer, older). The ladder would
        // no-op (every step returns early once `from >= targetVersion`)
        // and drift would then write the *lower* user_version, silently
        // relabelling a newer schema as an older one. Refuse instead:
        // a mislabelled database replays steps against a schema that
        // already has their effects, which is exactly the state the
        // idempotency guards exist to survive — but the data written by
        // the newer build is still unreadable here.
        if (from > to) {
          throw SchemaDowngradeException(fromVersion: from, toVersion: to);
        }

        // The old "add v24 skill-toggle columns early" safety block is
        // obsolete since v35: those columns left the Dart schema, so
        // typed inserts (insertBuiltInPrompts) no longer reference them
        // and mid-ladder calls succeed without pre-adding anything.
        // Include the schema-shape self-test in the same transaction so Drift
        // cannot stamp an incomplete schema current. It inspects declared
        // columns with PRAGMA table_info; it does not read application rows.
        await _runMigrationAtomically(m, from: from, to: to);
      },
      beforeOpen: (details) async {
        recordOpened();
        // v50 has only existed as a controlled A3 draft. Convert that exact
        // retained shape before typed queries can observe the new role field.
        await convertDraftHermesMediaSchema(createMigrator(), this);
        // Enforce referential integrity. SQLite ships with FKs OFF by
        // default — without this PRAGMA, .references() declarations in
        // tables.dart are documentation only. Turning it on catches
        // orphan inserts and protects sync from data corruption.
        // Per-connection; must be issued every open.
        await customStatement('PRAGMA foreign_keys = ON');

        // The old per-open "ensure v24 columns" safety net is gone
        // (v35): it re-added the dropped skill columns on every open,
        // which would silently undo migration v35. Nothing references
        // those columns anymore, so there is nothing to ensure.
        if (await tableExists('conversations') &&
            !await columnExists('conversations', 'agent_settings')) {
          await customStatement(
            'ALTER TABLE conversations ADD COLUMN agent_settings TEXT',
          );
        }
        if (await tableExists('conversations') &&
            !await columnExists('conversations', 'project_id')) {
          await customStatement(
            'ALTER TABLE conversations ADD COLUMN project_id INTEGER '
            'REFERENCES projects(id)',
          );
        }
        if (await tableExists('conversations')) {
          if (!await columnExists('conversations', 'is_agentic')) {
            await customStatement(
              'ALTER TABLE conversations '
              'ADD COLUMN is_agentic INTEGER NOT NULL DEFAULT 0',
            );
            await backfillAgenticConversations();
          }
          await repairAgenticPlaceholderTitles();
        }
        if (await tableExists('agent_runs') && await tableExists('messages')) {
          await backfillAgentRunSyncState();
        }
        if (await tableExists('projects') &&
            await tableExists('project_files') &&
            await tableExists('project_file_revisions')) {
          await createProjectIndexes();
        }
        if (await tableExists('connector_accounts') &&
            await tableExists('connector_items') &&
            await tableExists('connector_sync_cursors')) {
          await createConnectorIndexes();
        }
        if (await tableExists('hermes_gateway_accounts') &&
            await tableExists('hermes_channel_bindings') &&
            await tableExists('hermes_message_bindings') &&
            await tableExists('hermes_outbox_items')) {
          await recoverHermesOutboxAfterLocalStartup();
          await createHermesIndexes();
        }
        if (await tableExists('agent_workspace_files') &&
            await tableExists('agent_artifact_revisions')) {
          await ensureAgentArtifactRevisionColumns();
          await backfillAgentArtifactRevisions();
          await createAgentArtifactRevisionIndexes();
        }
        if (await tableExists('agent_memories')) {
          await createAgentMemoryIndexes();
        }
        if (await tableExists('agent_sessions') &&
            await tableExists('workspace_files') &&
            await tableExists('agent_schedule_occurrences')) {
          await createAgentRuntimeV2Indexes();
        }
        if (_reclaimsLocalFilesOnOpen) {
          await reclaimLocalFileCleanupIntents(this);
        }
        migrationStopwatch.stop();
        AppLogger.instance.event(
          LogEvents.storageSchemaMigrationObserved,
          fields: {
            'from': LogValue.number(details.versionBefore ?? 0),
            'to': LogValue.number(details.versionNow),
            'elapsedMs': LogValue.elapsed(migrationStopwatch.elapsed),
          },
        );
      },
    );
  }

  /// Create FTS5 virtual table and sync triggers (called from onCreate)
  Future<void> _createFtsTable() async {
    await customStatement('''
      CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
        content,
        content=messages,
        content_rowid=id
      )
    ''');
    await customStatement(
      "INSERT INTO messages_fts(messages_fts) VALUES('rebuild')",
    );
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS messages_ai AFTER INSERT ON messages BEGIN
        INSERT INTO messages_fts(rowid, content) VALUES (new.id, new.content);
      END
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS messages_ad AFTER DELETE ON messages BEGIN
        INSERT INTO messages_fts(messages_fts, rowid, content)
          VALUES('delete', old.id, old.content);
      END
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS messages_au AFTER UPDATE OF content ON messages BEGIN
        INSERT INTO messages_fts(messages_fts, rowid, content)
          VALUES('delete', old.id, old.content);
        INSERT INTO messages_fts(rowid, content) VALUES (new.id, new.content);
      END
    ''');
  }

  /// Insert built-in system prompts from canonical definitions.
  /// Uses check-then-insert keyed on [builtInKey] so existing
  /// prompts (even if user-renamed) are never duplicated.
  Future<void> insertBuiltInPrompts() async {
    for (final def in builtInPromptDefinitions) {
      // Skip if a prompt with this key already exists
      final existing = await customSelect(
        'SELECT id FROM system_prompts '
        "WHERE built_in_key = '${def.key}' LIMIT 1",
      ).get();
      if (existing.isNotEmpty) continue;

      await into(systemPrompts).insert(
        SystemPromptsCompanion.insert(
          name: def.name,
          content: def.content,
          icon: Value(def.icon),
          isBuiltIn: const Value(true),
          builtInKey: Value(def.key),
        ),
        mode: InsertMode.insertOrIgnore,
      );
    }
  }

  /// Creates the device-local trace lookup and retention indexes.
  Future<void> createAgentTraceIndexes() =>
      _createCustomIndexGroup(_CustomIndexGroup.agentTrace);

  /// Names are projected from the canonical definitions so convergence tests
  /// cannot silently omit a newly added custom index.
  @visibleForTesting
  static List<String> get customIndexNamesForTesting => List.unmodifiable(
    customIndexDefinitions.map((definition) => definition.name),
  );

  /// Create all custom SQL indexes (called from both onCreate and migrations).
  Future<void> _createCustomIndexes() =>
      _createCustomIndexesIn(customIndexDefinitions);

  Future<void> _createCustomIndexesIn(
    Iterable<({String group, String name, String sql})> definitions,
  ) async {
    for (final definition in definitions) {
      await customStatement(definition.sql);
    }
  }

  Future<void> _createCustomIndexGroup(_CustomIndexGroup group) =>
      _createCustomIndexesIn(
        customIndexDefinitions.where(
          (definition) => definition.group == group.name,
        ),
      );

  Future<void> _reconvergeCustomIndexes() async {
    // Restore preparation also calls this outside the migration transaction.
    // Retain the complete original index set if any replacement fails; Drift
    // uses a savepoint when the migration ladder already owns a transaction.
    await transaction(() async {
      for (final definition in customIndexDefinitions) {
        await customStatement('DROP INDEX IF EXISTS ${definition.name}');
      }
      await _createCustomIndexes();
    });
  }

  @visibleForTesting
  Future<void> reconvergeCustomIndexesForTesting() =>
      _reconvergeCustomIndexes();

  Future<void> createAgentRuntimeV2Indexes() async {
    await _createCustomIndexGroup(_CustomIndexGroup.agentRuntimeV2);
    await _createCustomIndexGroup(_CustomIndexGroup.workspaceRevisionLegacy);
    if (await tableExists('projects') &&
        await columnExists('projects', 'legacy_folder_id')) {
      await _createCustomIndexGroup(_CustomIndexGroup.agentRuntimeV2Projects);
    }
  }

  /// Indexes the nullable legacy revision mappings that the v58 copy and the
  /// runtime v2 data migrator look up once per legacy revision.
  Future<void> createWorkspaceRevisionLegacyIndexes() async {
    if (!await tableExists('workspace_file_revisions')) return;
    await _createCustomIndexGroup(_CustomIndexGroup.workspaceRevisionLegacy);
  }

  Future<void> createAgentRuntimeIndexes() async {
    await _createCustomIndexGroup(_CustomIndexGroup.agentRuntime);
    await createAgentArtifactRevisionIndexes();
  }

  Future<void> createAgentArtifactRevisionIndexes() async {
    if (!await tableExists('agent_artifact_revisions')) return;
    await _createCustomIndexGroup(_CustomIndexGroup.agentArtifactRevision);
  }

  Future<void> createProjectIndexes() =>
      _createCustomIndexGroup(_CustomIndexGroup.project);

  Future<void> createConnectorIndexes() =>
      _createCustomIndexGroup(_CustomIndexGroup.connector);

  Future<void> createConversationListIndexes() =>
      _createCustomIndexGroup(_CustomIndexGroup.conversationList);

  /// Old ladders (v43-v48) run this before later Hermes tables exist; an index
  /// whose table is missing is created by the step that adds that table.
  Future<void> createHermesIndexes() async {
    final hasHistoryGaps = await tableExists('hermes_history_gaps');
    final hasTombstones = await tableExists('hermes_message_tombstones');
    await _createCustomIndexesIn(
      customIndexDefinitions.where(
        (definition) =>
            definition.group == _CustomIndexGroup.hermes.name &&
            (definition.name != 'idx_hermes_history_gap_epoch' ||
                hasHistoryGaps) &&
            (!definition.name.startsWith('hermes_tombstone_') || hasTombstones),
      ),
    );
  }

  Future<void> createAgentMemoryIndexes() async {
    if (!await tableExists('agent_memories')) return;
    await _createCustomIndexGroup(_CustomIndexGroup.agentMemory);
  }
}

Future<bool> _hasPlaintextSqliteHeader(File file) async {
  const header = 'SQLite format 3\u0000';
  if (!await file.exists() || await file.length() < header.length) return false;
  final handle = await file.open();
  try {
    return String.fromCharCodes(await handle.read(header.length)) == header;
  } finally {
    await handle.close();
  }
}

LazyDatabase _openUnencryptedConnection(LocalDataIdentity identity) {
  return LazyDatabase(() async {
    final file = await AppDatabase.getDatabaseFile(identity: identity);
    final restored = AppDatabase.hasInProcessInstalledRestore(file);
    if (!restored) await AppDatabase.reconcilePendingRestore(file);
    return NativeDatabase.createInBackground(file);
  });
}

LazyDatabase _openConnection(LocalDataIdentity identity) {
  return LazyDatabase(() async {
    try {
      final encryption = DatabaseEncryptionManager.instance;
      if (identity.isAuthenticated) {
        final guestFile = await AppDatabase.getDatabaseFile();
        if (await guestFile.exists() && await guestFile.length() > 0) {
          await encryption.prepare(guestFile, const LocalDataIdentity.guest());
        }
      }
      final file = await AppDatabase.getDatabaseFile(identity: identity);
      final existingKey = await encryption.readKey(identity, file: file);
      final restored = AppDatabase.hasInProcessInstalledRestore(file);
      final String key;
      if (existingKey != null && restored) {
        // The running restore checks this file before and after this opening.
        // Failing here, before there is a connection, would also fail the close
        // that has to come before the previous database returns.
        key = existingKey;
      } else {
        await AppDatabase.reconcilePendingRestore(
          file,
          encryptionKeyHex: existingKey,
          requireEncryption: true,
        );
        key = await encryption.prepare(
          file,
          identity,
          existingKey: existingKey,
        );
      }
      return NativeDatabase.createInBackground(
        file,
        setup: (database) {
          try {
            unlockSqlCipherDatabase(database, key);
          } on DatabaseEncryptionException catch (error, stack) {
            Error.throwWithStackTrace(error.forIdentity(identity), stack);
          }
        },
      );
    } on DatabaseEncryptionException catch (error, stack) {
      // Guest preparation already carries its own owner. Restore/open failures
      // in the account path acquire this identity only when still unattributed.
      Error.throwWithStackTrace(error.forIdentity(identity), stack);
    }
  });
}

/// Gives [executor] the stream store every [AppDatabase] closes with. A ready
/// connection keeps its own store, which may already span isolates.
QueryExecutor _withCutoverStreams(QueryExecutor executor) =>
    executor is DatabaseConnection
    ? executor
    : DatabaseConnection(executor, streamQueries: _CutoverStreamQueryStore());

/// Drift completes [StreamQueryStore.close] only after every query-stream and
/// table-update listener accepted its done event, and a paused listener
/// accepts it only on resume. Riverpod pauses a provider whose consumers left,
/// and a partition cutover removes the whole app before it closes the
/// database, so a joined shutdown could wait for a rebuild that only follows
/// this close, and sign-out spun forever. The native connection
/// closes regardless; a paused listener still receives done when it resumes or
/// is cancelled.
// ignore: invalid_use_of_internal_member
final class _CutoverStreamQueryStore extends StreamQueryStore {
  @override
  Future<void> close() {
    unawaited(
      super.close().catchError((Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          LogEvents.storageDatabaseCloseDegraded,
          fields: {'stage': LogValue.token('stream_shutdown')},
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
    return Future<void>.value();
  }
}

class _RestoreValidationDatabase extends AppDatabase {
  _RestoreValidationDatabase(super.e) : super.forTesting();

  @override
  MigrationStrategy get migration => MigrationStrategy();
}
