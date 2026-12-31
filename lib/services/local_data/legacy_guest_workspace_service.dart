// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../backup/backup_models.dart';
import '../agent/runtime/schedule/schedule_parser.dart';
import '../backup/backup_scheduler.dart';
import '../storage/secure_storage_provider.dart';
import '../storage/secure_storage_service.dart';
import 'workspace_ownership_label.dart';

import '../../core/database/built_in_prompts.dart';
import '../../core/database/database.dart';
import '../../core/database/message_portability.dart';
import '../../core/database/database_provider.dart';
import '../../core/database/system_prompt_sync_identity.dart';
import '../../core/database/tables.dart';
import '../../features/agent/domain/skills/skill_md_codec.dart';
import '../../features/agent/domain/skills/skill_model.dart';
import '../../features/workspace/data/workspace_storage_paths.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../core/utils/app_directories.dart';
import '../analytics/sentry_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../logging/recovery_diagnostics.dart';
import '../sync/sync_identity_guard.dart';
import '../sync/sync_providers.dart';
import '../sync/sync_queue_manager.dart';

part 'legacy_guest_runtime_data.dart';
part 'legacy_guest_meaningful_data.dart';

const _legacyGuestWorkspaceChoiceKey = 'legacy_guest_workspace_choice_v1';
const _legacyGuestWorkspaceAutomaticAttemptCountKey =
    'legacy_guest_workspace_automatic_attempt_count_v1';
const _legacyGuestWorkspaceAutomaticAttemptVersionKey =
    'legacy_guest_workspace_automatic_attempt_version_v1';
const _legacyGuestWorkspaceAutomaticAttemptLimit = 2;

enum LegacyGuestWorkspaceChoice {
  keepGuestOnly,
  importRequested,
  importCompleted,
  automaticImportRequested,
  automaticImportCompleted,
}

LegacyGuestWorkspaceChoice? _legacyGuestWorkspaceChoiceFromValue(
  String? value,
) {
  return switch (value) {
    'keep_guest_only' => LegacyGuestWorkspaceChoice.keepGuestOnly,
    'import_requested' => LegacyGuestWorkspaceChoice.importRequested,
    'import_completed' => LegacyGuestWorkspaceChoice.importCompleted,
    'automatic_import_requested' =>
      LegacyGuestWorkspaceChoice.automaticImportRequested,
    'automatic_import_completed' =>
      LegacyGuestWorkspaceChoice.automaticImportCompleted,
    _ => null,
  };
}

enum LegacyGuestImportOutcome {
  noLegacyData,
  explicitChoiceRequired,
  unsupportedTargetConflict,
  backupConfigurationConflict,
  unsupportedFileAssets,
  imported,
  importedAwaitingSyncConfirmation,
  installFailedRolledBack,
  installFailedBlocked,
}

/// Content-free stages persisted and emitted while a Guest import runs.
enum LegacyGuestImportStage {
  validatingSource,
  creatingRecoverySnapshot,
  inspectingRecoverySnapshot,
  verifyingEmptyTarget,
  creatingPortableStage,
  openingPortableStage,
  preparingAttachmentFiles,
  preparingAgentFiles,
  preparingProjectFiles,
  disablingImportedSync,
  validatingPortableStage,
  recheckingTarget,
  preservingBuiltInPrompts,
  validatingPreparedDatabase,
  creatingTargetRollback,
  copyingOwnedFiles,
  preparingBackupCarryover,
  applyingBackupCarryover,
  rollingBackBackupCarryover,
  committingBackupCarryover,
  markingSyncConfirmation,
  replacingDatabaseFile,
  persistingCompletion,
}

enum LegacyGuestImportPhase {
  checkingYourData,
  preparing,
  copyingYourFiles,
  finishing,
}

extension LegacyGuestImportStagePhase on LegacyGuestImportStage {
  LegacyGuestImportPhase get phase => switch (this) {
    LegacyGuestImportStage.validatingSource ||
    LegacyGuestImportStage.creatingRecoverySnapshot ||
    LegacyGuestImportStage.inspectingRecoverySnapshot ||
    LegacyGuestImportStage.verifyingEmptyTarget =>
      LegacyGuestImportPhase.checkingYourData,
    LegacyGuestImportStage.creatingPortableStage ||
    LegacyGuestImportStage.openingPortableStage ||
    LegacyGuestImportStage.preparingAttachmentFiles ||
    LegacyGuestImportStage.preparingAgentFiles ||
    LegacyGuestImportStage.preparingProjectFiles ||
    LegacyGuestImportStage.disablingImportedSync ||
    LegacyGuestImportStage.validatingPortableStage ||
    LegacyGuestImportStage.recheckingTarget ||
    LegacyGuestImportStage.preservingBuiltInPrompts ||
    LegacyGuestImportStage.validatingPreparedDatabase =>
      LegacyGuestImportPhase.preparing,
    LegacyGuestImportStage.creatingTargetRollback ||
    LegacyGuestImportStage.copyingOwnedFiles =>
      LegacyGuestImportPhase.copyingYourFiles,
    LegacyGuestImportStage.preparingBackupCarryover ||
    LegacyGuestImportStage.markingSyncConfirmation ||
    LegacyGuestImportStage.applyingBackupCarryover ||
    LegacyGuestImportStage.replacingDatabaseFile ||
    LegacyGuestImportStage.persistingCompletion ||
    LegacyGuestImportStage.committingBackupCarryover ||
    LegacyGuestImportStage.rollingBackBackupCarryover =>
      LegacyGuestImportPhase.finishing,
  };
}

/// Content-free progress emitted while a Guest import runs.
@immutable
final class LegacyGuestImportProgress {
  const LegacyGuestImportProgress({
    required this.stage,
    this.processed,
    this.total,
  }) : assert(processed == null || processed >= 0),
       assert(total == null || total >= 0),
       assert(processed == null || total != null),
       assert(processed == null || processed <= (total ?? processed));

  final LegacyGuestImportStage stage;
  final int? processed;
  final int? total;

  T selectPhase<T>({
    required T checkingYourData,
    required T preparing,
    required T copyingYourFiles,
    required T finishing,
  }) => switch (stage.phase) {
    LegacyGuestImportPhase.checkingYourData => checkingYourData,
    LegacyGuestImportPhase.preparing => preparing,
    LegacyGuestImportPhase.copyingYourFiles => copyingYourFiles,
    LegacyGuestImportPhase.finishing => finishing,
  };
}

/// Content-free presentation state observed by the migration host widget.
@immutable
final class LegacyGuestImportPresentation {
  const LegacyGuestImportPresentation({
    required this.isRunning,
    required this.progress,
    required this.fraction,
  });

  const LegacyGuestImportPresentation.idle()
    : isRunning = false,
      progress = null,
      fraction = 0;

  final bool isRunning;
  final LegacyGuestImportProgress? progress;
  final double fraction;
}

typedef LegacyGuestImportProgressReporter =
    void Function(LegacyGuestImportProgress progress);
typedef LegacyGuestAppVersionReader = Future<String> Function();

const _legacyGuestImportStagesByPhase =
    <LegacyGuestImportPhase, List<LegacyGuestImportStage>>{
      LegacyGuestImportPhase.checkingYourData: [
        LegacyGuestImportStage.validatingSource,
        LegacyGuestImportStage.creatingRecoverySnapshot,
        LegacyGuestImportStage.inspectingRecoverySnapshot,
        LegacyGuestImportStage.verifyingEmptyTarget,
      ],
      LegacyGuestImportPhase.preparing: [
        LegacyGuestImportStage.creatingPortableStage,
        LegacyGuestImportStage.openingPortableStage,
        LegacyGuestImportStage.preparingAttachmentFiles,
        LegacyGuestImportStage.preparingAgentFiles,
        LegacyGuestImportStage.preparingProjectFiles,
        LegacyGuestImportStage.disablingImportedSync,
        LegacyGuestImportStage.validatingPortableStage,
        LegacyGuestImportStage.recheckingTarget,
        LegacyGuestImportStage.preservingBuiltInPrompts,
        LegacyGuestImportStage.validatingPreparedDatabase,
      ],
      LegacyGuestImportPhase.copyingYourFiles: [
        LegacyGuestImportStage.creatingTargetRollback,
        LegacyGuestImportStage.copyingOwnedFiles,
      ],
      LegacyGuestImportPhase.finishing: [
        LegacyGuestImportStage.preparingBackupCarryover,
        LegacyGuestImportStage.markingSyncConfirmation,
        LegacyGuestImportStage.applyingBackupCarryover,
        LegacyGuestImportStage.replacingDatabaseFile,
        LegacyGuestImportStage.persistingCompletion,
        LegacyGuestImportStage.committingBackupCarryover,
        LegacyGuestImportStage.rollingBackBackupCarryover,
      ],
    };

/// Content-free migration state exposed for diagnostics when a Guest import
/// completes or throws, using only counts, timing, and sanitized error data.
@immutable
final class LegacyGuestMigrationTelemetrySnapshot {
  const LegacyGuestMigrationTelemetrySnapshot({
    required this.stage,
    required this.schemaFrom,
    required this.schemaTo,
    required this.itemCount,
    required this.elapsedMs,
    required this.sanitizedErrorType,
    required this.persistingCompletionFailed,
  });

  final LegacyGuestImportStage stage;
  final int schemaFrom;
  final int schemaTo;
  final int itemCount;
  final int elapsedMs;
  final String? sanitizedErrorType;
  final bool persistingCompletionFailed;
}

/// Recovery snapshot returned by [LegacyGuestWorkspaceService.detect] to decide
/// whether a Guest import can be offered or safely started automatically.
@immutable
final class LegacyGuestWorkspaceDetection {
  const LegacyGuestWorkspaceDetection({
    required this.hasLegacyData,
    required this.rowCount,
    required this.targetIsEmpty,
    required this.choice,
    this.automaticImportEligible = false,
    this.automaticImportAttemptsExhausted = false,
    this.automaticImportAttemptsExhaustedOnCurrentVersion = false,
    this.hasBackupConfiguration = false,
    this.hasTargetBackupConflict = false,
  }) : assert(
         !automaticImportAttemptsExhaustedOnCurrentVersion ||
             automaticImportAttemptsExhausted,
       );

  const LegacyGuestWorkspaceDetection.completed(
    LegacyGuestWorkspaceChoice completedChoice,
  ) : assert(
        completedChoice == LegacyGuestWorkspaceChoice.importCompleted ||
            completedChoice ==
                LegacyGuestWorkspaceChoice.automaticImportCompleted,
      ),
      hasLegacyData = false,
      rowCount = 0,
      targetIsEmpty = false,
      choice = completedChoice,
      automaticImportEligible = false,
      automaticImportAttemptsExhausted = false,
      automaticImportAttemptsExhaustedOnCurrentVersion = false,
      hasBackupConfiguration = false,
      hasTargetBackupConflict = false;

  final bool hasLegacyData;
  final int rowCount;
  final bool targetIsEmpty;
  final LegacyGuestWorkspaceChoice? choice;
  final bool automaticImportEligible;
  final bool automaticImportAttemptsExhausted;
  final bool automaticImportAttemptsExhaustedOnCurrentVersion;
  final bool hasBackupConfiguration;
  final bool hasTargetBackupConflict;

  bool get automaticImportAttemptsExhaustedOnOlderOrUnknownVersion =>
      automaticImportAttemptsExhausted &&
      !automaticImportAttemptsExhaustedOnCurrentVersion;
}

/// Terminal outcome of a Guest import attempt, including rollback state and
/// content-free counts needed by the recovery UI and diagnostics.
@immutable
final class LegacyGuestImportResult {
  const LegacyGuestImportResult({
    required this.outcome,
    this.importedRowCount = 0,
    this.copiedAssetCount = 0,
    this.rollbackSnapshotRetained = false,
    this.requiresSyncConfirmation = false,
    this.errorCode,
  });

  final LegacyGuestImportOutcome outcome;
  final int importedRowCount;
  final int copiedAssetCount;
  final bool rollbackSnapshotRetained;
  final bool requiresSyncConfirmation;
  final String? errorCode;

  bool get succeeded =>
      outcome == LegacyGuestImportOutcome.imported ||
      outcome == LegacyGuestImportOutcome.importedAwaitingSyncConfirmation;
}

enum LegacyGuestSyncConfirmationOutcome {
  confirmed,
  notRequired,
  remoteTargetConflict,
}

/// Result of confirming or safely resuming sync after a Guest import.
/// Conflicts authorize no upload; [enqueuedCount] records confirmed queue work.
@immutable
final class LegacyGuestSyncConfirmationResult {
  const LegacyGuestSyncConfirmationResult({
    required this.outcome,
    required this.enqueuedCount,
  });

  final LegacyGuestSyncConfirmationOutcome outcome;
  final int enqueuedCount;

  bool get confirmed => outcome == LegacyGuestSyncConfirmationOutcome.confirmed;
}

typedef LegacyDatabaseReplacement =
    Future<LocalDataPartitionOperationResult> Function({
      required Future<void> Function() prepare,
      required Future<void> Function() install,
      required bool Function(Object error) canResumePreviousDatabase,
      Future<void> Function()? finalizeBeforeCommit,
      Future<void> Function()? rollbackSidecars,
      LocalDataDatabaseReplacementStageReporter? onStage,
    });

typedef LocalDataDatabaseFileResolver =
    Future<File> Function(LocalDataIdentity identity);
typedef LocalDataOwnedFileRootResolver =
    Future<Directory> Function(LocalDataIdentity identity);
typedef LegacyEncryptedDatabaseSnapshotCreator =
    Future<void> Function(
      File source,
      File destination,
      LocalDataIdentity identity,
    );
typedef LegacyPortableDatabaseSnapshotCreator =
    Future<void> Function(
      File source,
      File destination,
      LocalDataIdentity identity,
    );
typedef LegacyGuestChoiceWriter =
    Future<bool> Function(String key, String value);
typedef LegacyGuestSourceValidator = Future<void> Function(File source);

/// Fail-closed recovery path for the quarantined Guest workspace.
///
/// A safe legacy workspace can migrate automatically into an empty account
/// partition. Ambiguous ownership remains an explicit user choice. A non-empty
/// local partition returns [unsupportedTargetConflict] without changing either
/// database; no generic integer-PK merge is attempted. Remote inventory is
/// checked only when the user explicitly confirms sync. This keeps local
/// recovery available offline while preventing an import from uploading into
/// an occupied or unreachable remote account.
final class LegacyGuestWorkspaceService {
  LegacyGuestWorkspaceService({
    required LocalDataIdentity targetIdentity,
    required AppDatabase targetDatabase,
    required SyncQueueManager syncQueueManager,
    required SyncIdentityGuard ownershipGuard,
    required LegacyDatabaseReplacement replaceDatabase,
    required Future<bool> Function() hasAnyRemoteSyncRows,
    Future<SharedPreferences> Function()? preferences,
    LocalDataDatabaseFileResolver? databaseFileResolver,
    LocalDataOwnedFileRootResolver? attachmentRootResolver,
    LocalDataOwnedFileRootResolver? agentWorkspaceRootResolver,
    LocalDataOwnedFileRootResolver? projectVaultRootResolver,
    LocalDataOwnedFileRootResolver? workspaceRootResolver,
    LegacyEncryptedDatabaseSnapshotCreator? encryptedSnapshotCreator,
    LegacyPortableDatabaseSnapshotCreator? portableSnapshotCreator,
    LegacyGuestSourceValidator? sourceValidator,
    Future<bool> Function()? isSyncConfirmationRequired,
    Future<void> Function()? requireSyncConfirmation,
    Future<void> Function()? clearSyncConfirmation,
    LegacyGuestChoiceWriter? choiceWriter,
    AppLogger? diagnosticLogger,
    Future<String?> Function()? installSecretReader,
    LegacyGuestAppVersionReader? appVersionReader,
    LegacyGuestImportProgressReporter? progressReporter,
    SecureStorageService? guestSecureStorage,
    SecureStorageService? targetSecureStorage,
  }) : _targetIdentity = targetIdentity,
       _targetDatabase = targetDatabase,
       _syncQueueManager = syncQueueManager,
       _ownershipGuard = ownershipGuard,
       _replaceDatabase = replaceDatabase,
       _hasAnyRemoteSyncRows = hasAnyRemoteSyncRows,
       _installSecretReader =
           installSecretReader ?? _defaultInstallSecretReader,
       _appVersionReader = appVersionReader ?? _defaultAppVersionReader,
       _progressReporter = progressReporter,
       _preferences = preferences ?? SharedPreferences.getInstance,
       _databaseFileResolver =
           databaseFileResolver ?? _defaultDatabaseFileResolver,
       _attachmentRootResolver =
           attachmentRootResolver ?? _defaultAttachmentRootResolver,
       _agentWorkspaceRootResolver =
           agentWorkspaceRootResolver ?? _defaultAgentWorkspaceRootResolver,
       _projectVaultRootResolver =
           projectVaultRootResolver ?? _defaultProjectVaultRootResolver,
       _workspaceRootResolver =
           workspaceRootResolver ?? _defaultWorkspaceRootResolver,
       _encryptedSnapshotCreator =
           encryptedSnapshotCreator ?? _createEncryptedSnapshot,
       _portableSnapshotCreator =
           portableSnapshotCreator ?? _createPortableSnapshot,
       _sourceValidator = sourceValidator ?? _validateGuestSource,
       _isSyncConfirmationRequired = isSyncConfirmationRequired,
       _requireSyncConfirmation = requireSyncConfirmation,
       _clearSyncConfirmation = clearSyncConfirmation,
       _choiceWriter = choiceWriter,
       _diagnosticLogger = diagnosticLogger,
       _guestSecureStorage = guestSecureStorage,
       _targetSecureStorage = targetSecureStorage {
    if (!targetIdentity.isAuthenticated ||
        targetDatabase.localDataIdentity != targetIdentity) {
      throw ArgumentError(
        'Legacy import requires the active authenticated database identity',
      );
    }
  }

