// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import 'tables.dart';

// ============ Agent runtime v2 (v57) ============

/// Device-local. One `chat` session per conversation; child/review/scheduled
/// sessions are separate rows. Never synced; excluded from backups.
class AgentSessions extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get sessionUuid => text().withLength(min: 36, max: 36).unique()();
  TextColumn get kind => text()();
  IntColumn get conversationId => integer().nullable().references(
    Conversations,
    #id,
    onDelete: KeyAction.cascade,
  )();
  IntColumn get parentSessionId => integer().nullable().references(
    AgentSessions,
    #id,
    onDelete: KeyAction.setNull,
  )();
  IntColumn get parentRunId => integer().nullable().references(
    AgentRuns,
    #id,
    onDelete: KeyAction.setNull,
  )();
  IntColumn get scheduleJobId => integer().nullable().references(
    AgentScheduleJobs,
    #id,
    onDelete: KeyAction.setNull,
  )();
  TextColumn get frozenPromptJson => text().nullable()();
  IntColumn get compressionCount => integer().withDefault(const Constant(0))();
  IntColumn get userTurnCount => integer().withDefault(const Constant(0))();
  IntColumn get turnsSinceMemory => integer().withDefault(const Constant(0))();
  IntColumn get itersSinceSkill => integer().withDefault(const Constant(0))();
  TextColumn get todoJson => text().nullable()();
  TextColumn get stateJson => text().nullable()();
  DateTimeColumn get lastModelCallAt => dateTime().nullable()();
  IntColumn get lastPromptTokens => integer().nullable()();
  IntColumn get activeTurnRunId => integer().nullable().references(
    AgentRuns,
    #id,
    onDelete: KeyAction.setNull,
  )();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  @override
  List<String> get customConstraints => const [
    "CHECK (kind IN ('chat','child','review','scheduled'))",
    "CHECK (kind != 'chat' OR conversation_id IS NOT NULL)",
    'CHECK (compression_count >= 0 AND user_turn_count >= 0 AND turns_since_memory >= 0 AND iters_since_skill >= 0)',
  ];
}

/// Device-local model transcript (Hermes-shaped rows).
class AgentSessionMessages extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get sessionId =>
      integer().references(AgentSessions, #id, onDelete: KeyAction.cascade)();
  IntColumn get seq => integer()();
  TextColumn get role => text()();
  TextColumn get kind => text()();
  TextColumn get contentJson => text()();
  TextColumn get toolCallsJson => text().nullable()();
  TextColumn get toolCallId => text().withLength(max: 200).nullable()();
  TextColumn get toolName => text().withLength(max: 128).nullable()();
  TextColumn get reasoningText => text().nullable()();
  TextColumn get providerReplayJson => text().nullable()();
  BoolColumn get active => boolean().withDefault(const Constant(true))();
  IntColumn get copyOfId => integer().nullable().references(
    AgentSessionMessages,
    #id,
    onDelete: KeyAction.setNull,
  )();
  IntColumn get turnRunId => integer().nullable().references(
    AgentRuns,
    #id,
    onDelete: KeyAction.setNull,
  )();
  IntColumn get chatMessageId => integer().nullable().references(
    Messages,
    #id,
    onDelete: KeyAction.setNull,
  )();
  TextColumn get effect => text().withDefault(const Constant('none'))();
  TextColumn get displayJson => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  @override
  List<String> get customConstraints => const [
    'UNIQUE (session_id, seq)',
    'CHECK (seq >= 1)',
    "CHECK (role IN ('user','assistant','tool','notice'))",
    "CHECK (kind IN ('normal','steer','compactionSummary','runtimeNudge','syntheticToolResult','scheduledDelivery','notice'))",
    "CHECK (effect IN ('none','executed','unknown'))",
    "CHECK (role != 'tool' OR (tool_call_id IS NOT NULL AND tool_name IS NOT NULL))",
    "CHECK ((role = 'notice') = (kind = 'notice'))",
  ];
}