  static const _checkpointKey = 'legacy_guest_import_checkpoint_v1';
  static const _backupCarryoverJournalKey =
      'legacy_guest_backup_carryover_journal_v1';
  static const _backupCarryoverJournalVersion = 2;
  static const _backupCarryoverOwnershipSaltLength = 32;
  static const _backupEncryptionEnabledKey = 'backup_encryption_enabled';
  static const _installedImportMarker = '__legacy_guest_import_v1__';
  static const _durableInferenceQuarantineMemoryUuids = {
    'agent.profile.global',
    'agent.digest.global',
  };
  static const _syncMetadataColumns = <String, List<String>>{
    'projects': ['sync_id', 'local_revision', 'pending_sync'],
    'tasks': ['sync_id', 'local_revision', 'pending_sync'],
    'agent_skills': ['sync_id', 'local_revision', 'pending_sync'],
    'agent_skill_files': ['sync_id', 'local_revision', 'pending_sync'],
    'workspace_files': ['sync_id', 'local_revision', 'pending_sync'],
    'folders': ['sync_id', 'synced_at', 'local_revision', 'pending_sync'],
    'conversations': ['sync_id', 'synced_at', 'local_revision', 'pending_sync'],
    'messages': ['sync_id', 'synced_at', 'local_revision', 'pending_sync'],
    'attachments': ['sync_id'],
    'tool_data': ['sync_id', 'local_revision', 'pending_sync'],
    'agent_memories': ['sync_id', 'local_revision', 'pending_sync'],
    'cost_events': [
      'conversation_sync_id',
      'message_sync_id',
      'sync_id',
      'pending_sync',
    ],
  };
  static const _syncContentIgnoredColumns = <String, Set<String>>{
    'projects': {'sync_id', 'local_revision', 'pending_sync'},
    'tasks': {
      'sync_id',
      'local_revision',
      'pending_sync',
      'reminder_notification_id',
    },
    'agent_skills': {'sync_id', 'local_revision', 'pending_sync'},
    'agent_skill_files': {'sync_id', 'local_revision', 'pending_sync'},
    'workspace_files': {
      'sync_id',
      'local_revision',
      'pending_sync',
      'storage_path',
      'sync_disposition',
    },
    'workspace_file_revisions': {'storage_path'},
    'agent_skill_versions': {},
    'agent_schedule_jobs': {'next_due_at'},
    'system_prompts': {'sync_id', 'local_revision', 'pending_sync'},
    'folders': {'sync_id', 'synced_at', 'local_revision', 'pending_sync'},
    'conversations': {
      'last_read_at',
      'sync_id',
      'synced_at',
      'local_revision',
      'pending_sync',
    },
    'messages': {'sync_id', 'synced_at', 'local_revision', 'pending_sync'},
    'attachments': {'file_path', 'thumbnail_path', 'sync_id'},
    'tool_data': {'sync_id', 'local_revision', 'pending_sync'},
    'agent_memories': {'sync_id', 'local_revision', 'pending_sync'},
    'cost_events': {
      'conversation_sync_id',
      'message_sync_id',
      'sync_id',
      'pending_sync',
    },
  };

  final LocalDataIdentity _targetIdentity;

  /// Reads the per-install secret that ownership labels are computed under.
  final Future<String?> Function() _installSecretReader;
  final LegacyGuestAppVersionReader _appVersionReader;
  final LegacyGuestImportProgressReporter? _progressReporter;
  final AppDatabase _targetDatabase;
  final SyncQueueManager _syncQueueManager;
  final SyncIdentityGuard _ownershipGuard;
  final LegacyDatabaseReplacement _replaceDatabase;
  final Future<bool> Function() _hasAnyRemoteSyncRows;
  final Future<SharedPreferences> Function() _preferences;
  final LocalDataDatabaseFileResolver _databaseFileResolver;
  final LocalDataOwnedFileRootResolver _attachmentRootResolver;
  final LocalDataOwnedFileRootResolver _agentWorkspaceRootResolver;
  final LocalDataOwnedFileRootResolver _projectVaultRootResolver;
  final LocalDataOwnedFileRootResolver _workspaceRootResolver;
  final LegacyEncryptedDatabaseSnapshotCreator _encryptedSnapshotCreator;
  final LegacyGuestSourceValidator _sourceValidator;
  final LegacyPortableDatabaseSnapshotCreator _portableSnapshotCreator;
  final Future<bool> Function()? _isSyncConfirmationRequired;
  final Future<void> Function()? _requireSyncConfirmation;
  final Future<void> Function()? _clearSyncConfirmation;
  final LegacyGuestChoiceWriter? _choiceWriter;
  final AppLogger? _diagnosticLogger;
  final SecureStorageService? _guestSecureStorage;
  final SecureStorageService? _targetSecureStorage;
  static final _activePlaintextStages = <String>{};
  Stopwatch? _migrationTelemetryStopwatch;
  LegacyGuestMigrationTelemetrySnapshot? _migrationTelemetrySnapshot;
  final ValueNotifier<LegacyGuestImportPresentation> _importPresentation =
      ValueNotifier(const LegacyGuestImportPresentation.idle());
  final Set<LegacyGuestImportStage> _completedImportStages = {};

  ValueListenable<LegacyGuestImportPresentation> get importPresentation =>
      _importPresentation;

  LegacyGuestMigrationTelemetrySnapshot get migrationTelemetrySnapshot {
    final snapshot =
        _migrationTelemetrySnapshot ??
        const LegacyGuestMigrationTelemetrySnapshot(
          stage: LegacyGuestImportStage.validatingSource,
          schemaFrom: 0,
          schemaTo: AppDatabase.currentSchemaVersion,
          itemCount: 0,
          elapsedMs: 0,
          sanitizedErrorType: null,
          persistingCompletionFailed: false,
        );
    return LegacyGuestMigrationTelemetrySnapshot(
      stage: snapshot.stage,
      schemaFrom: snapshot.schemaFrom,
      schemaTo: snapshot.schemaTo,
      itemCount: snapshot.itemCount,
      elapsedMs:
          _migrationTelemetryStopwatch?.elapsedMilliseconds ??
          snapshot.elapsedMs,
      sanitizedErrorType: snapshot.sanitizedErrorType,
      persistingCompletionFailed: snapshot.persistingCompletionFailed,
    );
  }

  String get _scopedChoiceKey =>
      localDataPreferenceKey(_targetIdentity, _legacyGuestWorkspaceChoiceKey);
  String get _scopedCheckpointKey =>
      localDataPreferenceKey(_targetIdentity, _checkpointKey);
  String get _scopedAutomaticAttemptCountKey => localDataPreferenceKey(
    _targetIdentity,
    _legacyGuestWorkspaceAutomaticAttemptCountKey,
  );
  String get _scopedAutomaticAttemptVersionKey => localDataPreferenceKey(
    _targetIdentity,
    _legacyGuestWorkspaceAutomaticAttemptVersionKey,
  );
  String get _pendingConfirmationKey =>
      localDataSyncConfirmationPreferenceKey(_targetIdentity);

  Future<LegacyGuestWorkspaceChoice?> getChoice() async {
    final value = (await _preferences()).getString(_scopedChoiceKey);
    return _legacyGuestWorkspaceChoiceFromValue(value);
  }

  Future<int> _automaticImportAttemptCount() async {
    final stored = (await _preferences()).getInt(
      _scopedAutomaticAttemptCountKey,
    );
    return stored == null || stored < 0 ? 0 : stored;
  }

  Future<bool> _automaticImportAttemptsExhaustedOnCurrentVersion(
    int attemptCount,
  ) async {
    if (attemptCount < _legacyGuestWorkspaceAutomaticAttemptLimit) {
      return false;
    }
    final storedVersion = (await _preferences()).getString(
      _scopedAutomaticAttemptVersionKey,
    );
    if (storedVersion == null || storedVersion.isEmpty) return false;
    return storedVersion == await _appVersionReader();
  }

  /// Reserves an automatic attempt durably before migration work starts.
  ///
  /// A process interruption therefore consumes an attempt instead of
  /// restarting the same deterministic failure forever. The previous count is
  /// returned so telemetry can distinguish the initial attempt from a retry.
  Future<int?> _reserveAutomaticImportAttempt() async {
    final preferences = await _preferences();
    final stored = preferences.getInt(_scopedAutomaticAttemptCountKey);
    final current = stored == null || stored < 0 ? 0 : stored;
    if (current >= _legacyGuestWorkspaceAutomaticAttemptLimit) return null;
    final versionSaved = await preferences.setString(
      _scopedAutomaticAttemptVersionKey,
      await _appVersionReader(),
    );
    if (!versionSaved) return null;
    final saved = await preferences.setInt(
      _scopedAutomaticAttemptCountKey,
      current + 1,
    );
    return saved ? current : null;
  }

  Future<void> recordChoice(LegacyGuestWorkspaceChoice choice) async {
    _ownershipGuard.requirePartitionOwner();
    await _persistChoice(choice);
  }

  Future<void> _persistChoice(LegacyGuestWorkspaceChoice choice) async {
    final value = switch (choice) {
      LegacyGuestWorkspaceChoice.keepGuestOnly => 'keep_guest_only',
      LegacyGuestWorkspaceChoice.importRequested => 'import_requested',
      LegacyGuestWorkspaceChoice.importCompleted => 'import_completed',
      LegacyGuestWorkspaceChoice.automaticImportRequested =>
        'automatic_import_requested',
      LegacyGuestWorkspaceChoice.automaticImportCompleted =>
        'automatic_import_completed',
    };
    final choiceWriter = _choiceWriter;
    final saved = choiceWriter == null
        ? await (await _preferences()).setString(_scopedChoiceKey, value)
        : await choiceWriter(_scopedChoiceKey, value);
    if (!saved) {
      throw StateError('Failed to persist legacy workspace choice');
    }
  }

  Future<LegacyGuestWorkspaceDetection> detect() async {
    _ownershipGuard.requirePartitionOwner();
    await _sweepOrphanImportStages();
    await _reconcileInterruptedBackupCarryover();
    final persistedChoice = await getChoice();
    if (_isCompletedChoice(persistedChoice)) {
      return LegacyGuestWorkspaceDetection.completed(persistedChoice!);
    }
    await _reconcileInterruptedImport();
    final choice = await getChoice();
    if (_isCompletedChoice(choice)) {
      return LegacyGuestWorkspaceDetection.completed(choice!);
    }
    await _reportStoredImportCheckpoint();
    // Local recovery discovery must not depend on network availability. The
    // imported database remains upload-gated until confirmSync() verifies the
    // remote account separately. These probes are independent reads (target
    // database, secure storage, preferences, file system), so they run
    // together rather than paying each latency in turn on the detection
    // screen.
    final targetHasRowsProbe = _hasMeaningfulRows(_targetDatabase);
    final backupCarryoverProbe = _readGuestBackupCarryover();
    final attemptCountProbe = _automaticImportAttemptCount();
    final guestFileProbe = _databaseFileResolver(
      const LocalDataIdentity.guest(),
    );
    // Future.wait surfaces the first failure unwrapped and marks the others
    // handled, so a failing probe keeps its original error type.
    await Future.wait<Object?>([
      targetHasRowsProbe,
      backupCarryoverProbe,
      attemptCountProbe,
      guestFileProbe,
    ]);
    final targetIsEmpty = !await targetHasRowsProbe;
    final backupCarryover = await backupCarryoverProbe;
    final automaticImportAttemptCount = await attemptCountProbe;
    final guestFile = await guestFileProbe;
    final hasBackupConfiguration = backupCarryover != null;
    final hasTargetBackupConflict =
        hasBackupConfiguration && await _targetHasBackupConfiguration();
    final automaticImportAttemptsExhausted =
        automaticImportAttemptCount >=
        _legacyGuestWorkspaceAutomaticAttemptLimit;
    final automaticImportAttemptsExhaustedOnCurrentVersion =
        await _automaticImportAttemptsExhaustedOnCurrentVersion(
          automaticImportAttemptCount,
        );
    if (!await guestFile.exists() || await guestFile.length() == 0) {
      return LegacyGuestWorkspaceDetection(
        hasLegacyData: hasBackupConfiguration,
        rowCount: 0,
        targetIsEmpty: targetIsEmpty,
        choice: choice,
        automaticImportEligible:
            !automaticImportAttemptsExhausted &&
            targetIsEmpty &&
            !hasTargetBackupConflict &&
            hasBackupConfiguration &&
            choice == LegacyGuestWorkspaceChoice.importRequested,
        automaticImportAttemptsExhausted: automaticImportAttemptsExhausted,
        automaticImportAttemptsExhaustedOnCurrentVersion:
            automaticImportAttemptsExhaustedOnCurrentVersion,
        hasBackupConfiguration: hasBackupConfiguration,
        hasTargetBackupConflict: hasTargetBackupConflict,
      );
    }

    final inspection = await AppDatabase.inspectFileReadOnly(
      guestFile,
      _inspectLegacyWorkspace,
      encryptedIdentity: const LocalDataIdentity.guest(),
    );
    final hasImportableGuestState =
        inspection.rowCount > 0 || hasBackupConfiguration;
    // Every install starts as Guest, so a new account nearly always finds a
    // Guest database holding nothing to import. The full integrity and
    // foreign-key validation only guards an import, so it is skipped when
    // there is nothing to offer; the read-only inspection still fails closed
    // on an unreadable file.
    if (hasImportableGuestState) {
      await _sourceValidator(guestFile);
    }
    final automaticImportEligible =
        !automaticImportAttemptsExhausted &&
        targetIsEmpty &&
        !hasTargetBackupConflict &&
        hasImportableGuestState &&
        switch (choice) {
          LegacyGuestWorkspaceChoice.importRequested => true,
          LegacyGuestWorkspaceChoice.automaticImportRequested =>
            !hasBackupConfiguration,
          null =>
            !hasBackupConfiguration &&
                inspection.ownershipAllowsAutomaticImport,
          _ => false,
        };
    return LegacyGuestWorkspaceDetection(
      hasLegacyData: hasImportableGuestState,
      rowCount: inspection.rowCount,
      targetIsEmpty: targetIsEmpty,
      choice: choice,
      automaticImportEligible: automaticImportEligible,
      automaticImportAttemptsExhausted: automaticImportAttemptsExhausted,
      automaticImportAttemptsExhaustedOnCurrentVersion:
          automaticImportAttemptsExhaustedOnCurrentVersion,
      hasBackupConfiguration: hasBackupConfiguration,
      hasTargetBackupConflict: hasTargetBackupConflict,
    );
  }

  Future<void> _sweepOrphanImportStages() async {
    try {
      final targetFile = await _databaseFileResolver(_targetIdentity);
      // Production Guest and account databases share one database directory.
      // Do not open or resolve Guest during completed detection or serialize
      // its resolver ahead of the independent detection probes.
      final snapshot = File(
        p.join(
          targetFile.parent.path,
          'chatapp.legacy-guest.${_targetIdentity.namespace}.snapshot.sqlite',
        ),
      );
      final stages = <String, RegExp>{
        targetFile.path: RegExp(
          '^${RegExp.escape(p.basename(targetFile.path))}'
          r'\.legacy-import-stage-(\d+-\d+)',
        ),
        snapshot.path: RegExp(
          '^${RegExp.escape(p.basename(snapshot.path))}'
          r'\.owned-sync-verify-(\d+-\d+)',
        ),
      };
      final suffixPattern = RegExp(
        r'^(?:\.snapshot-staging-\d+-\d+)?(?:-journal|-wal|-shm)?$',
      );
      var removed = 0;
      for (final stage in stages.entries) {
        final directory = File(stage.key).parent;
        if (!await directory.exists()) continue;
        await for (final entry in directory.list(followLinks: false)) {
          final name = p.basename(entry.path);
          final match = stage.value.firstMatch(name);
          if (match == null ||
              !suffixPattern.hasMatch(name.substring(match.end))) {
            continue;
          }
          final ownerPath = p.normalize(
            p.absolute(p.join(directory.path, name.substring(0, match.end))),
          );
          // The parent owns exporter stages and SQLite sidecars too. Register
          // before export and retain ownership through close and cleanup.
          if (_activePlaintextStages.contains(ownerPath)) continue;
          try {
            if (await FileSystemEntity.type(entry.path, followLinks: false) !=
                FileSystemEntityType.file) {
              continue;
            }
            await entry.delete();
            removed++;
          } catch (error) {
            final logger = _diagnosticLogger ?? AppLogger.instance;
            logger.event(
              LogEvents.storageLegacyGuestAssetCleanupDegraded,
              error: error,
            );
          }
        }
      }
      if (removed > 0) {
        _observeImportRecovery('plaintext_orphans_removed', count: removed);
      }
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.storageLegacyGuestAssetCleanupDegraded,
        error: error,
      );
    }
  }

  Future<_LegacyGuestWorkspaceInspection> _inspectLegacyWorkspace(
    AppDatabase database,
  ) async {
    final rowCount = await _meaningfulRowCount(database);
    final tableRows = await database
        .customSelect("SELECT name FROM sqlite_schema WHERE type = 'table'")
        .get();
    final tables = tableRows.map((row) => row.read<String>('name')).toSet();
    final cachedOwners = <String>{};
    if (tables.contains('subscription_cache') &&
        await _tableHasColumn(database, 'subscription_cache', 'user_id')) {
      cachedOwners.addAll(
        (await database
                .customSelect('SELECT DISTINCT user_id FROM subscription_cache')
                .get())
            .map((row) => row.read<String>('user_id'))
            .where((userId) => userId.isNotEmpty),
      );
    }
    var hasCloudLinks = false;
    const syncIdTables = <String>{
      'projects',
      'tasks',
      'agent_skills',
      'agent_skill_files',
      'workspace_files',
      'folders',
      'conversations',
      'messages',
      'attachments',
      'tool_data',
      'agent_memories',
      'cost_events',
    };
    for (final table in syncIdTables.where(tables.contains)) {
      if (await _tableHasColumn(database, table, 'sync_id') &&
          await _tableHasNonEmptyText(database, table, 'sync_id')) {
        hasCloudLinks = true;
        break;
      }
    }
    if (!hasCloudLinks && tables.contains('sync_queue')) {
      hasCloudLinks = await _tableHasRows(database, 'sync_queue');
    }
    if (!hasCloudLinks && tables.contains('sync_state')) {
      final hasLastSyncAt = await _tableHasColumn(
        database,
        'sync_state',
        'last_sync_at',
      );
      final hasLastSyncCursor = await _tableHasColumn(
        database,
        'sync_state',
        'last_sync_cursor',
      );
      if (hasLastSyncAt || hasLastSyncCursor) {
        final predicates = <String>[
          if (hasLastSyncAt) 'last_sync_at IS NOT NULL',
          if (hasLastSyncCursor) "COALESCE(last_sync_cursor, '') != ''",
        ];
        final row = await database
            .customSelect(
              'SELECT EXISTS(SELECT 1 FROM sync_state '
              'WHERE ${predicates.join(' OR ')}) AS has_rows',
            )
            .getSingle();
        hasCloudLinks = row.read<int>('has_rows') != 0;
      }
    }
    final ownerMatches =
        cachedOwners.length == 1 &&
        cachedOwners.single == _targetIdentity.userId;

    // Durable ownership labels, when present, are the authority. They are
    // HMACs under a per-install secret, so this can only ever answer "is it
    // this user's?" — never "whose is it?".
    final labelVerdict = await _readOwnershipVerdict(database, tables);
    final hasOwnershipLabels =
        tables.contains('workspace_owners') &&
        await _tableHasNonEmptyText(
          database,
          'workspace_owners',
          'owner_label',
        );

    // `subscription_cache` is deliberately no longer consulted here. It is the
    // only account identifier the legacy schema carries, and sign-out deletes
    // it while leaving the workspace behind — so a workspace belonging to
    // account A can present a cache naming only account B, and B matching
    // itself is not evidence that B owns the data. That inference imported
    // A's private conversations into B's account with no user decision.
    //
    //   labelled ours        -> import automatically, as before
    //   labelled not ours    -> never import automatically
    //   unlabelled + synced  -> it belonged to *some* account and nothing on
    //                           disk says which, so only the user can decide
    //   unlabelled + unsynced-> genuinely ownerless guest data, safe to adopt
    //
    // Workspaces written before labels existed fall into the third case, which
    // is exactly the population the disclosure affected.
    if (labelVerdict == null && hasOwnershipLabels) {
      _observeImportRecovery('ownership_labels_unverifiable');
    }
    final ownershipAllowsAutomaticImport = switch (labelVerdict) {
      true => true,
      false => false,
      // Unlabelled. The cache may still *veto* — a workspace last used by a
      // different account is evidence against this one owning it, even with
      // no cloud linkage — but it can never authorise, which is the inversion
      // that caused the disclosure.
      null =>
        !hasOwnershipLabels &&
            !hasCloudLinks &&
            (cachedOwners.isEmpty || ownerMatches),
    };
    return _LegacyGuestWorkspaceInspection(
      rowCount: rowCount,
      ownershipAllowsAutomaticImport: ownershipAllowsAutomaticImport,
      // Durable labels also govern exact-proof sync resume. Only an absent
      // label may use the historical cache proof after explicit import;
      // unknown or contrary durable evidence cannot be overridden by a cache.
      ownsLinkedSyncState:
          hasCloudLinks &&
          (labelVerdict == true || !hasOwnershipLabels && ownerMatches),
    );
  }

  /// Whether the current target identity owns [database], per its durable
  /// ownership labels.
  ///
  /// Returns null for "unknown", which is not the same as "no": an unlabelled
  /// workspace, a missing install secret, or a guest target all land here, and
  /// callers must resolve unknown conservatively rather than as permission.
  Future<bool?> _readOwnershipVerdict(
    GeneratedDatabase database,
    Set<String> tables,
  ) async {
    final candidateUserId = _targetIdentity.userId;
    if (candidateUserId == null || candidateUserId.isEmpty) return null;
    if (!tables.contains('workspace_owners')) return null;

    final labels =
        (await database
                .customSelect('SELECT owner_label FROM workspace_owners')
                .get())
            .map((row) => row.read<String>('owner_label'))
            .where((label) => label.isNotEmpty)
            .toList();
    if (labels.isEmpty) return null;

    final installSecret = await _installSecretReader();
    // A workspace can carry labels this device cannot evaluate — it was copied
    // here, or secure storage was cleared. That is unknown, never "not yours",
    // so the user is asked rather than told the data belongs to someone else.
    if (installSecret == null || installSecret.isEmpty) return null;

    return labels.any(
      (label) => WorkspaceOwnershipLabel.matches(
        installSecret: installSecret,
        candidateUserId: candidateUserId,
        storedLabel: label,
      ),
    );
  }

  Future<_LegacyGuestBackupCarryover?> _readGuestBackupCarryover() async {
    final storage = _guestSecureStorage;
    if (storage == null) return null;
    final configuration = await storage.exportBackupEncryptionConfiguration();
    if (configuration == null) return null;

    final preferences = await _preferences();
    return _LegacyGuestBackupCarryover(
      configuration: configuration,
      encryptionEnabled:
          preferences.getBool(_backupEncryptionEnabledKey) ??
          preferences.settingsLost,
      scheduledSettings: readScheduledBackupSettingsForIdentity(
        preferences,
        const LocalDataIdentity.guest(),
      ),
    );
  }

  Future<bool> _targetHasBackupConfiguration() async {
    final storage = _targetSecureStorage;
    if (storage == null) return false;
    if (await storage.hasBackupEncryptionKey()) return true;
    final preferences = await _preferences();
    if (preferences.getBool(
          localDataPreferenceKey(_targetIdentity, _backupEncryptionEnabledKey),
        ) ==
        true) {
      return true;
    }
    return hasEnabledScheduledBackupConfiguration(preferences, _targetIdentity);
  }

  Future<void> _prepareBackupCarryover(
    _LegacyGuestBackupCarryover carryover,
  ) async {
    final storage = _targetSecureStorage;
    if (storage == null) {
      throw StateError('Target backup storage is unavailable');
    }
    if (await _targetHasBackupConfiguration()) {
      throw const _LegacyImportPreflightException(
        LegacyGuestImportOutcome.backupConfigurationConflict,
      );
    }
    final secureRandom = Random.secure();
    final ownershipSalt = List<int>.generate(
      _backupCarryoverOwnershipSaltLength,
      (_) => secureRandom.nextInt(256),
      growable: false,
    );
    final journal = jsonEncode({
      'version': _backupCarryoverJournalVersion,
      'targetInitiallyUnconfigured': true,
      'ownershipSalt': base64Encode(ownershipSalt),
      'installedKeyMaterialDigest': carryover.configuration
          .computeKeyMaterialOwnershipDigest(ownershipSalt),
    });
    await storage.write(_backupCarryoverJournalKey, journal);
    if (await storage.read(_backupCarryoverJournalKey) != journal) {
      throw StateError('Backup carry-over journal was not durable');
    }
  }

  Future<void> _applyBackupCarryover(
    _LegacyGuestBackupCarryover carryover,
  ) async {
    final storage = _targetSecureStorage;
    if (storage == null) {
      throw StateError('Target backup storage is unavailable');
    }
    await storage.importBackupEncryptionConfiguration(carryover.configuration);
    final preferences = await _preferences();
    final enabledSaved = await preferences.setBool(
      localDataPreferenceKey(_targetIdentity, _backupEncryptionEnabledKey),
      carryover.encryptionEnabled,
    );
    if (!enabledSaved) {
      throw StateError('Backup encryption setting was not persisted');
    }
    await writeScheduledBackupSettingsForIdentity(
      preferences,
      _targetIdentity,
      carryover.scheduledSettings,
    );
    await _verifyAppliedBackupCarryover(carryover);
  }

  Future<void> _verifyAppliedBackupCarryover(
    _LegacyGuestBackupCarryover carryover,
  ) async {
    final storage = _targetSecureStorage;
    if (storage == null ||
        await storage.exportBackupEncryptionConfiguration() !=
            carryover.configuration) {
      throw StateError('Backup encryption carry-over verification failed');
    }
    final preferences = await _preferences();
    final enabled = preferences.getBool(
      localDataPreferenceKey(_targetIdentity, _backupEncryptionEnabledKey),
    );
    final scheduled = readScheduledBackupSettingsForIdentity(
      preferences,
      _targetIdentity,
    );
    if (enabled != carryover.encryptionEnabled ||
        jsonEncode(scheduled.toJson()) !=
            jsonEncode(carryover.scheduledSettings.toJson())) {
      throw StateError('Backup settings carry-over verification failed');
    }
  }

  Future<void> _rollbackBackupCarryover() async {
    final storage = _targetSecureStorage;
    if (storage == null) return;
    final journal = await storage.read(_backupCarryoverJournalKey);
    if (!await _journalOwnsCurrentBackupConfiguration(storage, journal)) {
      return;
    }
    await storage.deleteBackupEncryptionKey();
    final preferences = await _preferences();
    final enabledKey = localDataPreferenceKey(
      _targetIdentity,
      _backupEncryptionEnabledKey,
    );
    final enabledRemoved = await preferences.remove(enabledKey);
    if (!enabledRemoved && preferences.containsKey(enabledKey)) {
      throw StateError('Backup encryption setting was not rolled back');
    }
    await clearScheduledBackupSettingsForIdentity(preferences, _targetIdentity);
    if (await _targetHasBackupConfiguration()) {
      throw StateError('Backup carry-over rollback was incomplete');
    }
    await storage.delete(_backupCarryoverJournalKey);
  }

  Future<bool> _journalOwnsCurrentBackupConfiguration(
    SecureStorageService storage,
    String? journal,
  ) async {
    if (journal == null) {
      _logUnprovenBackupCarryoverRollback('journal_missing');
      return false;
    }

    Object? decoded;
    try {
      decoded = jsonDecode(journal);
      // log-hygiene: ignore rollback helper emits this structured diagnostic
    } catch (error, stackTrace) {
      _logUnprovenBackupCarryoverRollback(
        'journal_invalid',
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
    if (decoded is! Map<String, dynamic>) {
      _logUnprovenBackupCarryoverRollback('journal_invalid');
      return false;
    }
    if (decoded['version'] != _backupCarryoverJournalVersion) {
      _logUnprovenBackupCarryoverRollback('journal_version_unproven');
      return false;
    }
    if (decoded['targetInitiallyUnconfigured'] != true) {
      _logUnprovenBackupCarryoverRollback('initial_state_unproven');
      return false;
    }
    final encodedSalt = decoded['ownershipSalt'];
    final expectedDigest = decoded['installedKeyMaterialDigest'];
    if (encodedSalt is! String || expectedDigest is! String) {
      _logUnprovenBackupCarryoverRollback('ownership_proof_missing');
      return false;
    }

    List<int> ownershipSalt;
    try {
      ownershipSalt = base64Decode(encodedSalt);
      // log-hygiene: ignore rollback helper emits this structured diagnostic
    } catch (error, stackTrace) {
      _logUnprovenBackupCarryoverRollback(
        'ownership_proof_invalid',
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
    if (ownershipSalt.length != _backupCarryoverOwnershipSaltLength) {
      _logUnprovenBackupCarryoverRollback('ownership_proof_invalid');
      return false;
    }

    final installed = await storage.exportBackupEncryptionConfiguration();
    if (installed == null) {
      _logUnprovenBackupCarryoverRollback('installed_key_unavailable');
      return false;
    }
    if (installed.computeKeyMaterialOwnershipDigest(ownershipSalt) !=
        expectedDigest) {
      _logUnprovenBackupCarryoverRollback('installed_key_mismatch');
      return false;
    }
    return true;
  }

  void _logUnprovenBackupCarryoverRollback(
    String check, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    (_diagnosticLogger ?? AppLogger.instance).event(
      LogEvents.storageLegacyGuestJournalDegraded,
      fields: {'check': LogValue.token(check)},
      error: error,
      stackTrace: stackTrace,
    );
  }

  Future<void> _commitBackupCarryover(
    _LegacyGuestBackupCarryover carryover,
  ) async {
    final storage = _targetSecureStorage;
    if (storage == null) return;
    await _verifyAppliedBackupCarryover(carryover);
    await storage.delete(_backupCarryoverJournalKey);
  }

  Future<void> _reconcileInterruptedBackupCarryover() async {
    final storage = _targetSecureStorage;
    if (storage == null) return;
    final journal = await storage.read(_backupCarryoverJournalKey);
    if (journal == null) return;

    final installed = await _hasInstalledImportMarker();
    final choice = await getChoice();
    if (installed || _isCompletedChoice(choice)) {
      final carryover = await _readGuestBackupCarryover();
      if (carryover == null) {
        throw StateError('Installed backup carry-over source is unavailable');
      }
      await _commitBackupCarryover(carryover);
      return;
    }
    await _rollbackBackupCarryover();
  }

  Future<LegacyGuestImportResult> _importBackupOnly({
    required Stopwatch elapsed,
    required _LegacyGuestBackupCarryover carryover,
    required LegacyGuestWorkspaceChoice completedChoice,
  }) async {
    LegacyGuestImportOutcome? preparationFailure;
    final replacement = await _replaceDatabase(
      prepare: () async {
        final targetRows = await _runImportStage(
          elapsed,
          LegacyGuestImportStage.recheckingTarget,
          () => _hasMeaningfulRows(_targetDatabase),
        );
        if (targetRows) {
          preparationFailure =
              LegacyGuestImportOutcome.unsupportedTargetConflict;
          throw const _LegacyImportPreflightException(
            LegacyGuestImportOutcome.unsupportedTargetConflict,
          );
        }
        if (await _targetHasBackupConfiguration()) {
          preparationFailure =
              LegacyGuestImportOutcome.backupConfigurationConflict;
          throw const _LegacyImportPreflightException(
            LegacyGuestImportOutcome.backupConfigurationConflict,
          );
        }
        await _runImportStage(
          elapsed,
          LegacyGuestImportStage.preparingBackupCarryover,
          () => _prepareBackupCarryover(carryover),
        );
      },
      install: () => _runImportStage(
        elapsed,
        LegacyGuestImportStage.applyingBackupCarryover,
        () => _applyBackupCarryover(carryover),
      ),
      canResumePreviousDatabase: (_) => true,
      finalizeBeforeCommit: () async {
        await _verifyAppliedBackupCarryover(carryover);
        await _runImportStage(
          elapsed,
          LegacyGuestImportStage.persistingCompletion,
          () => _persistChoice(completedChoice),
        );
      },
      rollbackSidecars: () async {
        await _runImportStage(
          elapsed,
          LegacyGuestImportStage.rollingBackBackupCarryover,
          _rollbackBackupCarryover,
        );
        await _persistChoice(LegacyGuestWorkspaceChoice.importRequested);
      },
      onStage: (stage) => _persistImportCheckpoint(
        stage: 'cutover_${stage.name}',
        status: RecoveryDiagnosticStatus.started,
        elapsed: elapsed.elapsed,
      ),
    );
    if (preparationFailure case final failure?) {
      return LegacyGuestImportResult(outcome: failure);
    }
    if (!replacement.success) {
      return LegacyGuestImportResult(
        outcome: replacement.recoveredPreviousDatabase
            ? LegacyGuestImportOutcome.installFailedRolledBack
            : LegacyGuestImportOutcome.installFailedBlocked,
        errorCode: replacement.errorCode,
      );
    }

    try {
      await _runImportStage(
        elapsed,
        LegacyGuestImportStage.committingBackupCarryover,
        () => _commitBackupCarryover(carryover),
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.storageLegacyGuestJournalDegraded,
        error: error,
      );
    }
    return const LegacyGuestImportResult(
      outcome: LegacyGuestImportOutcome.imported,
    );
  }

  void _beginImportPresentation() {
    _completedImportStages.clear();
    _importPresentation.value = const LegacyGuestImportPresentation(
      isRunning: true,
      progress: null,
      fraction: 0,
    );
  }

  void _finishImportPresentation() {
    final current = _importPresentation.value;
    _importPresentation.value = LegacyGuestImportPresentation(
      isRunning: false,
      progress: current.progress,
      fraction: current.fraction,
    );
  }

  void _reportImportProgress(LegacyGuestImportProgress progress) {
    final current = _importPresentation.value;
    final previousStage = current.progress?.stage;
    if (previousStage != null &&
        previousStage != progress.stage &&
        progress.stage != LegacyGuestImportStage.rollingBackBackupCarryover) {
      _completedImportStages.add(previousStage);
    }
    final fraction = _importProgressFraction(progress);
    _importPresentation.value = LegacyGuestImportPresentation(
      isRunning: true,
      progress: progress,
      fraction: max(current.fraction, fraction),
    );
    _progressReporter?.call(progress);
  }

  double _importProgressFraction(LegacyGuestImportProgress progress) {
    final phase = progress.stage.phase;
    final stages = _legacyGuestImportStagesByPhase[phase]!;
    final withinPhase = switch (phase) {
      LegacyGuestImportPhase.copyingYourFiles =>
        (_completedImportStages.where((stage) => stage.phase == phase).length +
                (progress.stage == LegacyGuestImportStage.copyingOwnedFiles
                    ? progress.total == null
                          ? 0
                          : progress.total == 0
                          ? 1
                          : (progress.processed ?? 0) / progress.total!
                    : 0)) /
            stages.length,
      _ =>
        _completedImportStages.where((stage) => stage.phase == phase).length /
            stages.length,
    };
    return (phase.index + withinPhase) / LegacyGuestImportPhase.values.length;
  }

  Future<LegacyGuestImportResult> importGuestWorkspace() async {
    _beginImportPresentation();
    try {
      // log-hygiene: ignore _runImportStage reports the failed stage.
      return await _importGuestWorkspace();
    } on _LegacyImportPreflightException catch (error) {
      return LegacyGuestImportResult(outcome: error.outcome);
    } finally {
      _finishImportPresentation();
    }
  }

  Future<LegacyGuestImportResult> _importGuestWorkspace() async {
    final elapsed = Stopwatch()..start();
    _migrationTelemetryStopwatch = elapsed;
    _migrationTelemetrySnapshot = const LegacyGuestMigrationTelemetrySnapshot(
      stage: LegacyGuestImportStage.validatingSource,
      schemaFrom: 0,
      schemaTo: AppDatabase.currentSchemaVersion,
      itemCount: 0,
      elapsedMs: 0,
      sanitizedErrorType: null,
      persistingCompletionFailed: false,
    );
    _ownershipGuard.requirePartitionOwner();
    await _reconcileInterruptedBackupCarryover();
    final requestedChoice = await getChoice();
    if (requestedChoice != LegacyGuestWorkspaceChoice.importRequested &&
        requestedChoice !=
            LegacyGuestWorkspaceChoice.automaticImportRequested) {
      return const LegacyGuestImportResult(
        outcome: LegacyGuestImportOutcome.explicitChoiceRequired,
      );
    }
    final completedChoice =
        requestedChoice == LegacyGuestWorkspaceChoice.automaticImportRequested
        ? LegacyGuestWorkspaceChoice.automaticImportCompleted
        : LegacyGuestWorkspaceChoice.importCompleted;

    final guestFile = await _databaseFileResolver(
      const LocalDataIdentity.guest(),
    );
    final backupCarryover = await _readGuestBackupCarryover();
    if (backupCarryover != null &&
        requestedChoice != LegacyGuestWorkspaceChoice.importRequested) {
      return const LegacyGuestImportResult(
        outcome: LegacyGuestImportOutcome.explicitChoiceRequired,
      );
    }
    final hasGuestDatabase =
        await guestFile.exists() && await guestFile.length() > 0;
    if (!hasGuestDatabase && backupCarryover == null) {
      return const LegacyGuestImportResult(
        outcome: LegacyGuestImportOutcome.noLegacyData,
      );
    }

    File? legacySnapshot;
    var importedRowCount = 0;
    if (hasGuestDatabase) {
      await _runImportStage(
        elapsed,
        LegacyGuestImportStage.validatingSource,
        () => _sourceValidator(guestFile),
      );
      legacySnapshot = await _runImportStage(
        elapsed,
        LegacyGuestImportStage.creatingRecoverySnapshot,
        () => _ensureLegacySnapshot(guestFile),
      );
      importedRowCount = await _runImportStage(
        elapsed,
        LegacyGuestImportStage.inspectingRecoverySnapshot,
        () =>
            AppDatabase.inspectFileReadOnly(legacySnapshot!, (database) async {
              final schemaFrom = await _databaseSchemaVersion(database);
              _updateMigrationTelemetry(schemaFrom: schemaFrom);
              final rowCount = await _meaningfulRowCount(database);
              _updateMigrationTelemetry(itemCount: rowCount);
              return rowCount;
            }, encryptedIdentity: const LocalDataIdentity.guest()),
      );
    }
    if (importedRowCount == 0 && backupCarryover == null) {
      return const LegacyGuestImportResult(
        outcome: LegacyGuestImportOutcome.noLegacyData,
      );
    }
    final targetRowCount = await _runImportStage(
      elapsed,
      LegacyGuestImportStage.verifyingEmptyTarget,
      () => _hasMeaningfulRows(_targetDatabase),
    );
    if (targetRowCount) {
      return const LegacyGuestImportResult(
        outcome: LegacyGuestImportOutcome.unsupportedTargetConflict,
        rollbackSnapshotRetained: true,
      );
    }
    if (backupCarryover != null && await _targetHasBackupConfiguration()) {
      return const LegacyGuestImportResult(
        outcome: LegacyGuestImportOutcome.backupConfigurationConflict,
        rollbackSnapshotRetained: true,
      );
    }
    if (importedRowCount == 0) {
      return _importBackupOnly(
        elapsed: elapsed,
        carryover: backupCarryover!,
        completedChoice: completedChoice,
      );
    }

    final targetFile = await _databaseFileResolver(_targetIdentity);
    final targetRollback = File(
      '${targetFile.path}.pre-legacy-import.snapshot',
    );
    final token = '$pid-${DateTime.now().microsecondsSinceEpoch}';
    final stagedFile = File('${targetFile.path}.legacy-import-stage-$token');
    final stagePath = p.normalize(p.absolute(stagedFile.path));
    _activePlaintextStages.add(stagePath);
    var copiedAssets = <File>[];
    var retainCopiedAssets = false;
    try {
      await _runImportStage(
        elapsed,
        LegacyGuestImportStage.creatingPortableStage,
        () => _portableSnapshotCreator(
          legacySnapshot!,
          stagedFile,
          const LocalDataIdentity.guest(),
        ),
        count: importedRowCount,
      );
      final stagedDatabase = AppDatabase.forTesting(
        NativeDatabase.createInBackground(stagedFile),
        localDataIdentity: _targetIdentity,
      );
      List<_OwnedFileCopy> assetCopies;
      try {
        await _runImportStage(
          elapsed,
          LegacyGuestImportStage.openingPortableStage,
          () => stagedDatabase.customSelect('SELECT 1').getSingle(),
          count: importedRowCount,
        );
        assetCopies = [
          ...await _prepareRuntimeWorkspaceRebase(stagedDatabase),
          ...await _runImportStage(
            elapsed,
            LegacyGuestImportStage.preparingAttachmentFiles,
            () => _prepareAttachmentRebase(stagedDatabase),
          ),
          ...await _runImportStage(
            elapsed,
            LegacyGuestImportStage.preparingAgentFiles,
            () => _prepareAgentWorkspaceRebase(stagedDatabase),
          ),
          ...await _runImportStage(
            elapsed,
            LegacyGuestImportStage.preparingProjectFiles,
            () => _prepareProjectVaultRebase(stagedDatabase),
          ),
        ];
        await _quarantineImportedRuntimeExecution(stagedDatabase);
        await _runImportStage(
          elapsed,
          LegacyGuestImportStage.disablingImportedSync,
          () => _disableImportedSync(stagedDatabase),
        );
      } finally {
        await stagedDatabase.close();
      }

      await _runImportStage(
        elapsed,
        LegacyGuestImportStage.validatingPortableStage,
        () => AppDatabase.validateRestoreCandidate(
          stagedFile,
          requireCurrentSchema: true,
        ),
      );

      LegacyGuestImportOutcome? preparationFailure;
      final replacement = await _replaceDatabase(
        prepare: () async {
          try {
            final currentTargetRows = await _runImportStage(
              elapsed,
              LegacyGuestImportStage.recheckingTarget,
              () => _hasMeaningfulRows(_targetDatabase),
            );
            if (currentTargetRows) {
              preparationFailure =
                  LegacyGuestImportOutcome.unsupportedTargetConflict;
              throw const _LegacyImportPreflightException(
                LegacyGuestImportOutcome.unsupportedTargetConflict,
              );
            }

            await _runImportStage(
              elapsed,
              LegacyGuestImportStage.preservingBuiltInPrompts,
              () async {
                final targetBuiltIns =
                    await (_targetDatabase.select(_targetDatabase.systemPrompts)
                          ..where((prompt) => prompt.isBuiltIn.equals(true))
                          ..where((prompt) => prompt.isDeleted.equals(false)))
                        .get();
                final preparedDatabase = AppDatabase.forTesting(
                  NativeDatabase.createInBackground(stagedFile),
                  localDataIdentity: _targetIdentity,
                );
                try {
                  await _preserveTargetBuiltIns(
                    preparedDatabase,
                    targetBuiltIns,
                  );
                } finally {
                  await preparedDatabase.close();
                }
              },
            );
            await _runImportStage(
              elapsed,
              LegacyGuestImportStage.validatingPreparedDatabase,
              () => AppDatabase.validateRestoreCandidate(
                stagedFile,
                requireCurrentSchema: true,
              ),
            );
            await _runImportStage(
              elapsed,
              LegacyGuestImportStage.creatingTargetRollback,
              () => _ensureTargetRollbackSnapshot(targetFile),
            );
            copiedAssets = await _runImportStage(
              elapsed,
              LegacyGuestImportStage.copyingOwnedFiles,
              () => _copyOwnedFiles(assetCopies),
              count: assetCopies.length,
            );
            if (backupCarryover != null) {
              if (await _targetHasBackupConfiguration()) {
                preparationFailure =
                    LegacyGuestImportOutcome.backupConfigurationConflict;
                throw const _LegacyImportPreflightException(
                  LegacyGuestImportOutcome.backupConfigurationConflict,
                );
              }
              await _runImportStage(
                elapsed,
                LegacyGuestImportStage.preparingBackupCarryover,
                () => _prepareBackupCarryover(backupCarryover),
              );
            }
          } on _LegacyImportPreflightException catch (error) {
            preparationFailure = error.outcome;
            rethrow;
          }
        },
        install: () async {
          // Publish the upload gate while sync is quiesced and before the
          // imported database becomes visible.
          await _runImportStage(
            elapsed,
            LegacyGuestImportStage.markingSyncConfirmation,
            _markSyncConfirmationRequired,
          );
          if (backupCarryover != null) {
            await _runImportStage(
              elapsed,
              LegacyGuestImportStage.applyingBackupCarryover,
              () => _applyBackupCarryover(backupCarryover),
            );
          }
          await _runImportStage(
            elapsed,
            LegacyGuestImportStage.replacingDatabaseFile,
            () => _targetDatabase.closeAndReplace(stagedFile),
          );
        },
        canResumePreviousDatabase: (error) =>
            targetRollback.existsSync() &&
            (error is StateError ||
                (error is DatabaseRestoreException &&
                    error.canResumePreviousDatabase)),
        finalizeBeforeCommit: backupCarryover == null
            ? null
            : () => _verifyAppliedBackupCarryover(backupCarryover),
        rollbackSidecars: backupCarryover == null
            ? null
            : () => _runImportStage(
                elapsed,
                LegacyGuestImportStage.rollingBackBackupCarryover,
                _rollbackBackupCarryover,
              ),
        onStage: (stage) => _persistImportCheckpoint(
          stage: 'cutover_${stage.name}',
          status: RecoveryDiagnosticStatus.started,
          elapsed: elapsed.elapsed,
        ),
      );
      if (preparationFailure case final failure?) {
        return LegacyGuestImportResult(
          outcome: failure,
          rollbackSnapshotRetained: await targetRollback.exists(),
        );
      }
      if (!replacement.success) {
        if (replacement.recoveredPreviousDatabase) {
          try {
            await _clearRequiredSyncConfirmation();
          } catch (error) {
            AppLogger.instance.event(
              LogEvents.storageLegacyGuestCheckpointDegraded,
              fields: {'stage': LogValue.token('sync_gate_rollback')},
              error: error.runtimeType,
            );
            return LegacyGuestImportResult(
              outcome: LegacyGuestImportOutcome.installFailedBlocked,
              rollbackSnapshotRetained: await targetRollback.exists(),
              errorCode: stableDiagnosticErrorCode(error, 'recovery'),
            );
          }
        }
        return LegacyGuestImportResult(
          outcome: replacement.recoveredPreviousDatabase
              ? LegacyGuestImportOutcome.installFailedRolledBack
              : LegacyGuestImportOutcome.installFailedBlocked,
          rollbackSnapshotRetained: await targetRollback.exists(),
          errorCode: replacement.errorCode,
        );
      }

      retainCopiedAssets = true;
      if (backupCarryover != null) {
        try {
          await _runImportStage(
            elapsed,
            LegacyGuestImportStage.committingBackupCarryover,
            () => _commitBackupCarryover(backupCarryover),
          );
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.storageLegacyGuestJournalDegraded,
            error: error,
          );
        }
      }
      AppLogger.instance.event(
        LogEvents.storageLegacyGuestImportOk,
        fields: {
          'rowCount': LogValue.count(importedRowCount),
          'assetCount': LogValue.count(copiedAssets.length),
          'syncQueued': LogValue.flag(false),
        },
      );
      try {
        await _runImportStage(
          elapsed,
          LegacyGuestImportStage.persistingCompletion,
          () => _persistChoice(completedChoice),
          count: importedRowCount,
        );
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.storageLegacyGuestImportMarkerDegraded,
          error: error,
        );
      }
      return LegacyGuestImportResult(
        outcome: LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
        importedRowCount: importedRowCount,
        copiedAssetCount: copiedAssets.length,
        rollbackSnapshotRetained: await targetRollback.exists(),
        requiresSyncConfirmation: true,
      );
    } on _LegacyImportPreflightException catch (error) {
      final logger = _diagnosticLogger ?? AppLogger.instance;
      logger.event(
        LogEvents.storageLegacyGuestCheckpointDegraded,
        fields: {
          'stage': LogValue.token('preflight_rejected'),
          'errorCode': LogValue.errorCode(error.errorCode),
        },
      );
      return LegacyGuestImportResult(
        outcome: error.outcome,
        rollbackSnapshotRetained: true,
      );
    } finally {
      try {
        if (!retainCopiedAssets) {
          await _removeCopiedAssets(copiedAssets);
        }
        if (await stagedFile.exists()) {
          await stagedFile.delete();
        }
      } finally {
        _activePlaintextStages.remove(stagePath);
      }
    }
  }

  Future<LegacyGuestSyncConfirmationResult> confirmSync() async {
    final elapsed = Stopwatch()..start();
    await _runSyncConfirmationStage(
      elapsed,
      'validating_ownership',
      () async => _ownershipGuard.requirePartitionOwner(),
    );
    final confirmationRequired = await _runSyncConfirmationStage(
      elapsed,
      'checking_confirmation_requirement',
      _syncConfirmationIsRequired,
    );
    if (!confirmationRequired) {
      return const LegacyGuestSyncConfirmationResult(
        outcome: LegacyGuestSyncConfirmationOutcome.notRequired,
        enqueuedCount: 0,
      );
    }

    final remoteHasRows = await _runSyncConfirmationStage(
      elapsed,
      'checking_remote_inventory',
      _hasAnyRemoteSyncRows,
    );
    if (remoteHasRows) {
      final restored = await _runSyncConfirmationStage(
        elapsed,
        'restoring_owned_sync_identity',
        _restoreOwnedSyncIdentityIfExactMatch,
      );
      if (restored case final restoredCount?) {
        await _completeSyncConfirmation(elapsed, restoredCount);
        AppLogger.instance.event(
          LogEvents.storageLegacyGuestSyncOk,
          fields: {
            'mode': LogValue.token('resume_verified'),
            'queuedCount': LogValue.count(restoredCount),
          },
        );
        return LegacyGuestSyncConfirmationResult(
          outcome: LegacyGuestSyncConfirmationOutcome.confirmed,
          enqueuedCount: restoredCount,
        );
      }
      (_diagnosticLogger ?? AppLogger.instance).event(
        recoveryCheckpoint(
          RecoveryDiagnosticOperation.legacyGuestSyncConfirmation,
          RecoveryDiagnosticStatus.observed,
        ),
        fields: recoveryCheckpointFields(
          operation: RecoveryDiagnosticOperation.legacyGuestSyncConfirmation,
          stage: 'remote_target_conflict',
          status: RecoveryDiagnosticStatus.observed,
          elapsed: elapsed.elapsed,
        ),
        releaseVisible: true,
      );
      return const LegacyGuestSyncConfirmationResult(
        outcome: LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
        enqueuedCount: 0,
      );
    }

    await _runSyncConfirmationStage(
      elapsed,
      'marking_cost_events',
      () => _targetDatabase.customUpdate(
        'UPDATE cost_events SET pending_sync = 1 WHERE sync_id IS NULL',
        updateKind: UpdateKind.update,
      ),
    );
    final runtimeCount = await _markImportedRuntimeSyncPending(_targetDatabase);
    final queuedCount = await _runSyncConfirmationStage(
      elapsed,
      'enqueueing_initial_sync',
      _syncQueueManager.enqueueAllForInitialSync,
    );
    final count = queuedCount + runtimeCount;
    await _runSyncConfirmationStage(
      elapsed,
      'validating_queue_coverage',
      _validateInitialSyncQueueCoverage,
      count: count,
    );
    await _completeSyncConfirmation(elapsed, count);
    AppLogger.instance.event(
      LogEvents.storageLegacyGuestSyncOk,
      fields: {
        'mode': LogValue.token('explicit_confirmation'),
        'queuedCount': LogValue.count(count),
      },
    );
    return LegacyGuestSyncConfirmationResult(
      outcome: LegacyGuestSyncConfirmationOutcome.confirmed,
      enqueuedCount: count,
    );
  }

  /// Attempts to resume a previously synced workspace without authorizing a
  /// new upload. This is safe to call automatically: it succeeds only when an
  /// immutable pre-import snapshot proves both the current owner and an exact
  /// content match, and the same account still has remote sync rows.
  Future<LegacyGuestSyncConfirmationResult> resumeOwnedRemoteMirror() async {
    final elapsed = Stopwatch()..start();
    await _runSyncConfirmationStage(
      elapsed,
      'validating_ownership',
      () async => _ownershipGuard.requirePartitionOwner(),
    );
    final confirmationRequired = await _runSyncConfirmationStage(
      elapsed,
      'checking_confirmation_requirement',
      _syncConfirmationIsRequired,
    );
    if (!confirmationRequired) {
      return const LegacyGuestSyncConfirmationResult(
        outcome: LegacyGuestSyncConfirmationOutcome.notRequired,
        enqueuedCount: 0,
      );
    }

    final remoteHasRows = await _runSyncConfirmationStage(
      elapsed,
      'checking_remote_inventory',
      _hasAnyRemoteSyncRows,
    );
    if (!remoteHasRows) {
      return const LegacyGuestSyncConfirmationResult(
        outcome: LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
        enqueuedCount: 0,
      );
    }
    final restored = await _runSyncConfirmationStage(
      elapsed,
      'restoring_owned_sync_identity',
      _restoreOwnedSyncIdentityIfExactMatch,
    );
    if (restored == null) {
      return const LegacyGuestSyncConfirmationResult(
        outcome: LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
        enqueuedCount: 0,
      );
    }
    await _completeSyncConfirmation(elapsed, restored);
    AppLogger.instance.event(
      LogEvents.storageLegacyGuestSyncOk,
      fields: {
        'mode': LogValue.token('automatic_resume'),
        'queuedCount': LogValue.count(restored),
      },
    );
    return LegacyGuestSyncConfirmationResult(
      outcome: LegacyGuestSyncConfirmationOutcome.confirmed,
      enqueuedCount: restored,
    );
  }

  Future<void> _completeSyncConfirmation(Stopwatch elapsed, int count) async {
    await _runSyncConfirmationStage(
      elapsed,
      'clearing_import_marker',
      _clearInstalledImportMarker,
      count: count,
    );
    await _runSyncConfirmationStage(
      elapsed,
      'clearing_confirmation_requirement',
      _clearRequiredSyncConfirmation,
      count: count,
    );
  }

  Future<int?> _restoreOwnedSyncIdentityIfExactMatch() async {
    final snapshotFile = await _legacySnapshotFile();
    if (!await snapshotFile.exists() || await snapshotFile.length() == 0) {
      _observeSyncRecovery('owned_sync_snapshot_missing');
      return null;
    }
    await AppDatabase.validateRestoreCandidate(
      snapshotFile,
      encryptedIdentity: const LocalDataIdentity.guest(),
    );
    final ownsSource = await AppDatabase.inspectFileReadOnly(
      snapshotFile,
      (database) async =>
          (await _inspectLegacyWorkspace(database)).ownsLinkedSyncState,
      encryptedIdentity: const LocalDataIdentity.guest(),
    );
    if (!ownsSource) {
      _observeSyncRecovery('owned_sync_owner_unverified');
      return null;
    }
    final snapshot = await _readMigratedOwnedSyncSnapshot(snapshotFile);
    if (snapshot == null) {
      _observeSyncRecovery('owned_sync_owner_unverified');
      return null;
    }

    if (!await _verifyTargetRuntimeWorkspaceBytes()) {
      _observeSyncRecovery('owned_sync_destination_bytes_changed');
      return null;
    }
    final currentProfile = await _syncContentProfile(_targetDatabase);
    if (currentProfile.signature != snapshot.contentProfile.signature) {
      _observeSyncRecovery('owned_sync_content_mismatch');
      _observeSyncContentMismatch(snapshot.contentProfile, currentProfile);
      return null;
    }
    if (await _tableHasRows(_targetDatabase, 'sync_queue')) {
      final currentMetadata = await _readSyncMetadata(_targetDatabase);
      final currentQueue = await _readRawRows(_targetDatabase, 'sync_queue');
      if (_canonicalRows(currentMetadata) ==
              _canonicalRows(snapshot.metadata) &&
          _canonicalRows(currentQueue) ==
              _canonicalRows(snapshot.queueForRestore)) {
        return snapshot.queue.length;
      }
      _observeSyncRecovery('owned_sync_queue_changed');
      return null;
    }

    await _targetDatabase.transaction(() async {
      for (final tableEntry in snapshot.metadata.entries) {
        final columns = _syncMetadataColumns[tableEntry.key]!;
        for (final row in tableEntry.value) {
          await _targetDatabase.customStatement(
            'UPDATE ${tableEntry.key} SET '
            '${columns.map((column) => '$column = ?').join(', ')} '
            'WHERE id = ?',
            [...columns.map((column) => row[column]), row['id']],
          );
        }
      }

      await _targetDatabase.customStatement('DELETE FROM sync_queue');
      for (final row in snapshot.queueForRestore) {
        await _insertRawRow(_targetDatabase, 'sync_queue', row);
      }
      await _targetDatabase.customStatement('DELETE FROM sync_state');
      for (final row in snapshot.state) {
        await _insertRawRow(_targetDatabase, 'sync_state', row);
      }
      await _targetDatabase.customStatement(
        'INSERT OR REPLACE INTO sync_state '
        '(entity_type, sync_enabled) VALUES (?, 0)',
        [_installedImportMarker],
      );
    });

    final restoredSignature = await _syncContentSignature(_targetDatabase);
    if (restoredSignature != snapshot.contentProfile.signature) {
      throw StateError('Owned sync identity restoration changed local content');
    }
    return snapshot.queue.length;
  }

  void _observeSyncRecovery(String stage, {int? count}) {
    (_diagnosticLogger ?? AppLogger.instance).event(
      recoveryCheckpoint(
        RecoveryDiagnosticOperation.legacyGuestSyncConfirmation,
        RecoveryDiagnosticStatus.observed,
      ),
      fields: recoveryCheckpointFields(
        operation: RecoveryDiagnosticOperation.legacyGuestSyncConfirmation,
        stage: stage,
        status: RecoveryDiagnosticStatus.observed,
        elapsed: Duration.zero,
        count: count,
      ),
      releaseVisible: true,
    );
  }

  void _observeImportRecovery(String stage, {int? count}) {
    (_diagnosticLogger ?? AppLogger.instance).event(
      recoveryCheckpoint(
        RecoveryDiagnosticOperation.legacyGuestImport,
        RecoveryDiagnosticStatus.observed,
      ),
      fields: recoveryCheckpointFields(
        operation: RecoveryDiagnosticOperation.legacyGuestImport,
        stage: stage,
        status: RecoveryDiagnosticStatus.observed,
        elapsed: Duration.zero,
        count: count,
      ),
      releaseVisible: true,
    );
  }

  void _observeSyncContentMismatch(
    _SyncContentProfile snapshot,
    _SyncContentProfile target,
  ) {
    for (final table in _syncContentIgnoredColumns.keys) {
      final snapshotTable = snapshot.tables[table]!;
      final targetTable = target.tables[table]!;
      if (snapshotTable.rowCount != targetTable.rowCount) {
        _observeSyncRecovery(
          'owned_sync_mismatch_snapshot_rows_$table',
          count: snapshotTable.rowCount,
        );
        _observeSyncRecovery(
          'owned_sync_mismatch_target_rows_$table',
          count: targetTable.rowCount,
        );
      }

      final columns = <String>{
        ...snapshotTable.columnDigests.keys,
        ...targetTable.columnDigests.keys,
      }.toList()..sort();
      var columnMismatchObserved = false;
      for (final column in columns) {
        if (snapshotTable.columnDigests[column] !=
            targetTable.columnDigests[column]) {
          columnMismatchObserved = true;
          _observeSyncRecovery('owned_sync_mismatch_column_${table}_$column');
        }
      }
      if (snapshotTable.signature != targetTable.signature &&
          snapshotTable.rowCount == targetTable.rowCount &&
          !columnMismatchObserved) {
        _observeSyncRecovery('owned_sync_mismatch_row_association_$table');
      }
    }
  }

  Future<File> _legacySnapshotFile() async {
    final guestFile = await _databaseFileResolver(
      const LocalDataIdentity.guest(),
    );
    return File(
      p.join(
        // The snapshot is intentionally stored beside the Guest database so
        // its at-rest key remains the Guest key even after account cutover.
        guestFile.parent.path,
        'chatapp.legacy-guest.${_targetIdentity.namespace}.snapshot.sqlite',
      ),
    );
  }

  Future<T> _runSyncConfirmationStage<T>(
    Stopwatch elapsed,
    String stage,
    Future<T> Function() action, {
    int? count,
  }) {
    return traceRecoveryStage<T>(
      operation: RecoveryDiagnosticOperation.legacyGuestSyncConfirmation,
      stage: stage,
      totalElapsed: elapsed,
      action: action,
      count: count,
      logger: _diagnosticLogger,
    );
  }

  Future<void> _validateInitialSyncQueueCoverage() async {
    final row = await _targetDatabase.customSelect('''
      SELECT
        (SELECT COUNT(*) FROM folders entity
         WHERE entity.is_deleted = 0
           AND (entity.sync_id IS NULL OR entity.sync_id = '')
           AND NOT EXISTS (
             SELECT 1 FROM sync_queue queue
             WHERE queue.entity_type = 'folder'
               AND queue.entity_id = entity.id
           )) AS folder_missing,
        (SELECT COUNT(*) FROM conversations entity
         WHERE entity.is_deleted = 0
           AND entity.kind = 'local'
           AND (entity.sync_id IS NULL OR entity.sync_id = '')
           AND NOT EXISTS (
             SELECT 1 FROM sync_queue queue
             WHERE queue.entity_type = 'conversation'
               AND queue.entity_id = entity.id
           )) AS conversation_missing,
        (SELECT COUNT(*) FROM messages entity
         WHERE entity.is_deleted = 0
           AND EXISTS (
             SELECT 1 FROM conversations parent
             WHERE parent.id = entity.conversation_id
               AND parent.kind = 'local' AND parent.is_deleted = 0
           )
           AND (entity.sync_id IS NULL OR entity.sync_id = '')
           AND NOT EXISTS (
             SELECT 1 FROM sync_queue queue
             WHERE queue.entity_type = 'message'
               AND queue.entity_id = entity.id
           )) AS message_missing,
        (SELECT COUNT(*) FROM tool_data entity
         WHERE entity.is_deleted = 0
           AND (entity.sync_id IS NULL OR entity.sync_id = '')
           AND NOT EXISTS (
             SELECT 1 FROM sync_queue queue
             WHERE queue.entity_type = 'tool_data'
               AND queue.entity_id = entity.id
           )) AS toolData_missing,
        (SELECT COUNT(*) FROM agent_memories entity
         WHERE entity.is_deleted = 0
           AND entity.type NOT IN ('profile', 'continuationState')
           AND (entity.sync_id IS NULL OR entity.sync_id = '')
           AND NOT EXISTS (
             SELECT 1 FROM sync_queue queue
             WHERE queue.entity_type = 'agent_memory'
               AND queue.entity_id = entity.id
           )) AS agentMemory_missing,
        (SELECT COUNT(*) FROM cost_events entity
         WHERE entity.pending_sync = 1
           AND (entity.sync_id IS NULL OR entity.sync_id = '')
           AND NOT EXISTS (
             SELECT 1 FROM sync_queue queue
             WHERE queue.entity_type = 'cost_event'
               AND queue.entity_id = entity.id
           )) AS costEvent_missing
    ''').getSingle();
    final counts = [
      row.read<int>('folder_missing'),
      row.read<int>('conversation_missing'),
      row.read<int>('message_missing'),
      row.read<int>('toolData_missing'),
      row.read<int>('agentMemory_missing'),
      row.read<int>('costEvent_missing'),
    ];
    if (counts.any((count) => count != 0)) {
      const error = _InitialSyncQueueCoverageException();
      (_diagnosticLogger ?? AppLogger.instance).event(
        LogEvents.storageLegacyGuestSyncFailed,
        fields: {
          'stage': LogValue.token('validating_queue_coverage'),
          'folderMissingCount': LogValue.count(counts[0]),
          'conversationMissingCount': LogValue.count(counts[1]),
          'messageMissingCount': LogValue.count(counts[2]),
          'toolDataMissingCount': LogValue.count(counts[3]),
          'agentMemoryMissingCount': LogValue.count(counts[4]),
          'costEventMissingCount': LogValue.count(counts[5]),
          'errorCode': LogValue.errorCode(error.errorCode),
          'errorRuntimeType': LogValue.errorType(error),
        },
        releaseVisible: true,
      );
      throw error;
    }
  }

  Future<T> _runImportStage<T>(
    Stopwatch elapsed,
    LegacyGuestImportStage stage,
    Future<T> Function() action, {
    int? count,
  }) async {
    _reportImportProgress(LegacyGuestImportProgress(stage: stage));
    _updateMigrationTelemetry(stage: stage, clearErrorType: true);
    try {
      final result = await traceRecoveryStage<T>(
        operation: RecoveryDiagnosticOperation.legacyGuestImport,
        stage: stage.name,
        totalElapsed: elapsed,
        count: count,
        logger: _diagnosticLogger,
        action: () async {
          await _persistImportCheckpoint(
            stage: stage.name,
            status: RecoveryDiagnosticStatus.started,
            elapsed: elapsed.elapsed,
            count: count,
          );
          return action();
        },
      );
      await _persistImportCheckpoint(
        stage: stage.name,
        status: RecoveryDiagnosticStatus.completed,
        elapsed: elapsed.elapsed,
        count: count,
      );
      return result;
    } catch (error) {
      _updateMigrationTelemetry(
        stage: stage,
        sanitizedErrorType: error.runtimeType.toString(),
        persistingCompletionFailed:
            stage == LegacyGuestImportStage.persistingCompletion,
      );
      await _persistImportCheckpoint(
        stage: stage.name,
        status: RecoveryDiagnosticStatus.failed,
        elapsed: elapsed.elapsed,
        count: count,
        error: error,
      );
      rethrow;
    }
  }

  void _updateMigrationTelemetry({
    LegacyGuestImportStage? stage,
    int? schemaFrom,
    int? itemCount,
    String? sanitizedErrorType,
    bool clearErrorType = false,
    bool? persistingCompletionFailed,
  }) {
    final current = migrationTelemetrySnapshot;
    _migrationTelemetrySnapshot = LegacyGuestMigrationTelemetrySnapshot(
      stage: stage ?? current.stage,
      schemaFrom: schemaFrom ?? current.schemaFrom,
      schemaTo: AppDatabase.currentSchemaVersion,
      itemCount: itemCount ?? current.itemCount,
      elapsedMs:
          _migrationTelemetryStopwatch?.elapsedMilliseconds ??
          current.elapsedMs,
      sanitizedErrorType: clearErrorType
          ? null
          : sanitizedErrorType ?? current.sanitizedErrorType,
      persistingCompletionFailed:
          persistingCompletionFailed ?? current.persistingCompletionFailed,
    );
  }

  Future<void> _persistImportCheckpoint({
    required String stage,
    required RecoveryDiagnosticStatus status,
    required Duration elapsed,
    int? count,
    Object? error,
  }) async {
    final errorCode = error?.runtimeType.toString().replaceAll(
      RegExp(r'[^A-Za-z0-9_.-]'),
      '_',
    );
    final payload = jsonEncode({
      'schema': 1,
      'stage': stage,
      'status': status.name,
      'elapsedMs': elapsed.inMilliseconds,
      if (count != null) 'count': count < 0 ? 0 : count,
      'errorCode': ?errorCode,
    });
    try {
      final saved = await (await _preferences()).setString(
        _scopedCheckpointKey,
        payload,
      );
      if (!saved) {
        throw StateError('Recovery checkpoint was not persisted');
      }
    } catch (checkpointError) {
      AppLogger.instance.event(
        LogEvents.storageLegacyGuestCheckpointDegraded,
        fields: {'action': LogValue.token('write')},
        error: checkpointError,
        localErrorDetail: true,
      );
    }
  }

  Future<void> _reportStoredImportCheckpoint() async {
    try {
      final encoded = (await _preferences()).getString(_scopedCheckpointKey);
      if (encoded == null) return;
      final decoded = jsonDecode(encoded);
      if (decoded is! Map<String, dynamic> || decoded['schema'] != 1) return;
      final stage = decoded['stage'];
      if (stage is! String || !_isKnownImportCheckpointStage(stage)) return;
      final elapsedMs = decoded['elapsedMs'];
      final count = decoded['count'];
      final errorCode = decoded['errorCode'];
      (_diagnosticLogger ?? AppLogger.instance).event(
        recoveryCheckpoint(
          RecoveryDiagnosticOperation.legacyGuestImport,
          RecoveryDiagnosticStatus.observed,
        ),
        fields: recoveryCheckpointFields(
          operation: RecoveryDiagnosticOperation.legacyGuestImport,
          stage: stage,
          status: RecoveryDiagnosticStatus.observed,
          elapsed: Duration(
            milliseconds: elapsedMs is int && elapsedMs >= 0 ? elapsedMs : 0,
          ),
          count: count is int && count >= 0 ? count : null,
          errorCode: errorCode is String ? errorCode : null,
        ),
        releaseVisible: true,
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.storageLegacyGuestCheckpointDegraded,
        fields: {'action': LogValue.token('read')},
        error: error,
        localErrorDetail: true,
      );
    }
  }

  bool _isKnownImportCheckpointStage(String stage) {
    if (LegacyGuestImportStage.values.any((value) => value.name == stage)) {
      return true;
    }
    const prefix = 'cutover_';
    if (!stage.startsWith(prefix)) return false;
    final cutoverStage = stage.substring(prefix.length);
    return LocalDataDatabaseReplacementStage.values.any(
      (value) => value.name == cutoverStage,
    );
  }

  Future<void> _reconcileInterruptedImport() async {
    final hasInstalledMarker = await _hasInstalledImportMarker();
    final choice = await getChoice();
    if (!hasInstalledMarker) {
      // Block uploads until this partition has proved there is no import.
      final preferences = await _preferences();
      final provisional =
          preferences.settingsLost &&
          !preferences.containsKey(_pendingConfirmationKey);
      if ((provisional ||
              choice == LegacyGuestWorkspaceChoice.importRequested ||
              choice == LegacyGuestWorkspaceChoice.automaticImportRequested) &&
          await _syncConfirmationIsRequired()) {
        await _clearRequiredSyncConfirmation();
      }
      return;
    }

    if (!await _syncConfirmationIsRequired()) {
      await _markSyncConfirmationRequired();
    }
    final reconciledChoice =
        choice == LegacyGuestWorkspaceChoice.automaticImportRequested ||
            choice == LegacyGuestWorkspaceChoice.automaticImportCompleted
        ? LegacyGuestWorkspaceChoice.automaticImportCompleted
        : LegacyGuestWorkspaceChoice.importCompleted;
    if (choice != reconciledChoice) {
      await recordChoice(reconciledChoice);
    }
  }

  Future<bool> _hasInstalledImportMarker() async {
    final row = await _targetDatabase
        .customSelect(
          'SELECT EXISTS('
          'SELECT 1 FROM sync_state WHERE entity_type = ?'
          ') AS has_marker',
          variables: const [Variable<String>(_installedImportMarker)],
        )
        .getSingle();
    return row.read<int>('has_marker') != 0;
  }

  Future<void> _clearInstalledImportMarker() {
    return _targetDatabase.customStatement(
      'DELETE FROM sync_state WHERE entity_type = ?',
      [_installedImportMarker],
    );
  }

  Future<bool> _syncConfirmationIsRequired() async {
    final callback = _isSyncConfirmationRequired;
    if (callback != null) return callback();
    return (await _preferences()).requiresUploadConfirmation(_targetIdentity);
  }

  Future<void> _markSyncConfirmationRequired() async {
    final callback = _requireSyncConfirmation;
    if (callback != null) {
      await callback();
      return;
    }
    final saved = await (await _preferences()).setBool(
      _pendingConfirmationKey,
      true,
    );
    if (!saved) {
      throw StateError('Failed to persist sync-confirmation gate');
    }
  }

  Future<void> _clearRequiredSyncConfirmation() async {
    final callback = _clearSyncConfirmation;
    if (callback != null) {
      await callback();
      return;
    }
    await (await _preferences()).clearUploadConfirmation(_targetIdentity);
  }

  Future<File> _ensureLegacySnapshot(File guestFile) async {
    final snapshot = File(
      p.join(
        guestFile.parent.path,
        'chatapp.legacy-guest.${_targetIdentity.namespace}.snapshot.sqlite',
      ),
    );
    await _encryptedSnapshotCreator(
      guestFile,
      snapshot,
      const LocalDataIdentity.guest(),
    );
    return snapshot;
  }

  Future<File> _ensureTargetRollbackSnapshot(File targetFile) async {
    if (!await targetFile.exists() || await targetFile.length() == 0) {
      throw StateError('Authenticated target database is unavailable');
    }
    final snapshot = File('${targetFile.path}.pre-legacy-import.snapshot');
    await _targetDatabase.createAtRestRecoverySnapshot(snapshot);
    return snapshot;
  }

  Future<void> _preserveTargetBuiltIns(
    AppDatabase stagedDatabase,
    List<SystemPrompt> targetBuiltIns,
  ) async {
    // Tombstones are included: the row for a key already holds that key's
    // sync id, so the account's copy must land on it, not beside it.
    final stagedBuiltIns =
        await (stagedDatabase.select(stagedDatabase.systemPrompts)
              ..where((prompt) => prompt.isBuiltIn.equals(true))
              ..orderBy([
                (prompt) => OrderingTerm.desc(prompt.isDeleted),
                (prompt) => OrderingTerm.desc(prompt.id),
              ]))
            .get();
    // Later entries win: the lowest-id live row for each key.
    final stagedByKey = {
      for (final prompt in stagedBuiltIns)
        if (prompt.builtInKey != null) prompt.builtInKey!: prompt,
    };
    final stagedBySyncId = {
      for (final prompt in stagedBuiltIns)
        if (prompt.syncId != null) prompt.syncId!: prompt,
    };
    await stagedDatabase.transaction(() async {
      for (final target in targetBuiltIns) {
        final key = target.builtInKey;
        if (key == null) {
          throw const _LegacyImportPreflightException(
            LegacyGuestImportOutcome.unsupportedTargetConflict,
          );
        }
        final syncId = target.syncId ?? builtInSystemPromptSyncId(key);
        final staged = stagedBySyncId[syncId] ?? stagedByKey[key];
        if (staged != null && !_isUneditedBuiltInSeed(staged)) continue;
        final targetValues = SystemPromptsCompanion(
          name: Value(target.name),
          content: Value(target.content),
          icon: Value(target.icon),
          isDefault: Value(target.isDefault),
          isBuiltIn: const Value(true),
          builtInKey: Value(key),
          defaultModelKey: Value(target.defaultModelKey),
          createdAt: Value(target.createdAt),
          updatedAt: Value(target.updatedAt),
          // The account's copy carries its own sync state: an unedited seed
          // stays unqueued, a pending local edit stays pending.
          syncId: Value(syncId),
          localRevision: Value(target.localRevision),
          pendingSync: Value(target.pendingSync),
          isDeleted: Value(target.isDeleted),
        );
        if (staged == null) {
          // Let AUTOINCREMENT choose a free id. A staged custom prompt may
          // legitimately occupy the target row id, and staged user data wins.
          await stagedDatabase
              .into(stagedDatabase.systemPrompts)
              .insert(targetValues);
          continue;
        }
        await (stagedDatabase.update(
          stagedDatabase.systemPrompts,
        )..where((prompt) => prompt.id.equals(staged.id))).write(targetValues);
      }
    });
  }

  Future<List<_OwnedFileCopy>> _prepareAttachmentRebase(
    AppDatabase stagedDatabase,
  ) async {
    final guestRoot = await _attachmentRootResolver(
      const LocalDataIdentity.guest(),
    );
    final targetRoot = await _attachmentRootResolver(_targetIdentity);
    final rows = await stagedDatabase.select(stagedDatabase.attachments).get();
    final copies = <_OwnedFileCopy>[];
    var unavailableMainFiles = 0;
    var outsideRootMainFiles = 0;
    var unavailableThumbnails = 0;
    var outsideRootThumbnails = 0;

    for (final attachment in rows) {
      final main = await _prepareAttachmentFile(
        sourcePath: attachment.filePath,
        guestRoot: guestRoot,
        targetRoot: targetRoot,
        suggestedName: attachment.fileName,
        destinationSegments: [
          'messages',
          '${attachment.messageId}',
          'attachments',
          '${attachment.id}',
          'file',
        ],
      );
      final thumbnail = attachment.thumbnailPath == null
          ? null
          : await _prepareAttachmentFile(
              sourcePath: attachment.thumbnailPath!,
              guestRoot: guestRoot,
              targetRoot: targetRoot,
              suggestedName: 'thumbnail-${attachment.fileName}',
              destinationSegments: [
                'messages',
                '${attachment.messageId}',
                'attachments',
                '${attachment.id}',
                'thumbnail',
              ],
            );
      if (main.copy != null) {
        copies.add(main.copy!);
      } else if (main.unavailableReason ==
          _OwnedFileUnavailableReason.outsideRoot) {
        outsideRootMainFiles++;
      } else {
        unavailableMainFiles++;
      }
      if (thumbnail?.copy != null) {
        copies.add(thumbnail!.copy!);
      } else if (thumbnail?.unavailableReason ==
          _OwnedFileUnavailableReason.outsideRoot) {
        outsideRootThumbnails++;
      } else if (thumbnail != null) {
        unavailableThumbnails++;
      }
      await (stagedDatabase.update(
        stagedDatabase.attachments,
      )..where((table) => table.id.equals(attachment.id))).write(
        AttachmentsCompanion(
          filePath: Value(main.destinationPath),
          thumbnailPath: Value(
            thumbnail?.copy == null ? null : thumbnail?.destinationPath,
          ),
        ),
      );
    }
    _observeImportRecovery('attachment_inventory', count: rows.length);
    _observeImportRecovery(
      'attachment_main_unavailable',
      count: unavailableMainFiles,
    );
    _observeImportRecovery(
      'attachment_main_outside_root',
      count: outsideRootMainFiles,
    );
    _observeImportRecovery(
      'attachment_thumbnail_unavailable',
      count: unavailableThumbnails,
    );
    _observeImportRecovery(
      'attachment_thumbnail_outside_root',
      count: outsideRootThumbnails,
    );
    return copies;
  }

  Future<_PreparedOwnedFile> _prepareAttachmentFile({
    required String sourcePath,
    required Directory guestRoot,
    required Directory targetRoot,
    required String suggestedName,
    required List<String> destinationSegments,
  }) async {
    return _prepareOwnedFileCopy(
      sourcePath: sourcePath,
      guestRoot: guestRoot,
      targetRoot: targetRoot,
      suggestedName: suggestedName,
      destinationSegments: destinationSegments,
    );
  }

  Future<List<_OwnedFileCopy>> _prepareAgentWorkspaceRebase(
    AppDatabase stagedDatabase,
  ) async {
    final workspaceFiles = await stagedDatabase
        .select(stagedDatabase.agentWorkspaceFiles)
        .get();
    final revisions = await stagedDatabase
        .select(stagedDatabase.agentArtifactRevisions)
        .get();
    if (workspaceFiles.isEmpty && revisions.isEmpty) return const [];
    final guestRoot = await _agentWorkspaceRootResolver(
      const LocalDataIdentity.guest(),
    );
    final targetRoot = await _agentWorkspaceRootResolver(_targetIdentity);
    final copies = <_OwnedFileCopy>[];
    var unavailableWorkspaceFiles = 0;
    var outsideRootWorkspaceFiles = 0;
    var unavailableArtifactRevisions = 0;
    var outsideRootArtifactRevisions = 0;
    for (final file in workspaceFiles) {
      final prepared = await _prepareOwnedFileCopy(
        sourcePath: file.filePath,
        guestRoot: guestRoot,
        targetRoot: targetRoot,
        suggestedName: file.fileName,
        destinationSegments: ['workspace-files', '${file.id}'],
      );
      if (prepared.copy != null) {
        copies.add(prepared.copy!);
      } else if (prepared.unavailableReason ==
          _OwnedFileUnavailableReason.outsideRoot) {
        outsideRootWorkspaceFiles++;
      } else {
        unavailableWorkspaceFiles++;
      }
      await (stagedDatabase.update(
        stagedDatabase.agentWorkspaceFiles,
      )..where((table) => table.id.equals(file.id))).write(
        AgentWorkspaceFilesCompanion(filePath: Value(prepared.destinationPath)),
      );
    }

    for (final revision in revisions) {
      final prepared = await _prepareOwnedFileCopy(
        sourcePath: revision.filePath,
        guestRoot: guestRoot,
        targetRoot: targetRoot,
        suggestedName: p.basename(revision.filePath),
        destinationSegments: ['artifact-revisions', '${revision.id}'],
      );
      if (prepared.copy != null) {
        copies.add(prepared.copy!);
      } else if (prepared.unavailableReason ==
          _OwnedFileUnavailableReason.outsideRoot) {
        outsideRootArtifactRevisions++;
      } else {
        unavailableArtifactRevisions++;
      }
      await (stagedDatabase.update(
        stagedDatabase.agentArtifactRevisions,
      )..where((table) => table.id.equals(revision.id))).write(
        AgentArtifactRevisionsCompanion(
          filePath: Value(prepared.destinationPath),
        ),
      );
    }
    _observeImportRecovery(
      'agent_workspace_file_unavailable',
      count: unavailableWorkspaceFiles,
    );
    _observeImportRecovery(
      'agent_workspace_file_outside_root',
      count: outsideRootWorkspaceFiles,
    );
    _observeImportRecovery(
      'agent_artifact_revision_unavailable',
      count: unavailableArtifactRevisions,
    );
    _observeImportRecovery(
      'agent_artifact_revision_outside_root',
      count: outsideRootArtifactRevisions,
    );
    return copies;
  }

  Future<List<_OwnedFileCopy>> _prepareProjectVaultRebase(
    AppDatabase stagedDatabase,
  ) async {
    final projectFiles = await stagedDatabase
        .select(stagedDatabase.projectFiles)
        .get();
    final revisions = await stagedDatabase
        .select(stagedDatabase.projectFileRevisions)
        .get();
    if (projectFiles.isEmpty && revisions.isEmpty) return const [];
    final guestRoot = await _projectVaultRootResolver(
      const LocalDataIdentity.guest(),
    );
    final targetRoot = await _projectVaultRootResolver(_targetIdentity);
    final copies = <_OwnedFileCopy>[];
    var unavailableProjectFiles = 0;
    var outsideRootProjectFiles = 0;
    var unavailableProjectRevisions = 0;
    var outsideRootProjectRevisions = 0;
    for (final file in projectFiles) {
      final prepared = await _prepareOwnedFileCopy(
        sourcePath: file.filePath,
        guestRoot: guestRoot,
        targetRoot: targetRoot,
        suggestedName: file.fileName,
        destinationSegments: ['project-files', '${file.id}'],
      );
      if (prepared.copy != null) {
        copies.add(prepared.copy!);
      } else if (prepared.unavailableReason ==
          _OwnedFileUnavailableReason.outsideRoot) {
        outsideRootProjectFiles++;
      } else {
        unavailableProjectFiles++;
      }
      await (stagedDatabase.update(
        stagedDatabase.projectFiles,
      )..where((table) => table.id.equals(file.id))).write(
        ProjectFilesCompanion(filePath: Value(prepared.destinationPath)),
      );
    }

    for (final revision in revisions) {
      final prepared = await _prepareOwnedFileCopy(
        sourcePath: revision.filePath,
        guestRoot: guestRoot,
        targetRoot: targetRoot,
        suggestedName: p.basename(revision.filePath),
        destinationSegments: ['project-file-revisions', '${revision.id}'],
      );
      if (prepared.copy != null) {
        copies.add(prepared.copy!);
      } else if (prepared.unavailableReason ==
          _OwnedFileUnavailableReason.outsideRoot) {
        outsideRootProjectRevisions++;
      } else {
        unavailableProjectRevisions++;
      }
      await (stagedDatabase.update(
        stagedDatabase.projectFileRevisions,
      )..where((table) => table.id.equals(revision.id))).write(
        ProjectFileRevisionsCompanion(
          filePath: Value(prepared.destinationPath),
        ),
      );
    }
    _observeImportRecovery(
      'project_file_unavailable',
      count: unavailableProjectFiles,
    );
    _observeImportRecovery(
      'project_file_outside_root',
      count: outsideRootProjectFiles,
    );
    _observeImportRecovery(
      'project_file_revision_unavailable',
      count: unavailableProjectRevisions,
    );
    _observeImportRecovery(
      'project_file_revision_outside_root',
      count: outsideRootProjectRevisions,
    );
    return copies;
  }

  Future<_PreparedOwnedFile> _prepareOwnedFileCopy({
    required String sourcePath,
    required Directory guestRoot,
    required Directory targetRoot,
    required String suggestedName,
    required List<String> destinationSegments,
  }) async {
    final safeSuggestedName = suggestedName
        .replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_')
        .replaceAll(RegExp(r'_+'), '_');
    final unavailableDestination = p.joinAll([
      targetRoot.path,
      ...destinationSegments,
      'unavailable-${safeSuggestedName.isEmpty ? 'asset.bin' : safeSuggestedName}',
    ]);
    final source = File(
      p.isAbsolute(sourcePath)
          ? sourcePath
          : p.join(guestRoot.path, sourcePath),
    );
    if (!await source.exists()) {
      return _PreparedOwnedFile.unavailable(
        destinationPath: unavailableDestination,
        reason: _OwnedFileUnavailableReason.missing,
      );
    }

    final resolvedRoot = await guestRoot.resolveSymbolicLinks();
    final resolvedSource = await source.resolveSymbolicLinks();
    if (resolvedSource == resolvedRoot ||
        !p.isWithin(resolvedRoot, resolvedSource) ||
        p.isWithin(p.join(resolvedRoot, 'accounts'), resolvedSource)) {
      return _PreparedOwnedFile.unavailable(
        destinationPath: unavailableDestination,
        reason: _OwnedFileUnavailableReason.outsideRoot,
      );
    }
    final sourceFile = File(resolvedSource);
    final digest = await _fileDigest(sourceFile);
    final safeName = p
        .basename(resolvedSource)
        .replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final destination = File(
      p.joinAll([
        targetRoot.path,
        ...destinationSegments,
        '${digest.substring(0, 16)}-${safeName.isEmpty ? 'asset.bin' : safeName}',
      ]),
    );
    return _PreparedOwnedFile.available(
      destinationPath: destination.path,
      copy: _OwnedFileCopy(
        source: sourceFile,
        target: destination,
        targetRoot: targetRoot,
        sourceRoot: Directory(resolvedRoot),
        sizeBytes: await sourceFile.length(),
        digest: digest,
      ),
    );
  }

  Future<List<File>> _copyOwnedFiles(List<_OwnedFileCopy> copies) async {
    final created = <File>[];
    var processed = 0;
    _reportImportProgress(
      LegacyGuestImportProgress(
        stage: LegacyGuestImportStage.copyingOwnedFiles,
        processed: processed,
        total: copies.length,
      ),
    );
    try {
      for (final copy in copies) {
        if (await FileSystemEntity.type(
              copy.targetRoot.path,
              followLinks: false,
            ) ==
            FileSystemEntityType.link) {
          throw const _LegacyImportPreflightException(
            LegacyGuestImportOutcome.unsupportedFileAssets,
          );
        }
        await copy.targetRoot.create(recursive: true);
        final resolvedTargetRoot = await copy.targetRoot.resolveSymbolicLinks();
        await copy.target.parent.create(recursive: true);
        final resolvedParent = await copy.target.parent.resolveSymbolicLinks();
        if (resolvedParent != resolvedTargetRoot &&
            !p.isWithin(resolvedTargetRoot, resolvedParent)) {
          throw const _LegacyImportPreflightException(
            LegacyGuestImportOutcome.unsupportedFileAssets,
          );
        }
      }
      await _removeStaleOwnedFileStages(copies);
      for (final copy in copies) {
        final sourceRoot = await copy.sourceRoot.resolveSymbolicLinks();
        final sourcePath = await copy.source.resolveSymbolicLinks();
        if (!p.isWithin(sourceRoot, sourcePath) ||
            p.isWithin(p.join(sourceRoot, 'accounts'), sourcePath) ||
            sourcePath != copy.source.path ||
            await copy.source.length() != copy.sizeBytes) {
          throw const _LegacyImportPreflightException(
            LegacyGuestImportOutcome.unsupportedFileAssets,
          );
        }
        if (copy.digest != await _fileDigest(copy.source)) {
          throw const _LegacyImportPreflightException(
            LegacyGuestImportOutcome.unsupportedFileAssets,
          );
        }
        if (await copy.target.exists()) {
          if (await FileSystemEntity.type(
                copy.target.path,
                followLinks: false,
              ) ==
              FileSystemEntityType.link) {
            throw const _LegacyImportPreflightException(
              LegacyGuestImportOutcome.unsupportedFileAssets,
            );
          }
          if (copy.digest != await _fileDigest(copy.target)) {
            throw const _LegacyImportPreflightException(
              LegacyGuestImportOutcome.unsupportedFileAssets,
            );
          }
          processed++;
          _reportImportProgress(
            LegacyGuestImportProgress(
              stage: LegacyGuestImportStage.copyingOwnedFiles,
              processed: processed,
              total: copies.length,
            ),
          );
          continue;
        }

        final temporary = File(
          '${copy.target.path}.import-${DateTime.now().microsecondsSinceEpoch}',
        );
        try {
          await copy.source.copy(temporary.path);
          if (copy.digest != await _fileDigest(temporary)) {
            throw StateError('Imported asset byte verification failed');
          }
          await temporary.rename(copy.target.path);
          created.add(copy.target);
        } finally {
          if (await temporary.exists()) {
            await temporary.delete();
          }
        }
        processed++;
        _reportImportProgress(
          LegacyGuestImportProgress(
            stage: LegacyGuestImportStage.copyingOwnedFiles,
            processed: processed,
            total: copies.length,
          ),
        );
      }
      return created;
    } catch (_) {
      await _removeCopiedAssets(created);
      rethrow;
    }
  }

  Future<void> _removeStaleOwnedFileStages(List<_OwnedFileCopy> copies) async {
    final targetsByDirectory = <String, Set<String>>{};
    for (final copy in copies) {
      targetsByDirectory
          .putIfAbsent(copy.target.parent.path, () => <String>{})
          .add(p.basename(copy.target.path));
    }
    for (final group in targetsByDirectory.entries) {
      await for (final entity in Directory(
        group.key,
      ).list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        // Check each delimiter because the target name may itself contain one.
        var delimiter = name.indexOf('.import-');
        while (delimiter >= 0) {
          if (group.value.contains(name.substring(0, delimiter))) {
            await entity.delete();
            break;
          }
          delimiter = name.indexOf('.import-', delimiter + 1);
        }
      }
    }
  }

  Future<void> _removeCopiedAssets(List<File> files) async {
    for (final file in files.reversed) {
      try {
        if (await file.exists()) await file.delete();
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.storageLegacyGuestAssetCleanupDegraded,
          error: error,
        );
      }
    }
  }
}