/// Synced (R7). Skill package head; SKILL.md = frontmatter + body.
class AgentSkills extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text().withLength(min: 1, max: 64)();
  TextColumn get category => text().withLength(max: 64).nullable()();
  TextColumn get description => text().withLength(min: 1, max: 1024)();
  TextColumn get frontmatterJson =>
      text()(); // ordered map, unknown keys preserved
  TextColumn get body => text()();
  TextColumn get provenance => text()();
  TextColumn get state => text().withDefault(const Constant('active'))();
  BoolColumn get pinned => boolean().withDefault(const Constant(false))();
  IntColumn get viewCount => integer().withDefault(const Constant(0))();
  IntColumn get useCount => integer().withDefault(const Constant(0))();
  IntColumn get patchCount => integer().withDefault(const Constant(0))();
  DateTimeColumn get lastViewedAt => dateTime().nullable()();
  DateTimeColumn get lastUsedAt => dateTime().nullable()();
  DateTimeColumn get lastPatchedAt => dateTime().nullable()();
  TextColumn get contentHash => text().withLength(min: 64, max: 64)();
  IntColumn get currentVersion => integer().withDefault(const Constant(1))();
  TextColumn get bundledKey => text().withLength(max: 128).nullable()();
  TextColumn get bundledVersion => text().withLength(max: 64).nullable()();
  TextColumn get bundledContentHash => text().withLength(max: 64).nullable()();
  BoolColumn get bundledUpdateAvailable =>
      boolean().withDefault(const Constant(false))();
  IntColumn get legacyRecipeId =>
      integer().nullable()(); // no FK: recipes retire in R10
  TextColumn get createdBy => text().withLength(max: 32)();
  TextColumn get updatedBy => text().withLength(max: 32)();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get archivedAt => dateTime().nullable()();
  TextColumn get syncId => text().nullable()();
  IntColumn get localRevision => integer().withDefault(const Constant(0))();
  BoolColumn get pendingSync => boolean().withDefault(const Constant(false))();
  BoolColumn get isDeleted => boolean().withDefault(const Constant(false))();
  @override
  List<String> get customConstraints => const [
    "CHECK (provenance IN ('bundled','user','agent','imported'))",
    "CHECK (state IN ('active','stale','archived'))",
    "CHECK (name NOT GLOB '*[^a-z0-9_-]*')",
  ];
}

/// Synced (R7). Support files under references/ templates/ scripts/ assets/.
class AgentSkillFiles extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get skillId =>
      integer().references(AgentSkills, #id, onDelete: KeyAction.cascade)();
  TextColumn get path => text().withLength(min: 1, max: 512)();
  TextColumn get kind => text()();
  TextColumn get content => text()(); // UTF-8 text, or base64 when isBinary
  BoolColumn get isBinary => boolean().withDefault(const Constant(false))();
  IntColumn get sizeBytes => integer()();
  TextColumn get contentHash => text().withLength(min: 64, max: 64)();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  TextColumn get syncId => text().nullable()();
  IntColumn get localRevision => integer().withDefault(const Constant(0))();
  BoolColumn get pendingSync => boolean().withDefault(const Constant(false))();
  BoolColumn get isDeleted => boolean().withDefault(const Constant(false))();
  @override
  List<String> get customConstraints => const [
    "CHECK (kind IN ('references','templates','scripts','assets'))",
    'CHECK (size_bytes BETWEEN 0 AND 1048576)',
  ];
}