Future<void> _createEncryptedSnapshot(
  File source,
  File destination,
  LocalDataIdentity identity,
) {
  return AppDatabase.createEncryptedConsistentSnapshot(
    source,
    destination,
    identity,
  );
}

Future<void> _createPortableSnapshot(
  File source,
  File destination,
  LocalDataIdentity identity,
) {
  return AppDatabase.createReadOnlyConsistentSnapshot(
    source,
    destination,
    encryptedIdentity: identity,
  );
}

Future<File> _defaultDatabaseFileResolver(LocalDataIdentity identity) {
  return AppDatabase.getDatabaseFile(identity: identity);
}

Future<Directory> _defaultAttachmentRootResolver(LocalDataIdentity identity) {
  return AppDirectories.getAttachmentsDirectory(identity: identity);
}

Future<Directory> _defaultAgentWorkspaceRootResolver(
  LocalDataIdentity identity,
) {
  return AppDirectories.getAgentWorkspacesDirectory(identity: identity);
}

Future<Directory> _defaultProjectVaultRootResolver(LocalDataIdentity identity) {
  return AppDirectories.getProjectVaultsDirectory(identity: identity);
}

Future<String> _fileDigest(File file) async {
  const isolateThresholdBytes = 64 * 1024;
  if (await file.length() < isolateThresholdBytes) {
    return (await sha256.bind(file.openRead()).first).toString();
  }
  final path = file.path;
  return Isolate.run(() async {
    return (await sha256.bind(File(path).openRead()).first).toString();
  });
}

Future<bool> _tableHasColumn(
  AppDatabase database,
  String table,
  String column,
) async {
  final rows = await database.customSelect('PRAGMA table_info($table)').get();
  return rows.any((row) => row.read<String>('name') == column);
}

Future<bool> _tableHasRows(AppDatabase database, String table) async {
  final row = await database
      .customSelect('SELECT EXISTS(SELECT 1 FROM $table) AS has_rows')
      .getSingle();
  return row.read<int>('has_rows') != 0;
}

Future<bool> _tableHasNonEmptyText(
  AppDatabase database,
  String table,
  String column,
) async {
  final row = await database
      .customSelect(
        'SELECT EXISTS(SELECT 1 FROM $table '
        "WHERE COALESCE($column, '') != '') AS has_rows",
      )
      .getSingle();
  return row.read<int>('has_rows') != 0;
}

/// An unedited built-in is the same seed every device already has. Queueing
/// it would push the guest's seed over another device's real edit of it.
Future<void> _unqueueUneditedBuiltInSeeds(AppDatabase database) async {
  final builtIns =
      await (database.select(database.systemPrompts)
            ..where((prompt) => prompt.isBuiltIn.equals(true))
            ..where((prompt) => prompt.isDeleted.equals(false))
            ..where((prompt) => prompt.syncId.isNotNull()))
          .get();
  for (final prompt in builtIns) {
    if (!_isUneditedBuiltInSeed(prompt)) continue;
    final canonical = builtInSystemPromptSyncId(prompt.builtInKey!);
    // Only the canonical row is the shared seed; a duplicate is its own
    // persona and still needs uploading.
    if (prompt.syncId != canonical) continue;
    await (database.update(database.systemPrompts)
          ..where((row) => row.id.equals(prompt.id)))
        .write(const SystemPromptsCompanion(pendingSync: Value(false)));
  }
}