/// Device-local rollback ledger (≤ 50 per skill, pruned by the repository).
class AgentSkillVersions extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get skillId =>
      integer().references(AgentSkills, #id, onDelete: KeyAction.cascade)();
  IntColumn get versionNumber => integer()();
  TextColumn get snapshotJson => text()(); // full package incl. files
  TextColumn get actor => text().withLength(max: 32)();
  TextColumn get reason => text().withLength(max: 32)();
  IntColumn get learningJobId => integer().nullable().references(
    AgentLearningJobs,
    #id,
    onDelete: KeyAction.setNull,
  )();
  IntColumn get runId => integer().nullable().references(
    AgentRuns,
    #id,
    onDelete: KeyAction.setNull,
  )();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  @override
  List<String> get customConstraints => const [
    'UNIQUE (skill_id, version_number)',
    "CHECK (reason IN ('skill_manage','background_review','refine','curator','user_edit','rollback','bundled_update','import','adopt','migration'))",
  ];
}

/// Device-local persisted background learning / curator jobs.
class AgentLearningJobs extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get jobUuid => text().withLength(min: 36, max: 36).unique()();
  TextColumn get kind => text()();
  TextColumn get status => text()();
  IntColumn get conversationId => integer().nullable().references(
    Conversations,
    #id,
    onDelete: KeyAction.cascade,
  )();
  IntColumn get sessionId => integer().nullable().references(
    AgentSessions,
    #id,
    onDelete: KeyAction.cascade,
  )();
  IntColumn get turnRunId => integer().nullable().references(
    AgentRuns,
    #id,
    onDelete: KeyAction.setNull,
  )();
  IntColumn get reviewRunId => integer().nullable().references(
    AgentRuns,
    #id,
    onDelete: KeyAction.setNull,
  )();
  IntColumn get snapshotThroughSeq => integer().nullable()();
  TextColumn get modelKey => text().nullable()();
  BoolColumn get reviewMemory => boolean().withDefault(const Constant(false))();
  BoolColumn get reviewSkills => boolean().withDefault(const Constant(false))();
  TextColumn get focus => text().nullable()();
  IntColumn get attempts => integer().withDefault(const Constant(0))();
  TextColumn get resultJson => text().nullable()();
  TextColumn get errorCode => text().withLength(max: 64).nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get startedAt => dateTime().nullable()();
  DateTimeColumn get finishedAt => dateTime().nullable()();
  @override
  List<String> get customConstraints => const [
    "CHECK (kind IN ('memoryReview','skillReview','combinedReview','refine','curatorDeterministic','curatorLlm'))",
    "CHECK (status IN ('pending','running','completed','failed','cancelled','skipped'))",
    'CHECK (attempts >= 0)',
  ];
}

/// Synced (R7). Personal Tasks feature.
class Tasks extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get taskUuid => text().withLength(min: 36, max: 36).unique()();
  TextColumn get title => text().withLength(min: 1, max: 500)();
  TextColumn get notes => text().nullable()();
  DateTimeColumn get dueAt => dateTime().nullable()();
  BoolColumn get allDay => boolean().withDefault(const Constant(false))();
  TextColumn get priority => text().withDefault(const Constant('none'))();
  TextColumn get status => text().withDefault(const Constant('open'))();
  DateTimeColumn get completedAt => dateTime().nullable()();
  DateTimeColumn get remindAt => dateTime().nullable()();
  IntColumn get reminderNotificationId =>
      integer().nullable()(); // device-local; never in sync payload
  IntColumn get sourceConversationId => integer().nullable().references(
    Conversations,
    #id,
    onDelete: KeyAction.setNull,
  )();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  TextColumn get legacyMemoryUuid => text().withLength(max: 64).nullable()();
  TextColumn get createdBy =>
      text().withLength(max: 32).withDefault(const Constant('user'))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get deletedAt => dateTime().nullable()();
  TextColumn get syncId => text().nullable()();
  IntColumn get localRevision => integer().withDefault(const Constant(0))();
  BoolColumn get pendingSync => boolean().withDefault(const Constant(false))();
  BoolColumn get isDeleted => boolean().withDefault(const Constant(false))();
  @override
  List<String> get customConstraints => const [
    "CHECK (priority IN ('none','low','medium','high'))",
    "CHECK (status IN ('open','done','cancelled'))",
  ];
}