bool _isUneditedBuiltInSeed(SystemPrompt prompt) {
  final key = prompt.builtInKey;
  final seed = key == null ? null : builtInPromptsByKey[key];
  return seed != null &&
      prompt.name == seed.name &&
      prompt.content == seed.content &&
      prompt.icon == seed.icon &&
      !prompt.isDefault &&
      prompt.defaultModelKey == null;
}

Future<void> _disableImportedSync(AppDatabase database) async {
  await database.transaction(() async {
    await stripDeviceLocalMessageAuthority(database);
    await database.customStatement('DELETE FROM sync_queue');
    await database.customStatement('DELETE FROM sync_state');
    await database.customStatement(
      'INSERT INTO sync_state (entity_type, sync_enabled) VALUES (?, 0)',
      [LegacyGuestWorkspaceService._installedImportMarker],
    );
    await database.customStatement('DELETE FROM subscription_cache');
    await database.customStatement('DELETE FROM connector_sync_cursors');
    await database.customStatement('DELETE FROM connector_items');
    await database.customStatement('DELETE FROM connector_accounts');
    await database.customStatement('DELETE FROM legacy_migration_stash');
    await _detachRuntimeSync(database);

    await database.customStatement('''
      UPDATE folders
      SET sync_id = NULL, synced_at = NULL, local_revision = 0,
          pending_sync = 0
    ''');
    await database.customStatement('''
      UPDATE conversations
      SET sync_id = NULL, synced_at = NULL, local_revision = 0,
          pending_sync = 0
    ''');
    await database.customStatement('''
      UPDATE messages
      SET sync_id = NULL, synced_at = NULL, local_revision = 0,
          pending_sync = 0
    ''');
    // Persona identity is globally unique and stable. Re-minting it would
    // duplicate every imported persona in the account's cloud copy.
    await database.customStatement('''
      UPDATE system_prompts
      SET pending_sync = 1, local_revision = 0
      WHERE sync_id IS NOT NULL
    ''');
    await _unqueueUneditedBuiltInSeeds(database);
    await database.customStatement('UPDATE attachments SET sync_id = NULL');
    await database.customStatement('''
      UPDATE tool_data
      SET sync_id = NULL, local_revision = 0, pending_sync = 0
    ''');
    await database.customStatement('''
      UPDATE agent_memories
      SET sync_id = NULL, local_revision = 0, pending_sync = 0
    ''');
    await database.customStatement('''
      UPDATE cost_events
      SET sync_id = NULL, conversation_sync_id = NULL,
          message_sync_id = NULL, pending_sync = 0
    ''');
    await database.customStatement('''
      UPDATE projects
      SET sync_id = NULL, local_revision = 0, pending_sync = 0
    ''');
    await database.customStatement('''
      UPDATE agent_runs
      SET sync_id = NULL, local_revision = 0, pending_sync = 0
    ''');
    await database.customStatement('''
      UPDATE agent_workspace_files
      SET sync_id = NULL, local_revision = 0, pending_sync = 0
    ''');
    await database.customStatement('''
      UPDATE agent_skill_recipes
      SET sync_id = NULL, local_revision = 0, pending_sync = 0
    ''');
    await database.customStatement('''
      UPDATE project_files
      SET sync_id = NULL, local_revision = 0, pending_sync = 0
    ''');
  });
}