/// Synced metadata (R7; blobs via the remote blob store). Replaces ProjectFiles,
/// AgentWorkspaceFiles and AgentArtifactRevisions after R8.
class WorkspaceFiles extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get fileUuid => text().withLength(min: 36, max: 36).unique()();
  TextColumn get scope => text()();
  IntColumn get projectId => integer().nullable().references(
    Projects,
    #id,
    onDelete: KeyAction.cascade,
  )();
  IntColumn get conversationId => integer().nullable().references(
    Conversations,
    #id,
    onDelete: KeyAction.cascade,
  )();
  TextColumn get path => text().withLength(min: 1, max: 1024)();
  TextColumn get name => text().withLength(min: 1, max: 255)();
  TextColumn get mimeType => text().withLength(max: 127).nullable()();
  TextColumn get kind => text()();
  IntColumn get sizeBytes => integer()();
  TextColumn get contentHash => text().withLength(max: 64).nullable()();
  TextColumn get storagePath =>
      text()(); // app-relative locator of current bytes
  TextColumn get extractedText => text().nullable()();
  IntColumn get currentRevision => integer().withDefault(const Constant(1))();
  TextColumn get origin => text()();
  IntColumn get originRunId => integer().nullable().references(
    AgentRuns,
    #id,
    onDelete: KeyAction.setNull,
  )();
  IntColumn get attachmentId => integer().nullable().references(
    Attachments,
    #id,
    onDelete: KeyAction.setNull,
  )();
  TextColumn get metadata => text().nullable()();
  IntColumn get legacyProjectFileId => integer().nullable()();
  IntColumn get legacyAgentWorkspaceFileId => integer().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get deletedAt => dateTime().nullable()();
  TextColumn get deletedBy => text().withLength(max: 32).nullable()();
  TextColumn get syncId => text().nullable()();
  IntColumn get localRevision => integer().withDefault(const Constant(0))();
  BoolColumn get pendingSync => boolean().withDefault(const Constant(false))();
  BoolColumn get isDeleted => boolean().withDefault(const Constant(false))();

  /// Explicit upload disposition; false pending state alone never grants
  /// authority to import detached or intentionally device-only bytes. Missing
  /// current bytes retain explicit repair intent until content is replaced.
  TextColumn get syncDisposition => text()
      .withDefault(const Constant('detached'))
      .customConstraint(
        "NOT NULL DEFAULT 'detached' CHECK (sync_disposition IN "
        "('detached','eligible','localOnly','acknowledged','repairRequired'))",
      )();
  @override
  List<String> get customConstraints => const [
    "CHECK (scope IN ('home','project','chat'))",
    "CHECK ((scope = 'home' AND project_id IS NULL AND conversation_id IS NULL) OR "
        "(scope = 'project' AND project_id IS NOT NULL AND conversation_id IS NULL) OR "
        "(scope = 'chat' AND conversation_id IS NOT NULL AND project_id IS NULL))",
    "CHECK (kind IN ('document','image','data','artifact','binary'))",
    "CHECK (origin IN ('user','agent','attachment','download','migration','sync','review','curator'))",
    "CHECK (path NOT LIKE '/%' AND path NOT LIKE '%/' AND instr(path, '//') = 0)",
    'CHECK (size_bytes >= 0 AND current_revision >= 1)',
  ];
}

/// Immutable revisions (device-local in v57; R7 decides revision sync, Q3).
class WorkspaceFileRevisions extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get fileId =>
      integer().references(WorkspaceFiles, #id, onDelete: KeyAction.cascade)();
  IntColumn get revisionNumber => integer()();
  TextColumn get storagePath => text()();
  IntColumn get sizeBytes => integer()();
  TextColumn get contentHash => text().withLength(max: 64).nullable()();
  TextColumn get mimeType => text().withLength(max: 127).nullable()();
  TextColumn get actor => text().withLength(max: 32)();
  IntColumn get originRunId => integer().nullable().references(
    AgentRuns,
    #id,
    onDelete: KeyAction.setNull,
  )();
  TextColumn get metadata => text().nullable()();
  IntColumn get legacyProjectFileRevisionId => integer().nullable()();
  IntColumn get legacyArtifactRevisionId => integer().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  @override
  List<String> get customConstraints => const [
    'UNIQUE (file_id, revision_number)',
    'CHECK (revision_number >= 1 AND size_bytes >= 0)',
  ];
}