Future<String> _syncContentSignature(AppDatabase database) async {
  return (await _syncContentProfile(database)).signature;
}

Future<_SyncContentProfile> _syncContentProfile(
  AppDatabase database, {
  bool normalizeLegacyInferenceQuarantine = false,
  bool normalizeLegacyConversationKind = false,
}) async {
  final tables = <String, _SyncContentTableProfile>{};
  final meaningful = await _meaningfulRowPredicates(database);
  for (final tableEntry
      in LegacyGuestWorkspaceService._syncContentIgnoredColumns.entries) {
    final tableSignatures = <String>[];
    final columnValues = <String, List<String>>{};
    if (await database.tableExists(tableEntry.key)) {
      int? cursor;
      while (true) {
        final predicates = <String>[
          if (tableEntry.key == 'system_prompts') meaningful[tableEntry.key]!,
          if (cursor != null) 'rowid > ?',
        ];
        final rows = await database
            .customSelect(
              'SELECT *, rowid AS __profile_rowid FROM ${tableEntry.key}'
              '${predicates.isEmpty ? '' : ' WHERE ${predicates.join(' AND ')}'}'
              ' ORDER BY rowid LIMIT 128',
              variables: [if (cursor != null) Variable<int>(cursor)],
            )
            .get();
        if (rows.isEmpty) break;
        cursor = rows.last.read<int>('__profile_rowid');
        final page = await _digestSyncContentPage(
          tableEntry.key,
          tableEntry.value,
          [for (final row in rows) Map<String, Object?>.from(row.data)],
          normalizeLegacyInferenceQuarantine,
          normalizeLegacyConversationKind,
        );
        tableSignatures.addAll(page.rows);
        for (final column in page.columns.entries) {
          columnValues.putIfAbsent(column.key, () => []).addAll(column.value);
        }
      }
    }
    tables[tableEntry.key] = await _aggregateSyncContentTable(
      tableSignatures,
      columnValues,
    );
  }
  // Signatures are internal, recomputed proofs, never persisted or sent on the
  // wire. Compose table digests so the caller retains no content-sized strings.
  final signatures = [
    for (final table in tables.entries) '${table.key}:${table.value.signature}',
  ]..sort();
  return _SyncContentProfile(
    signature: sha256.convert(utf8.encode(signatures.join('\n'))).toString(),
    tables: tables,
  );
}

// Keep isolate closures outside the database-owning scope: only one bounded
// page crosses the isolate boundary, and only fixed-size hashes come back.
Future<_SyncContentPageDigests> _digestSyncContentPage(
  String table,
  Set<String> ignoredColumns,
  List<Map<String, Object?>> rows,
  bool normalizeLegacyInferenceQuarantine,
  bool normalizeLegacyConversationKind,
) => Isolate.run(() {
  final rowDigests = <String>[];
  final columnDigests = <String, List<String>>{};
  for (final content in rows) {
    content.remove('__profile_rowid');
    if (table == 'workspace_files') {
      final project = content['legacy_project_file_id'];
      final agent = content['legacy_agent_workspace_file_id'];
      if (project != null) content['file_uuid'] = 'legacy_project:$project';
      if (agent != null) content['file_uuid'] = 'legacy_agent:$agent';
    }
    if (normalizeLegacyConversationKind && table == 'conversations') {
      content.putIfAbsent('kind', () => ConversationKind.local.name);
    }
    if (normalizeLegacyInferenceQuarantine &&
        table == 'agent_memories' &&
        LegacyGuestWorkspaceService._durableInferenceQuarantineMemoryUuids
            .contains(content['memory_uuid']) &&
        !_sqliteBool(content['is_deleted']) &&
        _sqliteBool(content['include_in_hydration'])) {
      content['include_in_hydration'] = 0;
      content['updated_by'] = 'migration';
    }
    content.removeWhere((key, _) => ignoredColumns.contains(key));
    final keys = content.keys.toList()..sort();
    rowDigests.add(
      sha256
          .convert(
            utf8.encode(
              jsonEncode({for (final key in keys) key: content[key]}),
            ),
          )
          .toString(),
    );
    for (final key in keys) {
      columnDigests
          .putIfAbsent(key, () => [])
          .add(
            sha256.convert(utf8.encode(jsonEncode(content[key]))).toString(),
          );
    }
  }
  return _SyncContentPageDigests(rowDigests, columnDigests);
});

Future<_SyncContentTableProfile> _aggregateSyncContentTable(
  List<String> rows,
  Map<String, List<String>> columns,
) => Isolate.run(() {
  String aggregate(List<String> digests) {
    digests.sort();
    return sha256.convert(utf8.encode(digests.join('\n'))).toString();
  }

  return _SyncContentTableProfile(
    rowCount: rows.length,
    signature: aggregate(rows),
    columnDigests: {
      for (final column in columns.entries) column.key: aggregate(column.value),
    },
  );
});

final class _SyncContentPageDigests {
  const _SyncContentPageDigests(this.rows, this.columns);
  final List<String> rows;
  final Map<String, List<String>> columns;
}