/// Device-local cron jobs (Hermes cronjob_manage). D19.
class AgentScheduleJobs extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get jobUuid => text().withLength(min: 36, max: 36).unique()();
  TextColumn get name => text().withLength(max: 200).nullable()();
  TextColumn get prompt => text()();
  TextColumn get scheduleExpr => text().withLength(min: 1, max: 200)();
  TextColumn get scheduleKind => text()();
  TextColumn get timeZone => text().withLength(max: 64)();
  IntColumn get repeatRemaining => integer().nullable()();
  BoolColumn get paused => boolean().withDefault(const Constant(false))();
  TextColumn get pausedReason => text().withLength(max: 500).nullable()();
  TextColumn get skillsJson => text().withDefault(const Constant('[]'))();
  TextColumn get enabledToolsetsJson => text().nullable()();
  IntColumn get conversationId => integer().nullable().references(
    Conversations,
    #id,
    onDelete: KeyAction.setNull,
  )();
  TextColumn get deliver => text().withDefault(const Constant('origin'))();
  BoolColumn get attachToSession =>
      boolean().withDefault(const Constant(false))();
  BoolColumn get continuity => boolean().withDefault(const Constant(false))();
  TextColumn get contextFromJson => text().withDefault(const Constant('[]'))();
  BoolColumn get noAgent => boolean().withDefault(const Constant(false))();
  TextColumn get scriptPath => text().withLength(max: 1024).nullable()();
  TextColumn get pinnedModelKey => text().nullable()();
  DateTimeColumn get nextDueAt => dateTime().nullable()();
  DateTimeColumn get lastRunAt => dateTime().nullable()();
  TextColumn get lastOutcome => text().withLength(max: 32).nullable()();
  TextColumn get legacyScheduleId => text().withLength(max: 64).nullable()();
  TextColumn get createdBy =>
      text().withLength(max: 32).withDefault(const Constant('agent'))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  @override
  List<String> get customConstraints => const [
    "CHECK (schedule_kind IN ('interval','once','cron','dayTime'))",
    "CHECK (deliver IN ('origin','local'))",
    'CHECK (repeat_remaining IS NULL OR repeat_remaining >= 0)',
  ];
}

/// Device-local occurrence ledger. UNIQUE(job_id, due_at) is the exactly-once claim.
class AgentScheduleOccurrences extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get jobId => integer().references(
    AgentScheduleJobs,
    #id,
    onDelete: KeyAction.cascade,
  )();
  DateTimeColumn get dueAt => dateTime()();
  TextColumn get status => text()();
  TextColumn get trigger => text().nullable()();
  TextColumn get claimToken => text().withLength(max: 64).nullable()();
  DateTimeColumn get claimedAt => dateTime().nullable()();
  DateTimeColumn get startedAt => dateTime().nullable()();
  DateTimeColumn get finishedAt => dateTime().nullable()();
  IntColumn get runId => integer().nullable().references(
    AgentRuns,
    #id,
    onDelete: KeyAction.setNull,
  )();
  IntColumn get sessionId => integer().nullable().references(
    AgentSessions,
    #id,
    onDelete: KeyAction.setNull,
  )();
  IntColumn get deliveredMessageId => integer().nullable().references(
    Messages,
    #id,
    onDelete: KeyAction.setNull,
  )();
  DateTimeColumn get missedFromAt => dateTime().nullable()();
  DateTimeColumn get missedThroughAt => dateTime().nullable()();
  IntColumn get missedCount => integer().withDefault(const Constant(0))();
  TextColumn get outcomeCode => text().withLength(max: 64).nullable()();
  @override
  List<String> get customConstraints => const [
    'UNIQUE (job_id, due_at)',
    "CHECK (status IN ('due','claimed','started','completed','blocked','skipped','unknown','failed'))",
  ];
}

/// Device-local hand-off to the chat's single transcript writer.
class AgentScheduledDeliveries extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get sessionId =>
      integer().references(AgentSessions, #id, onDelete: KeyAction.cascade)();
  IntColumn get occurrenceId => integer().nullable().references(
    AgentScheduleOccurrences,
    #id,
    onDelete: KeyAction.setNull,
  )();
  IntColumn get messageId => integer().unique().references(
    Messages,
    #id,
    onDelete: KeyAction.cascade,
  )();
  TextColumn get prompt => text()();
  TextColumn get output => text()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get attachedAt => dateTime().nullable()();
}

/// Device-local ledger for app-level (non-SQL) data migrations (D20).
/// Kept in backups so restored data is not migrated twice.
class AppDataMigrations extends Table {
  TextColumn get migrationKey => text().withLength(min: 1, max: 100)();
  TextColumn get status => text()();
  IntColumn get attempts => integer().withDefault(const Constant(0))();
  TextColumn get detailsJson => text().nullable()(); // counts only
  DateTimeColumn get startedAt => dateTime().nullable()();
  DateTimeColumn get completedAt => dateTime().nullable()();
  @override
  Set<Column<Object>> get primaryKey => {migrationKey};
  @override
  List<String> get customConstraints => const [
    "CHECK (status IN ('running','completed','failed'))",
  ];
}

/// Device-local routing for pre-canonical bundled cloud identities. Aliases
/// carry their own server revision and survive repository reconstruction.
/// They are deleted when cloud identity is detached or data is imported.
class RuntimeV2SyncAliases extends Table {
  TextColumn get entityType => text().customConstraint(
    "NOT NULL CHECK (entity_type IN ('agent_skill','agent_skill_file','agent_skill_name'))",
  )();
  TextColumn get remoteSyncId => text().withLength(min: 1, max: 128)();
  IntColumn get localEntityId =>
      integer().customConstraint('NOT NULL CHECK (local_entity_id > 0)')();
  IntColumn get remoteRevision => integer()
      .withDefault(const Constant(0))
      .customConstraint('NOT NULL DEFAULT 0 CHECK (remote_revision >= 0)')();
  TextColumn get stableKey => text().withLength(max: 1152).nullable()();

  @override
  Set<Column> get primaryKey => {entityType, remoteSyncId};
}

/// Durable device-local ownership of a discarded native file's UUID root.
/// Rows survive graph deletion and are removed only after strict byte cleanup.
class RuntimeV2FileCleanupIntents extends Table {
  TextColumn get fileUuid => text().withLength(min: 36, max: 36)();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  @override
  Set<Column> get primaryKey => {fileUuid};
}

/// A user-selected cloud-wins reset remains owned across DB/secure-store phases.
/// Salt is the public profile KDF salt, never a passphrase or encryption key.
@DataClassName('SyncGenerationReconciliationRecord')
class SyncGenerationReconciliations extends Table {
  IntColumn get id => integer().customConstraint('NOT NULL CHECK (id = 1)')();
  IntColumn get fromGeneration => integer().nullable()();
  IntColumn get toGeneration => integer()();
  TextColumn get saltBase64 => text().withLength(min: 1, max: 256)();
  TextColumn get phase => text().customConstraint(
    "NOT NULL CHECK (phase IN ('discarded','adopted'))",
  )();
  @override
  Set<Column> get primaryKey => {id};
  @override
  List<String> get customConstraints => const [
    'CHECK (from_generation IS NULL OR from_generation >= 0)',
    'CHECK (to_generation >= 0)',
  ];
}