Future<int> _databaseSchemaVersion(AppDatabase database) async {
  final row = await database.customSelect('PRAGMA user_version').getSingle();
  return row.read<int>('user_version');
}

bool _sqliteBool(Object? value) => value == true || value == 1;

final class _SyncContentProfile {
  const _SyncContentProfile({required this.signature, required this.tables});

  final String signature;
  final Map<String, _SyncContentTableProfile> tables;
}

final class _SyncContentTableProfile {
  const _SyncContentTableProfile({
    required this.rowCount,
    required this.signature,
    required this.columnDigests,
  });

  final int rowCount;
  final String signature;
  final Map<String, String> columnDigests;
}

Future<Map<String, List<Map<String, Object?>>>> _readSyncMetadata(
  AppDatabase database,
) async {
  final result = <String, List<Map<String, Object?>>>{};
  for (final tableEntry
      in LegacyGuestWorkspaceService._syncMetadataColumns.entries) {
    if (!await database.tableExists(tableEntry.key)) {
      result[tableEntry.key] = const [];
      continue;
    }
    final columns = ['id', ...tableEntry.value];
    final rows = await database
        .customSelect(
          'SELECT ${columns.join(', ')} FROM ${tableEntry.key} ORDER BY id',
        )
        .get();
    result[tableEntry.key] = [
      for (final row in rows) Map<String, Object?>.from(row.data),
    ];
  }
  return result;
}

Future<List<Map<String, Object?>>> _readRawRows(
  AppDatabase database,
  String table,
) async {
  final rows = await database.customSelect('SELECT * FROM $table').get();
  return [for (final row in rows) Map<String, Object?>.from(row.data)];
}

Future<void> _insertRawRow(
  AppDatabase database,
  String table,
  Map<String, Object?> row,
) async {
  final columns = row.keys.toList();
  await database.customStatement(
    'INSERT INTO $table (${columns.join(', ')}) '
    'VALUES (${List.filled(columns.length, '?').join(', ')})',
    [for (final column in columns) row[column]],
  );
}

String _canonicalRows(Object? value) {
  if (value is Map) {
    final entries = value.entries.toList()
      ..sort(
        (left, right) => left.key.toString().compareTo(right.key.toString()),
      );
    return jsonEncode({
      for (final entry in entries)
        entry.key.toString(): _canonicalRows(entry.value),
    });
  }
  if (value is List) {
    final rows = value.map(_canonicalRows).toList()..sort();
    return jsonEncode(rows);
  }
  return jsonEncode(value);
}

final class _OwnedSyncIdentitySnapshot {
  const _OwnedSyncIdentitySnapshot({
    required this.contentProfile,
    required this.metadata,
    required this.queue,
    required this.state,
    required this.queueHasAttemptMarker,
  });

  final _SyncContentProfile contentProfile;
  final Map<String, List<Map<String, Object?>>> metadata;
  final List<Map<String, Object?>> queue;
  final List<Map<String, Object?>> state;
  final bool queueHasAttemptMarker;

  List<Map<String, Object?>> get queueForRestore => queueHasAttemptMarker
      ? queue
      : [
          for (final row in queue)
            <String, Object?>{...row, 'has_attempted_write': 1},
        ];
}

final class _PreparedOwnedFile {
  const _PreparedOwnedFile.available({
    required this.destinationPath,
    required _OwnedFileCopy this.copy,
  }) : unavailableReason = null;

  const _PreparedOwnedFile.unavailable({
    required this.destinationPath,
    required _OwnedFileUnavailableReason reason,
  }) : copy = null,
       unavailableReason = reason;

  final String destinationPath;
  final _OwnedFileCopy? copy;
  final _OwnedFileUnavailableReason? unavailableReason;
}

enum _OwnedFileUnavailableReason { missing, outsideRoot }

final class _OwnedFileCopy {
  const _OwnedFileCopy({
    required this.source,
    required this.target,
    required this.targetRoot,
    required this.sourceRoot,
    required this.sizeBytes,
    required this.digest,
  });

  final File source;
  final File target;
  final Directory targetRoot;
  final Directory sourceRoot;
  final int sizeBytes;
  final String digest;
}

final class _InitialSyncQueueCoverageException
    with LoggableError
    implements Exception {
  const _InitialSyncQueueCoverageException();

  @override
  String get errorCode => AppErrorCode.initialSyncQueueIncomplete;
}

final class _LegacyImportPreflightException
    with LoggableError
    implements Exception {
  const _LegacyImportPreflightException(this.outcome);

  final LegacyGuestImportOutcome outcome;

  @override
  String get errorCode => switch (outcome) {
    LegacyGuestImportOutcome.noLegacyData =>
      AppErrorCode.legacyImportNoLegacyData,
    LegacyGuestImportOutcome.explicitChoiceRequired =>
      AppErrorCode.legacyImportExplicitChoiceRequired,
    LegacyGuestImportOutcome.unsupportedTargetConflict =>
      AppErrorCode.legacyImportTargetConflict,
    LegacyGuestImportOutcome.backupConfigurationConflict =>
      AppErrorCode.legacyImportBackupConfigurationConflict,
    LegacyGuestImportOutcome.unsupportedFileAssets =>
      AppErrorCode.legacyImportUnsupportedFileAssets,
    LegacyGuestImportOutcome.imported => AppErrorCode.legacyImportCompleted,
    LegacyGuestImportOutcome.importedAwaitingSyncConfirmation =>
      AppErrorCode.legacyImportAwaitingSyncConfirmation,
    LegacyGuestImportOutcome.installFailedRolledBack =>
      AppErrorCode.legacyImportInstallFailedRolledBack,
    LegacyGuestImportOutcome.installFailedBlocked =>
      AppErrorCode.legacyImportInstallFailedBlocked,
  };

  @override
  Map<String, LogValue> get fields => {'importOutcome': LogValue.name(outcome)};
}

final class _LegacyGuestWorkspaceInspection {
  const _LegacyGuestWorkspaceInspection({
    required this.rowCount,
    required this.ownershipAllowsAutomaticImport,
    required this.ownsLinkedSyncState,
  });

  final int rowCount;
  final bool ownershipAllowsAutomaticImport;
  final bool ownsLinkedSyncState;
}

final class _LegacyGuestBackupCarryover {
  const _LegacyGuestBackupCarryover({
    required this.configuration,
    required this.encryptionEnabled,
    required this.scheduledSettings,
  });

  final BackupEncryptionConfiguration configuration;
  final bool encryptionEnabled;
  final ScheduledBackupSettings scheduledSettings;
}

bool _isCompletedChoice(LegacyGuestWorkspaceChoice? choice) {
  return choice == LegacyGuestWorkspaceChoice.importCompleted ||
      choice == LegacyGuestWorkspaceChoice.automaticImportCompleted;
}

/// Process-wide preferences cache loaded before the production widget tree.
///
/// A null default keeps alternate/test entrypoints fail-closed unless they
/// explicitly provide the already-loaded cache.
final legacyGuestWorkspacePreferencesProvider = Provider<SharedPreferences?>(
  (_) => null,
);

final legacyGuestWorkspaceCompletedChoiceProvider = Provider.autoDispose
    .family<LegacyGuestWorkspaceChoice?, LocalDataIdentity>((ref, identity) {
      final preferences = ref.watch(legacyGuestWorkspacePreferencesProvider);
      if (preferences == null) return null;
      final value = preferences.getString(
        localDataPreferenceKey(identity, _legacyGuestWorkspaceChoiceKey),
      );
      final choice = _legacyGuestWorkspaceChoiceFromValue(value);
      return _isCompletedChoice(choice) ? choice : null;
    });

final legacyGuestWorkspaceDetectionProvider =
    FutureProvider.autoDispose<LegacyGuestWorkspaceDetection>((ref) async {
      try {
        return await ref.watch(legacyGuestWorkspaceServiceProvider).detect();
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.settingsLegacyGuestWorkspaceDetectionFailed,
          error: error,
          stackTrace: stackTrace,
        );
        rethrow;
      }
    });

typedef LegacyGuestWorkspaceAutomaticImporter =
    Future<LegacyGuestImportResult> Function({bool manualRetry});

typedef LegacyGuestWorkspaceSyncConfirmer =
    Future<LegacyGuestSyncConfirmationResult> Function();
typedef LegacyGuestWorkspaceOwnedMirrorResumer =
    Future<LegacyGuestSyncConfirmationResult> Function();

final legacyGuestWorkspaceAutomaticImporterProvider =
    Provider<LegacyGuestWorkspaceAutomaticImporter>((ref) {
      final sessionAttemptsByNamespace = <String, int>{};
      final importsInFlight = <String>{};
      return ({bool manualRetry = false}) async {
        final detection = await ref.read(
          legacyGuestWorkspaceDetectionProvider.future,
        );
        final manualRetryEligible =
            detection.hasLegacyData &&
            detection.targetIsEmpty &&
            !detection.hasTargetBackupConflict &&
            (detection.choice ==
                    LegacyGuestWorkspaceChoice.automaticImportRequested ||
                detection.choice == LegacyGuestWorkspaceChoice.importRequested);
        if (!detection.automaticImportEligible &&
            !(manualRetry && manualRetryEligible)) {
          return const LegacyGuestImportResult(
            outcome: LegacyGuestImportOutcome.explicitChoiceRequired,
          );
        }
        final service = ref.read(legacyGuestWorkspaceServiceProvider);
        final namespace = service._targetIdentity.namespace;
        if (namespace == null || importsInFlight.contains(namespace)) {
          return const LegacyGuestImportResult(
            outcome: LegacyGuestImportOutcome.explicitChoiceRequired,
          );
        }
        importsInFlight.add(namespace);
        try {
          final sessionAttempts = sessionAttemptsByNamespace[namespace] ?? 0;
          int previousPersistentAttempts;
          if (manualRetry) {
            previousPersistentAttempts = await service
                ._automaticImportAttemptCount();
          } else {
            if (sessionAttempts >= _legacyGuestWorkspaceAutomaticAttemptLimit) {
              return const LegacyGuestImportResult(
                outcome: LegacyGuestImportOutcome.explicitChoiceRequired,
              );
            }
            final reserved = await service._reserveAutomaticImportAttempt();
            if (reserved == null) {
              return const LegacyGuestImportResult(
                outcome: LegacyGuestImportOutcome.explicitChoiceRequired,
              );
            }
            previousPersistentAttempts = reserved;
            sessionAttemptsByNamespace[namespace] = sessionAttempts + 1;
          }
          if (detection.choice == null) {
            await service.recordChoice(
              LegacyGuestWorkspaceChoice.automaticImportRequested,
            );
          }
          final attempt =
              manualRetry ||
                  previousPersistentAttempts > 0 ||
                  sessionAttempts > 0
              ? LegacyGuestMigrationAttempt.retry
              : LegacyGuestMigrationAttempt.initial;
          LegacyGuestImportResult result;
          try {
            result = await service.importGuestWorkspace();
          } catch (error) {
            _logLegacyGuestMigrationOutcome(
              service: service,
              migrationOutcome: LegacyGuestMigrationOutcome.failed,
              attempt: attempt,
            );
            try {
              final snapshot = service.migrationTelemetrySnapshot;
              ref
                  .read(sentryServiceProvider)
                  .captureLegacyGuestMigrationOutcome(
                    outcome: LegacyGuestMigrationOutcome.failed,
                    stage: snapshot.stage.name,
                    sanitizedErrorType:
                        snapshot.sanitizedErrorType ??
                        error.runtimeType.toString(),
                    schemaFrom: snapshot.schemaFrom,
                    schemaTo: snapshot.schemaTo,
                    itemCount: snapshot.itemCount,
                    elapsedMs: snapshot.elapsedMs,
                    attempt: attempt,
                  );
            } catch (captureError, captureStackTrace) {
              AppLogger.instance.event(
                LogEvents.analyticsSentryCaptureDegraded,
                fields: {'phase': LogValue.token('migration_failure_outcome')},
                error: captureError,
                stackTrace: captureStackTrace,
              );
            }
            rethrow;
          }
          final snapshot = service.migrationTelemetrySnapshot;
          final outcome = switch (result.outcome) {
            LegacyGuestImportOutcome.imported ||
            LegacyGuestImportOutcome.importedAwaitingSyncConfirmation =>
              snapshot.persistingCompletionFailed
                  ? LegacyGuestMigrationOutcome.degraded
                  : LegacyGuestMigrationOutcome.success,
            LegacyGuestImportOutcome.explicitChoiceRequired =>
              LegacyGuestMigrationOutcome.fallback,
            _ => LegacyGuestMigrationOutcome.failed,
          };
          _logLegacyGuestMigrationOutcome(
            service: service,
            migrationOutcome: outcome,
            importOutcome: result.outcome,
            attempt: attempt,
          );
          try {
            ref
                .read(sentryServiceProvider)
                .captureLegacyGuestMigrationOutcome(
                  outcome: outcome,
                  stage: snapshot.stage.name,
                  sanitizedErrorType: snapshot.sanitizedErrorType,
                  schemaFrom: snapshot.schemaFrom,
                  schemaTo: snapshot.schemaTo,
                  itemCount: snapshot.itemCount,
                  elapsedMs: snapshot.elapsedMs,
                  attempt: attempt,
                );
          } catch (captureError, captureStackTrace) {
            AppLogger.instance.event(
              LogEvents.analyticsSentryCaptureDegraded,
              fields: {'phase': LogValue.token('migration_handled_outcome')},
              error: captureError,
              stackTrace: captureStackTrace,
            );
          }
          return result;
        } finally {
          importsInFlight.remove(namespace);
        }
      };
    });

void _logLegacyGuestMigrationOutcome({
  required LegacyGuestWorkspaceService service,
  required LegacyGuestMigrationOutcome migrationOutcome,
  required LegacyGuestMigrationAttempt attempt,
  LegacyGuestImportOutcome? importOutcome,
}) {
  final snapshot = service.migrationTelemetrySnapshot;
  (service._diagnosticLogger ?? AppLogger.instance).event(
    LogEvents.recoveryLegacyGuestImportObserved,
    fields: {
      'migrationOutcome': LogValue.name(migrationOutcome),
      if (importOutcome != null) 'importOutcome': LogValue.name(importOutcome),
      'stage': LogValue.name(snapshot.stage),
      'attempt': LogValue.name(attempt),
    },
    releaseVisible: true,
  );
}

final legacyGuestWorkspaceSyncConfirmerProvider =
    Provider<LegacyGuestWorkspaceSyncConfirmer>((ref) {
      return () => ref.read(legacyGuestWorkspaceServiceProvider).confirmSync();
    });

final legacyGuestWorkspaceOwnedMirrorResumerProvider =
    Provider<LegacyGuestWorkspaceOwnedMirrorResumer>((ref) {
      return () => ref
          .read(legacyGuestWorkspaceServiceProvider)
          .resumeOwnedRemoteMirror();
    });

final legacyGuestWorkspaceServiceProvider =
    Provider<LegacyGuestWorkspaceService>((ref) {
      final identity = ref.watch(localDataIdentityProvider);
      if (!identity.isAuthenticated) {
        throw StateError(
          'Legacy Guest workspace service requires authentication',
        );
      }
      final partitionController = ref.read(
        localDataPartitionControllerProvider.notifier,
      );
      final confirmationController = ref.read(
        localDataSyncConfirmationProvider.notifier,
      );
      return LegacyGuestWorkspaceService(
        targetIdentity: identity,
        targetDatabase: ref.watch(databaseProvider),
        syncQueueManager: ref.watch(syncQueueManagerProvider),
        ownershipGuard: ref.watch(syncIdentityGuardProvider),
        replaceDatabase:
            ({
              required prepare,
              required install,
              required canResumePreviousDatabase,
              finalizeBeforeCommit,
              rollbackSidecars,
              onStage,
            }) {
              return partitionController.replaceActiveDatabase(
                prepare: prepare,
                install: install,
                canResumePreviousDatabase: canResumePreviousDatabase,
                finalizeBeforeCommit: finalizeBeforeCommit,
                rollbackSidecars: rollbackSidecars,
                onStage: onStage,
              );
            },
        hasAnyRemoteSyncRows: () =>
            ref.read(syncAuthProvider).hasAnyRemoteSyncRows(),
        isSyncConfirmationRequired: () async =>
            confirmationController.isRequiredFor(identity),
        requireSyncConfirmation: () =>
            confirmationController.requireConfirmation(identity),
        clearSyncConfirmation: () => confirmationController.confirm(identity),
        guestSecureStorage: SecureStorageService(
          localDataIdentity: const LocalDataIdentity.guest(),
        ),
        targetSecureStorage: ref.watch(secureStorageProvider),
      );
    });

/// Default reader for the per-install ownership-label secret.
///
/// Returns null rather than creating one: a missing secret means labels cannot
/// be evaluated, and inventing one here would silently invalidate every label
/// already written on this device.
Future<String?> _defaultInstallSecretReader() {
  return SecureStorageService().readWorkspaceOwnerInstallSecret();
}

Future<String> _defaultAppVersionReader() async {
  final packageInfo = await PackageInfo.fromPlatform();
  return '${packageInfo.version}+${packageInfo.buildNumber}';
}

Future<void> _validateGuestSource(File source) {
  return AppDatabase.validateRestoreCandidate(
    source,
    encryptedIdentity: const LocalDataIdentity.guest(),
  );
}
