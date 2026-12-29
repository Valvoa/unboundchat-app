// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

// The runtime v2 tables live in their own file to keep this one under the
// large-file ratchet; re-exported so every import of tables.dart sees them.
export 'tables_agent_runtime_v2.dart';
export 'tables_agent_trace.dart';
export 'tables_workspace_publication.dart';
export 'tables_local_file_cleanup.dart';
export 'tables_read_cursors.dart';
export 'tables_hermes_message_tombstones.dart';

/// Folders table - stores conversation folders
class Folders extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text().withLength(max: 100)();
  TextColumn get icon => text().nullable()(); // Emoji icon
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  // Sync fields
  // syncId uniqueness enforced via partial index in migration (allows multiple NULLs)
  TextColumn get syncId => text().nullable()(); // UUID for cloud sync
  DateTimeColumn get syncedAt => dateTime().nullable()(); // Last sync time
  IntColumn get localRevision =>
      integer().withDefault(const Constant(0))(); // Local change counter
  BoolColumn get pendingSync =>
      boolean().withDefault(const Constant(false))(); // Needs sync
  BoolColumn get isDeleted =>
      boolean().withDefault(const Constant(false))(); // Soft delete for sync
}

/// System prompts table - stores reusable system prompts
class SystemPrompts extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text().withLength(max: 100)();
  TextColumn get content => text()();
  TextColumn get icon => text().nullable()(); // Phosphor icon key
  BoolColumn get isDefault => boolean().withDefault(const Constant(false))();
  BoolColumn get isBuiltIn =>
      boolean().withDefault(const Constant(false))(); // Pre-installed prompts
  // The four deprecated skill-toggle columns (toolsEnabled,
  // webSearchToolEnabled, taskManagerEnabled, calculatorEnabled; v20/v24,
  // deprecated v32 when skills moved to AgentChatSettings) were DROPPED in
  // v35. Migration v35 stashes the default prompt's two folded flags in
  // LegacyMigrationStash for the one-time AgentChatSettings fold.
  TextColumn get builtInKey =>
      text().nullable()(); // Stable key for built-in prompts (v22)

  /// Persona default model (v38, P113): unified model key
  /// ('providerId:modelId') this persona prefers. Null = no preference
  /// (new chats fall back to the last-used model). The SQL table keeps its
  /// historical name for sync/export compatibility; "persona" is the
  /// domain-level term (a persona = prompt + model default).
  TextColumn get defaultModelKey => text().nullable()();
  DateTimeColumn get hiddenAt => dateTime().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  /// Added in v52 for cross-device persona convergence.
  TextColumn get syncId => text().nullable()();
  IntColumn get localRevision => integer().withDefault(const Constant(0))();
  BoolColumn get pendingSync => boolean().withDefault(const Constant(false))();
  BoolColumn get isDeleted => boolean().withDefault(const Constant(false))();
}

// ============ Projects / File Vaults (v28) ============

/// Local project vault. V1 stays local + backup only; sync columns are present
/// for future encrypted sync identity without changing table shape later.
class Projects extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text().withLength(max: 100)();
  TextColumn get description => text().nullable()();
  TextColumn get icon => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get lastOpenedAt => dateTime().nullable()();
  IntColumn get legacyFolderId => integer().nullable()();

  TextColumn get syncId => text().nullable()();
  IntColumn get localRevision => integer().withDefault(const Constant(0))();
  BoolColumn get pendingSync => boolean().withDefault(const Constant(false))();
  BoolColumn get isDeleted => boolean().withDefault(const Constant(false))();
}

/// Conversation table - stores chat conversations
enum ConversationKind { local, hermesRelay }

class Conversations extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get title => text().withLength(max: 255)();
  TextColumn get emoji =>
      text().nullable()(); // AI-generated emoji for the chat
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get lastReadAt =>
      dateTime().nullable()(); // When user last viewed this chat
  BoolColumn get isBookmarked => boolean().withDefault(const Constant(false))();
  TextColumn get modelId => text().nullable()();
  TextColumn get providerId => text().nullable()();
  IntColumn get systemPromptId =>
      integer().nullable().references(SystemPrompts, #id)();
  IntColumn get folderId => integer().nullable().references(Folders, #id)();
  IntColumn get projectId => integer().nullable().references(Projects, #id)();
  TextColumn get agentSettings => text().nullable()();
  BoolColumn get isAgentic => boolean().withDefault(const Constant(false))();
  TextColumn get kind =>
      textEnum<ConversationKind>().withDefault(const Constant('local'))();

  // Sync fields (v10)
  TextColumn get syncId => text().nullable()(); // UUID for sync identity
  DateTimeColumn get syncedAt => dateTime().nullable()(); // Last sync timestamp
  IntColumn get localRevision =>
      integer().withDefault(const Constant(0))(); // Increment on local changes
  BoolColumn get pendingSync =>
      boolean().withDefault(const Constant(false))(); // Needs to be pushed
  BoolColumn get isDeleted =>
      boolean().withDefault(const Constant(false))(); // Soft delete for sync
}

/// Device mirror of SSH target configuration. Credentials live in secure
/// storage; the cloud copy is encrypted separately from conversation sync.
class SshTargets extends Table {
  TextColumn get id => text()();
  TextColumn get label => text().withLength(max: 100)();
  TextColumn get host => text().withLength(max: 253)();
  IntColumn get port => integer()();
  TextColumn get username => text().withLength(max: 128)();
  TextColumn get authentication => text()(); // key | password
  TextColumn get hostKeyType => text()();
  TextColumn get hostKeyFingerprint => text()();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {id};
}

/// Only a user action can create one of these grants. Agent tools never write
/// this table and every execution checks the current cloud authority as well.
class SshChatGrants extends Table {
  TextColumn get id => text()();
  IntColumn get conversationId =>
      integer().references(Conversations, #id, onDelete: KeyAction.cascade)();
  TextColumn get targetId =>
      text().references(SshTargets, #id, onDelete: KeyAction.cascade)();
  DateTimeColumn get createdAt => dateTime()();

  @override
  Set<Column> get primaryKey => {id};
}

// ============ Private Hermes Media (v50) ============

enum HermesMediaAssetState { staging, ready, unavailable, deletePending }

enum HermesMediaKind { image, video, document, audio, voice }

enum HermesMediaTransferState {
  pending,
  attempting,
  outcomeUnknown,
  backoff,
  ready,
  failed,
  expired,
}

enum HermesMediaCancelState {
  none,
  requested,
  attempting,
  outcomeUnknown,
  cancelled,
  rejectedCommitted,
}

enum HermesMediaReasonCode {
  userDeclined,
  missing,
  integrity,
  cancelled,
  interrupted,
  timedOut,
  networkUnavailable,
  unavailable,
  permissionDenied,
  expired,
  restoredDeliveryUnknown,
  staleIdentity,
  staleCapability,
  quota,
  remoteRejected,
  malformedResponse,
}

enum HermesMediaLocalDisposition { saved, failed }

enum HermesMediaRelayDisposition { saved, failed, expired, revoked }

enum HermesMediaLinkRole { upload, receipt }

enum HermesMediaResponsibility { fallbackOnly, mediaRequired }

/// Encrypted file identity, independent of any one message or transfer.
class HermesMediaAssets extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get assetId => text().unique()();
  IntColumn get generation => integer()();
  TextColumn get direction => textEnum<HermesMessageDirection>()();
  TextColumn get kind => textEnum<HermesMediaKind>()();
  TextColumn get mimeType => text().withLength(min: 1, max: 127)();
  TextColumn get displayName => text()();
  IntColumn get plaintextSize => integer().nullable()();
  TextColumn get plaintextSha256 => text().nullable()();
  TextColumn get localName => text().unique()();
  IntColumn get localCiphertextSize => integer().nullable()();
  TextColumn get localCiphertextSha256 => text().nullable()();
  IntColumn get envelopeVersion => integer().nullable()();
  IntColumn get keyVersion => integer().nullable()();
  TextColumn get state => textEnum<HermesMediaAssetState>()();
  TextColumn get reasonCode => textEnum<HermesMediaReasonCode>().nullable()();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  List<String> get customConstraints => const [
    "CHECK (reason_code IN ('missing','integrity','cancelled','interrupted','timedOut','networkUnavailable','unavailable','permissionDenied','expired','restoredDeliveryUnknown','staleIdentity','staleCapability','quota','remoteRejected','malformedResponse'))",
    "CHECK (length(display_name) BETWEEN 1 AND 255 AND length(CAST(display_name AS BLOB))<=1024)",
    "CHECK (length(asset_id)=36 AND substr(asset_id,9,1)='-' AND substr(asset_id,14,1)='-' AND substr(asset_id,19,1)='-' AND substr(asset_id,24,1)='-' AND (substr(asset_id,1,8) || substr(asset_id,10,4) || substr(asset_id,15,4) || substr(asset_id,20,4) || substr(asset_id,25,12)) NOT GLOB '*[^0-9a-f]*' AND substr(asset_id,15,1) GLOB '[1-5]' AND substr(asset_id,20,1) GLOB '[89ab]')",
    "CHECK (generation BETWEEN 1 AND 9007199254740991)",
    "CHECK (local_name=asset_id || '.uhm')",
    "CHECK (direction IN ('inbound','outbound'))",
    "CHECK (kind IN ('image','video','document','audio','voice'))",
    "CHECK (state IN ('staging','ready','unavailable','deletePending'))",
    "CHECK (plaintext_size IS NULL OR plaintext_size BETWEEN 1 AND 26214400)",
    "CHECK (local_ciphertext_size IS NULL OR local_ciphertext_size > 0)",
    "CHECK (plaintext_sha256 IS NULL OR (length(plaintext_sha256)=64 AND plaintext_sha256 NOT GLOB '*[^0-9a-f]*'))",
    "CHECK (local_ciphertext_sha256 IS NULL OR (length(local_ciphertext_sha256)=64 AND local_ciphertext_sha256 NOT GLOB '*[^0-9a-f]*'))",
    "CHECK (state!='ready' OR (plaintext_size IS NOT NULL AND plaintext_sha256 IS NOT NULL AND local_ciphertext_size IS NOT NULL AND local_ciphertext_sha256 IS NOT NULL AND envelope_version IS NOT NULL AND key_version IS NOT NULL AND envelope_version=1 AND key_version=1))",
  ];
}

/// Independent upload or exact recipient work; several links may share bytes.
class HermesMessageMedia extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get messageBindingId => integer().nullable().references(
    HermesMessageBindings,
    #id,
    onDelete: KeyAction.cascade,
  )();
  TextColumn get assetId => text().references(HermesMediaAssets, #assetId)();
  IntColumn get assetGeneration => integer()();
  IntColumn get channelBindingId => integer().references(
    HermesChannelBindings,
    #id,
    onDelete: KeyAction.cascade,
  )();
  TextColumn get role => textEnum<HermesMediaLinkRole>()();
  TextColumn get direction => textEnum<HermesMessageDirection>()();
  TextColumn get mediaActionId => text().nullable().unique()();
  TextColumn get relayMediaId => text().nullable()();
  TextColumn get receiptMessageId =>
      text().withLength(min: 1, max: 200).nullable()();
  TextColumn get eventId => text().withLength(max: 200).nullable()();
  IntColumn get eventSequence => integer().nullable()();
  TextColumn get relayAccountGeneration => text().nullable()();
  TextColumn get relayGatewayGeneration => text().nullable()();
  TextColumn get appDeviceId => text().nullable()();
  TextColumn get appDeviceGeneration => text().nullable()();
  IntColumn get capabilityRevisionAtEvent => integer().nullable()();
  TextColumn get responsibility =>
      textEnum<HermesMediaResponsibility>().nullable()();
  DateTimeColumn get remoteActionStartedAt => dateTime().nullable()();
  TextColumn get transferState => textEnum<HermesMediaTransferState>()();
  TextColumn get transferReasonCode =>
      textEnum<HermesMediaReasonCode>().nullable()();
  IntColumn get transferFence => integer().withDefault(const Constant(0))();

  IntColumn get inboundAttemptCount => integer().nullable()();
  DateTimeColumn get inboundFirstAttemptAt => dateTime().nullable()();
  DateTimeColumn get inboundLastAttemptAt => dateTime().nullable()();
  DateTimeColumn get inboundNextAttemptAt => dateTime().nullable()();
  TextColumn get cancelState => textEnum<HermesMediaCancelState>()();
  TextColumn get localDisposition =>
      textEnum<HermesMediaLocalDisposition>().nullable()();
  TextColumn get localDispositionReason => text().nullable()();
  TextColumn get relayDisposition =>
      textEnum<HermesMediaRelayDisposition>().nullable()();
  BoolColumn get restoreQuarantined =>
      boolean().withDefault(const Constant(false))();

  /// When this received asset was first played on this device, or NULL while
  /// it is still unplayed. Own outbound media never carries it: it is played
  /// by direction, so there is no second write path on the send side.
  DateTimeColumn get firstPlayedAt => dateTime().nullable()();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  List<String> get customConstraints => const [
    "CHECK (transfer_reason_code IN ('userDeclined','missing','integrity','cancelled','interrupted','timedOut','networkUnavailable','unavailable','permissionDenied','expired','restoredDeliveryUnknown','staleIdentity','staleCapability','quota','remoteRejected','malformedResponse'))",
    "CHECK (asset_generation BETWEEN 1 AND 9007199254740991)",
    "CHECK (transfer_fence BETWEEN 0 AND 9007199254740991)",
    "CHECK (role IN ('upload','receipt'))",
    "CHECK (transfer_reason_code IS NOT 'userDeclined' OR role='receipt')",
    "CHECK (direction IN ('inbound','outbound'))",
    "CHECK (transfer_state IN ('pending','attempting','outcomeUnknown','backoff','ready','failed','expired'))",
    "CHECK (cancel_state IN ('none','requested','attempting','outcomeUnknown','cancelled','rejectedCommitted'))",
    "CHECK (local_disposition IN ('saved','failed'))",
    "CHECK (relay_disposition IN ('saved','failed','expired','revoked'))",
    "CHECK (responsibility IN ('fallbackOnly','mediaRequired'))",
    "CHECK ((event_id IS NULL)=(event_sequence IS NULL))",
    "CHECK (event_sequence IS NULL OR event_sequence BETWEEN 1 AND 9007199254740991)",
    "CHECK (capability_revision_at_event IS NULL OR capability_revision_at_event BETWEEN 1 AND 9007199254740991)",
    "CHECK (inbound_attempt_count IS NULL OR inbound_attempt_count BETWEEN 0 AND 9007199254740991)",
    "CHECK (relay_account_generation IS NULL OR (length(relay_account_generation)=36 AND substr(relay_account_generation,9,1)='-' AND substr(relay_account_generation,14,1)='-' AND substr(relay_account_generation,19,1)='-' AND substr(relay_account_generation,24,1)='-' AND (substr(relay_account_generation,1,8) || substr(relay_account_generation,10,4) || substr(relay_account_generation,15,4) || substr(relay_account_generation,20,4) || substr(relay_account_generation,25,12)) NOT GLOB '*[^0-9a-f]*' AND substr(relay_account_generation,15,1) GLOB '[1-5]' AND substr(relay_account_generation,20,1) GLOB '[89ab]'))",
    "CHECK (relay_gateway_generation IS NULL OR (length(relay_gateway_generation)=36 AND substr(relay_gateway_generation,9,1)='-' AND substr(relay_gateway_generation,14,1)='-' AND substr(relay_gateway_generation,19,1)='-' AND substr(relay_gateway_generation,24,1)='-' AND (substr(relay_gateway_generation,1,8) || substr(relay_gateway_generation,10,4) || substr(relay_gateway_generation,15,4) || substr(relay_gateway_generation,20,4) || substr(relay_gateway_generation,25,12)) NOT GLOB '*[^0-9a-f]*' AND substr(relay_gateway_generation,15,1) GLOB '[1-5]' AND substr(relay_gateway_generation,20,1) GLOB '[89ab]'))",
    "CHECK (app_device_id IS NULL OR (length(app_device_id)=36 AND substr(app_device_id,9,1)='-' AND substr(app_device_id,14,1)='-' AND substr(app_device_id,19,1)='-' AND substr(app_device_id,24,1)='-' AND (substr(app_device_id,1,8) || substr(app_device_id,10,4) || substr(app_device_id,15,4) || substr(app_device_id,20,4) || substr(app_device_id,25,12)) NOT GLOB '*[^0-9a-f]*' AND substr(app_device_id,15,1) GLOB '[1-5]' AND substr(app_device_id,20,1) GLOB '[89ab]'))",
    "CHECK (app_device_generation IS NULL OR (length(app_device_generation)=36 AND substr(app_device_generation,9,1)='-' AND substr(app_device_generation,14,1)='-' AND substr(app_device_generation,19,1)='-' AND substr(app_device_generation,24,1)='-' AND (substr(app_device_generation,1,8) || substr(app_device_generation,10,4) || substr(app_device_generation,15,4) || substr(app_device_generation,20,4) || substr(app_device_generation,25,12)) NOT GLOB '*[^0-9a-f]*' AND substr(app_device_generation,15,1) GLOB '[1-5]' AND substr(app_device_generation,20,1) GLOB '[89ab]'))",
    "CHECK (media_action_id IS NULL OR (length(media_action_id)=36 AND substr(media_action_id,9,1)='-' AND substr(media_action_id,14,1)='-' AND substr(media_action_id,19,1)='-' AND substr(media_action_id,24,1)='-' AND (substr(media_action_id,1,8) || substr(media_action_id,10,4) || substr(media_action_id,15,4) || substr(media_action_id,20,4) || substr(media_action_id,25,12)) NOT GLOB '*[^0-9a-f]*' AND substr(media_action_id,15,1) GLOB '[1-5]' AND substr(media_action_id,20,1) GLOB '[89ab]'))",
    "CHECK (relay_media_id IS NULL OR (length(relay_media_id)=36 AND substr(relay_media_id,9,1)='-' AND substr(relay_media_id,14,1)='-' AND substr(relay_media_id,19,1)='-' AND substr(relay_media_id,24,1)='-' AND (substr(relay_media_id,1,8) || substr(relay_media_id,10,4) || substr(relay_media_id,15,4) || substr(relay_media_id,20,4) || substr(relay_media_id,25,12)) NOT GLOB '*[^0-9a-f]*' AND substr(relay_media_id,15,1) GLOB '[1-5]' AND substr(relay_media_id,20,1) GLOB '[89ab]'))",
    "CHECK ((relay_account_generation IS NULL)=(relay_gateway_generation IS NULL) AND (relay_account_generation IS NULL)=(app_device_id IS NULL) AND (relay_account_generation IS NULL)=(app_device_generation IS NULL))",
    "CHECK (remote_action_started_at IS NULL OR relay_account_generation IS NOT NULL)",
    "CHECK ((role='upload' AND receipt_message_id IS NULL AND direction='outbound' AND local_disposition IS NULL AND local_disposition_reason IS NULL AND relay_disposition IS NULL AND message_binding_id IS NOT NULL AND media_action_id IS NOT NULL AND event_id IS NULL AND capability_revision_at_event IS NULL AND responsibility IS NULL AND inbound_attempt_count IS NULL AND inbound_first_attempt_at IS NULL AND inbound_last_attempt_at IS NULL AND inbound_next_attempt_at IS NULL) OR (role='receipt' AND (receipt_message_id IS NOT NULL OR (message_binding_id IS NULL AND local_disposition IS NULL AND relay_disposition IS NULL)) AND (receipt_message_id IS NULL OR length(receipt_message_id) BETWEEN 1 AND 200) AND remote_action_started_at IS NULL AND cancel_state='none' AND relay_media_id IS NOT NULL AND media_action_id IS NULL AND event_id IS NOT NULL AND relay_account_generation IS NOT NULL AND capability_revision_at_event IS NOT NULL AND responsibility IS NOT NULL AND inbound_attempt_count IS NOT NULL))",
    "CHECK (COALESCE((local_disposition IS NULL AND local_disposition_reason IS NULL) OR (local_disposition='saved' AND local_disposition_reason IS NULL) OR (local_disposition='failed' AND local_disposition_reason='user_declined'),0))",
  ];
}

// ============ Hermes Messenger Tables (v43-v47) ============

const int hermesMaximumSafeCursor = 9007199254740991;

enum HermesGatewayAvailability { unknown, available, unavailable }

enum HermesChannelAvailability { unknown, available, archived, missing }

enum HermesRecoveryState { normal, missingAckProof, cursorAhead }

enum HermesOutboxState {
  queued,
  attempting,
  backoff,
  failed,
  needsReview,
  cancelled,
}

enum HermesOutboxReasonCode {
  legacyAttemptUnknown,
  retryWindowExpired,
  clockInconsistent,
  interruptedAttempt,
  timedOut,
  networkUnavailable,
  malformedSuccess,
  quota,
  mailboxFull,
  remoteRejected,
  channelArchived,
  channelMissing,
  replyTargetUnavailable,
  gatewayUnavailable,
  accountDeleting,
  restoredDeliveryUnknown,
  userCancelled,
  userStoppedRetrying,
}

/// Local account-scoped metadata for one opaque Hermes gateway.
///
/// Authentication stays in the existing rotating Supabase session. This table
/// deliberately has no credential or generic token column.
class HermesGatewayAccounts extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get gatewayId => text().withLength(max: 200)();
  TextColumn get localDeviceId => text().withLength(max: 200)();
  TextColumn get displayLabel => text().withLength(max: 120).nullable()();
  IntColumn get conversationTopologyRevision =>
      integer().withDefault(const Constant(0))();
  TextColumn get deviceGeneration => text().withLength(max: 36).nullable()();
  IntColumn get receiveCursor => integer().withDefault(const Constant(0))();
  IntColumn get acknowledgedCursor =>
      integer().withDefault(const Constant(0))();
  IntColumn get pendingAckCursor => integer().nullable().customConstraint(
    'NULL CHECK (pending_ack_cursor BETWEEN 1 AND 9007199254740991)',
  )();
  TextColumn get recoveryState =>
      textEnum<HermesRecoveryState>().withDefault(const Constant('normal'))();
  BoolColumn get restoredAwaitingRecipient =>
      boolean().withDefault(const Constant(false))();
  TextColumn get availability => textEnum<HermesGatewayAvailability>()
      .withDefault(const Constant('unknown'))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
}

/// Relay history that was explicitly proved unavailable for one old or
/// current recipient epoch. Local messages inside a range remain untouched.
class HermesHistoryGaps extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get gatewayAccountId => integer().references(
    HermesGatewayAccounts,
    #id,
    onDelete: KeyAction.cascade,
  )();
  TextColumn get recipientId => text().withLength(max: 36)();
  TextColumn get deviceGeneration => text().withLength(max: 36)();
  IntColumn get fromExclusive => integer().customConstraint(
    'NOT NULL CHECK (from_exclusive BETWEEN 0 AND 9007199254740990)',
  )();
  IntColumn get throughCursor => integer().customConstraint(
    'NOT NULL CHECK (through_cursor BETWEEN 1 AND 9007199254740991)',
  )();

  /// Local count receipts and their stable transcript notice boundaries.
  TextColumn get missedMessagesJson =>
      text().withDefault(const Constant('[]'))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  List<String> get customConstraints => const [
    'CHECK (through_cursor > from_exclusive)',
  ];
}

/// Exact route evidence, independent of the saved relay storage identity.
enum HermesConversationRouteKind {
  legacyUnresolved,
  legacyRoot,
  legacyChild,
  thread,
}

/// Device-local list state; neither engine publishes archive state to sync.
class ConversationListStates extends Table {
  IntColumn get conversationId =>
      integer().references(Conversations, #id, onDelete: KeyAction.cascade)();
  DateTimeColumn get archivedAt => dateTime().nullable()();

  @override
  Set<Column> get primaryKey => {conversationId};
}

/// Crash-safe metadata work. The action ID also identifies the title command.
@DataClassName('HermesConversationMutationData')
class HermesConversationMutations extends Table {
  TextColumn get clientActionId => text().withLength(min: 36, max: 36)();
  IntColumn get conversationId =>
      integer().references(Conversations, #id, onDelete: KeyAction.cascade)();
  TextColumn get kind => text()();
  IntColumn get expectedRevision => integer()();
  TextColumn get payload => text()();
  TextColumn get stage =>
      text().withDefault(const Constant('metadataPending'))();
  IntColumn get attemptFence => integer().withDefault(const Constant(0))();
  TextColumn get lastOutcome => text().withDefault(const Constant('pending'))();
  BoolColumn get restoreQuarantined =>
      boolean().withDefault(const Constant(false))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {clientActionId};

  @override
  List<String> get customConstraints => const [
    "CHECK (kind IN ('rename', 'delete'))",
    "CHECK (stage IN ('metadataPending', 'commandPending', 'submitted'))",
    "CHECK (last_outcome IN ('pending', 'accepted', 'rejected', 'unknown'))",
    'CHECK (expected_revision >= 0 AND attempt_fence >= 0)',
  ];
}

/// One relay conversation bound to one local conversation.
class HermesChannelBindings extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get gatewayAccountId => integer().references(
    HermesGatewayAccounts,
    #id,
    onDelete: KeyAction.cascade,
  )();
  IntColumn get conversationId =>
      integer().references(Conversations, #id, onDelete: KeyAction.cascade)();
  TextColumn get channelId => text().withLength(max: 200)();
  TextColumn get displayName => text().withLength(max: 255)();
  TextColumn get rootChannelId => text().withLength(max: 200).nullable()();
  TextColumn get threadId => text().withLength(max: 200).nullable()();
  TextColumn get legacyChannelId => text().withLength(max: 200).nullable()();
  TextColumn get routeKind => textEnum<HermesConversationRouteKind>()
      .withDefault(const Constant('legacyUnresolved'))();
  TextColumn get origin => text().withDefault(const Constant('legacy'))();
  TextColumn get jobId => text().nullable()();
  IntColumn get remoteRevision => integer().withDefault(const Constant(0))();
  DateTimeColumn get remoteDeletedAt => dateTime().nullable()();
  TextColumn get requestedModelId => text().nullable()();
  TextColumn get requestedProviderId => text().nullable()();
  TextColumn get requestedModelMessageId => text().nullable()();
  IntColumn get lastAppliedSequence =>
      integer().withDefault(const Constant(0))();
  TextColumn get availability => textEnum<HermesChannelAvailability>()
      .withDefault(const Constant('unknown'))();
  BoolColumn get remoteParentKnown =>
      boolean().withDefault(const Constant(false))();
  TextColumn get remoteParentChannelId =>
      text().withLength(max: 200).nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
}

enum HermesMessageAuthor { user, assistant }

enum HermesMessageDirection { outbound, inbound }

/// Durable identity link between one local message and its relay identities.
class HermesMessageBindings extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get channelBindingId => integer().references(
    HermesChannelBindings,
    #id,
    onDelete: KeyAction.cascade,
  )();
  IntColumn get localMessageId =>
      integer().references(Messages, #id, onDelete: KeyAction.cascade)();
  TextColumn get author => textEnum<HermesMessageAuthor>()();
  TextColumn get direction => textEnum<HermesMessageDirection>()();
  TextColumn get clientMessageId => text().withLength(max: 200).nullable()();
  TextColumn get relayMessageId => text().withLength(max: 200).nullable()();
  TextColumn get eventId => text().withLength(max: 200).nullable()();
  IntColumn get sequence => integer().nullable()();
  IntColumn get relayCreatedAtMs => integer().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  /// The first delivery sequence of a marked head, zero for a continuation,
  /// or null when the row has no authenticated multipart metadata.
  IntColumn get desktopNotificationSequence => integer().nullable()();
}

enum HermesTextFormat { plain, markdown }

enum HermesStoredPromptKind { approval, clarify }

enum HermesStoredPromptState {
  open,
  submitted,
  acknowledged,
  responseWindowClosed,
  outdated,
  outcomeUnknown,
}

enum HermesStoredPromptOwnerEvidence { matching, unknown, different }

enum HermesStoredPromptPendingState { sending, submitUnknown, failed }

enum HermesStoredPromptPendingReason {
  ambiguousTransport,
  staleCapabilityProfile,
  deviceGenerationMismatch,
  localAdmissionInvalidated,
  knownRejection,
}

/// Optional rich projection and reply-target state for one Hermes message.
///
/// A missing row means the saved fallback predates rich relay support. Wire
/// field presence is handled while applying an event; this row stores only the
/// resulting local projection and the event identity that produced it.
class HermesMessageRichStates extends Table {
  IntColumn get messageBindingId => integer().references(
    HermesMessageBindings,
    #id,
    onDelete: KeyAction.cascade,
  )();
  TextColumn get appliedEventId => text().withLength(max: 200).nullable()();
  IntColumn get appliedSequence => integer().nullable().customConstraint(
    'NULL CHECK (applied_sequence BETWEEN 1 AND 9007199254740991)',
  )();
  TextColumn get textFormat =>
      textEnum<HermesTextFormat>().withDefault(const Constant('plain'))();
  TextColumn get replyToRelayMessageId =>
      text().withLength(max: 200).nullable()();
  TextColumn get reactionsJson => text().nullable()();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column<Object>> get primaryKey => {messageBindingId};

  @override
  List<String> get customConstraints => const [
    'CHECK ((applied_event_id IS NULL) = (applied_sequence IS NULL))',
  ];
}

/// Authenticated prompt projection and its one durable answer identity.
///
/// Gateway, channel, message and account ownership are derived through the
/// binding. Only recipient generation is copied because it is the durable
/// authority fence for an unresolved answer across process restart.
class HermesMessagePromptStates extends Table {
  IntColumn get messageBindingId => integer().references(
    HermesMessageBindings,
    #id,
    onDelete: KeyAction.cascade,
  )();
  TextColumn get appliedEventId => text().withLength(max: 200)();
  IntColumn get appliedSequence => integer().customConstraint(
    'NOT NULL CHECK (applied_sequence BETWEEN 1 AND 9007199254740991)',
  )();
  TextColumn get promptId => text().withLength(min: 15, max: 15)();
  TextColumn get kind => textEnum<HermesStoredPromptKind>()();
  TextColumn get body => text()();
  TextColumn get optionsJson => text()();
  TextColumn get serverState => textEnum<HermesStoredPromptState>()();
  TextColumn get ownerEvidence => textEnum<HermesStoredPromptOwnerEvidence>()();
  TextColumn get selectedOptionId => text().withLength(max: 32).nullable()();
  TextColumn get pendingAnswerId => text().withLength(max: 36).nullable()();
  TextColumn get pendingOptionId => text().withLength(max: 32).nullable()();
  TextColumn get pendingDeviceId => text().withLength(max: 36).nullable()();
  TextColumn get pendingDeviceGeneration =>
      text().withLength(max: 36).nullable()();
  TextColumn get pendingState =>
      textEnum<HermesStoredPromptPendingState>().nullable()();
  IntColumn get pendingAttemptFence =>
      integer().withDefault(const Constant(0))();
  IntColumn get pendingRetryCount => integer().withDefault(const Constant(0))();
  BoolColumn get pendingHadAmbiguousAttempt =>
      boolean().withDefault(const Constant(false))();
  TextColumn get pendingReason =>
      textEnum<HermesStoredPromptPendingReason>().nullable()();
  BoolColumn get restoreQuarantined =>
      boolean().withDefault(const Constant(false))();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column<Object>> get primaryKey => {messageBindingId};

  @override
  List<String> get customConstraints => const [
    "CHECK (prompt_id GLOB '[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f].[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]')",
    'CHECK (pending_attempt_fence >= 0)',
    'CHECK (pending_retry_count BETWEEN 0 AND 1)',
    'CHECK ((pending_answer_id IS NULL) = (pending_option_id IS NULL))',
    'CHECK ((pending_answer_id IS NULL) = (pending_device_id IS NULL))',
    'CHECK ((pending_answer_id IS NULL) = (pending_device_generation IS NULL))',
    'CHECK ((pending_answer_id IS NULL) = (pending_state IS NULL))',
    'CHECK (pending_answer_id IS NOT NULL OR pending_reason IS NULL)',
    'CHECK (pending_answer_id IS NOT NULL OR pending_had_ambiguous_attempt = 0)',
  ];
}

/// Durable retry metadata for an outbound relay message.
///
/// Message identity and text are resolved through [messageBindingId]. They are
/// never copied into this table.
class HermesOutboxItems extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get messageBindingId => integer().references(
    HermesMessageBindings,
    #id,
    onDelete: KeyAction.cascade,
  )();
  TextColumn get state =>
      textEnum<HermesOutboxState>().withDefault(const Constant('queued'))();
  IntColumn get attemptFence => integer().withDefault(const Constant(0))();
  DateTimeColumn get firstAttemptAt => dateTime().nullable()();
  TextColumn get reasonCode => textEnum<HermesOutboxReasonCode>().nullable()();
  IntColumn get retryCount => integer().withDefault(const Constant(0))();
  DateTimeColumn get lastAttemptAt => dateTime().nullable()();
  DateTimeColumn get nextAttemptAt => dateTime().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
}

/// Message role enum stored as text
enum MessageRole { user, assistant, system, tool }

/// Message status enum stored as text
enum MessageStatus { sending, sent, failed, streaming, cancelled, interrupted }

/// Message table - stores individual messages in conversations
class Messages extends Table {
  /// Text-only Hermes eligibility; prompt/media existence is indexed separately.
  BoolColumn get hermesTextVisible =>
      boolean().nullable().withDefault(const Constant(false))();
  BoolColumn get hermesUnreadEligible =>
      boolean().nullable().withDefault(const Constant(false))();
  IntColumn get id => integer().autoIncrement()();
  IntColumn get conversationId => integer().references(Conversations, #id)();
  TextColumn get content => text()();
  TextColumn get thinkingContent =>
      text().nullable()(); // AI reasoning/thinking content
  TextColumn get role => textEnum<MessageRole>()();
  TextColumn get status => textEnum<MessageStatus>()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  TextColumn get modelId => text().nullable()();
  IntColumn get tokenCount =>
      integer().nullable()(); // Legacy: total estimated tokens
  IntColumn get promptTokens =>
      integer().nullable()(); // Actual prompt tokens from API
  IntColumn get completionTokens =>
      integer().nullable()(); // Actual completion tokens from API
  TextColumn get generationId =>
      text().nullable()(); // OpenRouter generation ID for cost tracking
  RealColumn get cost =>
      real().nullable()(); // Authoritative search-inclusive cost in USD
  BoolColumn get webSearchUsed => boolean().withDefault(
    const Constant(false),
  )(); // Whether web search was used
  RealColumn get searchCost =>
      real().nullable()(); // Informational web-search cost breakdown

  // Request metadata (v18) - JSON storing what was sent to the AI
  // Includes: system prompt, model settings, web search settings, ZDR mode
  TextColumn get requestMetadata => text().nullable()();

  /// Private device-local UI drafts; included only in database backups.
  TextColumn get uiBlockState => text().nullable()();

  // Tool calling (v20) - stores tool call data on assistant/tool messages
  TextColumn get toolCalls =>
      text().nullable()(); // JSON array of tool calls (on assistant messages)
  TextColumn get toolCallId =>
      text().nullable()(); // Links tool result message to its tool call

  // Sync fields (v10)
  TextColumn get syncId => text().nullable()(); // UUID for sync identity
  DateTimeColumn get syncedAt => dateTime().nullable()(); // Last sync timestamp
  IntColumn get localRevision =>
      integer().withDefault(const Constant(0))(); // Increment on local changes
  BoolColumn get pendingSync =>
      boolean().withDefault(const Constant(false))(); // Needs to be pushed
  BoolColumn get isDeleted =>
      boolean().withDefault(const Constant(false))(); // Soft delete for sync
}

/// Attachment type enum
enum AttachmentType { image, document, audio, video }

/// Attachment table - stores file attachments for messages
class Attachments extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get messageId => integer().references(Messages, #id)();
  TextColumn get filePath => text()();
  TextColumn get fileName => text().withLength(max: 255)();
  TextColumn get type => textEnum<AttachmentType>()();
  IntColumn get fileSize => integer()();
  TextColumn get mimeType => text().nullable()();
  TextColumn get thumbnailPath => text().nullable()();

  // Sync field (v15) - UUID for cloud sync identity
  // Using UUID instead of local ID to prevent collisions between devices
  TextColumn get syncId => text().nullable()();
}

/// Citation table - stores web search citations for messages
class Citations extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get messageId => integer().references(Messages, #id)();
  TextColumn get url => text()();
  TextColumn get title => text().nullable()();
  TextColumn get snippet => text().nullable()(); // Excerpt from the source
  IntColumn get startIndex =>
      integer().nullable()(); // Start position in message content
  IntColumn get endIndex =>
      integer().nullable()(); // End position in message content
  IntColumn get citationIndex =>
      integer().nullable()(); // Citation number (1, 2, 3...)
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
}

/// Search image table - stores images returned from web search
class SearchImages extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get messageId => integer().references(Messages, #id)();
  TextColumn get url => text()(); // Full image URL
  TextColumn get thumbnailUrl =>
      text().nullable()(); // Thumbnail URL if available
  TextColumn get title => text().nullable()(); // Image title/alt text
  TextColumn get sourceUrl => text().nullable()(); // Source page URL
  TextColumn get sourceName => text().nullable()(); // Source website name
  IntColumn get width => integer().nullable()();
  IntColumn get height => integer().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
}

// ============ Cost Tracking Tables (v23) ============

/// CostEvents table - append-only ledger of API costs
/// These events are NEVER deleted, even when messages/conversations are.
/// This ensures cost tracking remains accurate regardless of deletions.
class CostEvents extends Table {
  IntColumn get id => integer().autoIncrement()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  /// Links to conversation (survives deletion)
  TextColumn get conversationSyncId => text().nullable()();

  /// Links to message (survives deletion)
  TextColumn get messageSyncId => text().nullable()();

  /// SHA-256 prefix (16 chars) of the API key used, never raw key
  TextColumn get apiKeyHash => text()();

  /// OpenRouter model ID (e.g., "openai/gpt-4o")
  TextColumn get modelId => text()();

  /// Authoritative search-inclusive API cost in USD
  RealColumn get cost => real()();

  /// Informational web-search cost breakdown already included in [cost]
  RealColumn get searchCost => real().nullable()();

  /// Prompt tokens used
  IntColumn get promptTokens => integer().nullable()();

  /// Completion tokens generated
  IntColumn get completionTokens => integer().nullable()();

  /// OpenRouter generation ID (dedup key)
  TextColumn get generationId => text().nullable()();

  /// UUID for cloud sync identity
  TextColumn get syncId => text().nullable()();

  /// Whether this event needs to be synced
  BoolColumn get pendingSync => boolean().withDefault(const Constant(true))();
}

// ============ Agent Runtime Tables (v26) ============

enum AgentRunStatus { queued, running, completed, failed, cancelled }

enum AgentRunStepStatus { queued, running, completed, failed, skipped }

enum AgentWorkspaceFileKind { document, image, data, artifact }

enum AgentRunSourceKind { web, workspaceFile, generated }

enum ProjectFileKind { document, image, data, binary, artifact }

enum AgentMemoryType {
  task,
  decision,
  preference,
  continuationState,
  profile,
  // Generic structured/trackable record (meals, expenses, habits, notes, …),
  // migrated from the retired ToolData "persistent memory" store. Payload is
  // carried in detailsJson; the source category is kept in sourceLabel.
  record,
  memory,
  user,
}

enum AgentMemoryScope { global, project, conversation }

enum AgentMemoryStatus { active, archived, completed }

enum AgentMemorySourceKind {
  user,
  agentRun,
  projectFile,
  workspaceFile,
  imported,
}

class AgentMemorySourceKindConverter
    extends TypeConverter<AgentMemorySourceKind, String> {
  const AgentMemorySourceKindConverter();

  @override
  AgentMemorySourceKind fromSql(String fromDb) {
    if (fromDb == 'import') return AgentMemorySourceKind.imported;
    return AgentMemorySourceKind.values.byName(fromDb);
  }

  @override
  String toSql(AgentMemorySourceKind value) {
    return value == AgentMemorySourceKind.imported ? 'import' : value.name;
  }
}

/// Durable agent run. Terminal runs sync as encrypted records using the stable
/// identity and revision fields below.
class AgentRuns extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get parentRunId => integer().nullable().references(
    AgentRuns,
    #id,
    onDelete: KeyAction.setNull,
  )();
  IntColumn get conversationId =>
      integer().nullable().references(Conversations, #id)();
  IntColumn get assistantMessageId =>
      integer().nullable().references(Messages, #id)();
  TextColumn get title => text().withLength(max: 255)();
  TextColumn get query => text()();
  TextColumn get runType => text().withDefault(const Constant('research'))();
  TextColumn get status => textEnum<AgentRunStatus>()();
  TextColumn get progressLabel => text().nullable()();
  TextColumn get resultMarkdown => text().nullable()();
  TextColumn get errorMessage => text().nullable()();
  TextColumn get metadata => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get completedAt => dateTime().nullable()();

  TextColumn get syncId => text().nullable()();
  IntColumn get localRevision => integer().withDefault(const Constant(0))();
  BoolColumn get pendingSync => boolean().withDefault(const Constant(false))();
  BoolColumn get isDeleted => boolean().withDefault(const Constant(false))();
}

/// Device-local approval pauses. The parent run can sync, but these private
/// tool arguments must remain in the encrypted database on this device.
class AgentPermissionPauses extends Table {
  IntColumn get runId =>
      integer().references(AgentRuns, #id, onDelete: KeyAction.cascade)();
  TextColumn get accountNamespace => text()();
  TextColumn get capability => text()();
  TextColumn get argumentsJson => text()();
  TextColumn get argumentsDigest => text()();
  TextColumn get payloadDigest => text()();
  TextColumn get permissionCategory => text()();
  TextColumn get permissionScope => text().nullable()();
  IntColumn get deadlineMicros => integer()();
  IntColumn get stepId => integer()();
  TextColumn get toolCallId => text()();
  TextColumn get continuationJson => text().nullable()();
  DateTimeColumn get claimedAt => dateTime().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {runId};
}

/// Timeline entry for an agent run. These steps are what the UI renders as
/// an agent console without exposing an OS shell.
class AgentRunSteps extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get runId => integer().references(AgentRuns, #id)();
  IntColumn get stepIndex => integer()();
  TextColumn get title => text().withLength(max: 255)();
  TextColumn get detail => text().nullable()();
  TextColumn get capability => text().nullable()();
  TextColumn get status => textEnum<AgentRunStepStatus>()();
  TextColumn get inputJson => text().nullable()();
  TextColumn get outputJson => text().nullable()();
  TextColumn get errorMessage => text().nullable()();
  DateTimeColumn get startedAt => dateTime().nullable()();
  DateTimeColumn get completedAt => dateTime().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
}

/// File copied into a run-scoped workspace under app data.
class AgentWorkspaceFiles extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get runId => integer().references(AgentRuns, #id)();
  TextColumn get filePath => text()();
  TextColumn get fileName => text().withLength(max: 255)();
  TextColumn get kind => textEnum<AgentWorkspaceFileKind>()();
  TextColumn get mimeType => text().nullable()();
  IntColumn get fileSize => integer()();
  TextColumn get extractedText => text().nullable()();
  TextColumn get metadata => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  TextColumn get syncId => text().nullable()();
  IntColumn get localRevision => integer().withDefault(const Constant(0))();
  BoolColumn get pendingSync => boolean().withDefault(const Constant(false))();
  BoolColumn get isDeleted => boolean().withDefault(const Constant(false))();
}

/// Immutable generated artifact revision pointer. Text draft edits and future
/// artifact updates write new physical files while this table preserves the
/// previous artifact bytes for local comparison.
class AgentArtifactRevisions extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get workspaceFileId =>
      integer().references(AgentWorkspaceFiles, #id)();
  IntColumn get runId => integer().references(AgentRuns, #id)();
  IntColumn get revisionNumber => integer()();
  TextColumn get filePath => text()();
  IntColumn get fileSize => integer()();
  TextColumn get contentHash => text().nullable()();
  TextColumn get mimeType => text().nullable()();
  TextColumn get metadata => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  TextColumn get createdBy => text().withDefault(const Constant('agent'))();
}

/// Source used by a run, either fetched from the web, derived from a workspace
/// file, or generated by the agent.
class AgentRunSources extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get runId => integer().references(AgentRuns, #id)();
  TextColumn get url => text().nullable()();
  TextColumn get title => text().nullable()();
  TextColumn get snippet => text().nullable()();
  TextColumn get sourceKind => textEnum<AgentRunSourceKind>()();
  TextColumn get metadata => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
}

/// Reusable, non-executable agent workflow instructions. Recipes are data,
/// not downloaded code, so they can be created and reused safely on mobile.
class AgentSkillRecipes extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text().withLength(max: 100)();
  TextColumn get description => text().nullable()();
  TextColumn get bodyMarkdown => text()();
  TextColumn get metadata => text().nullable()();
  BoolColumn get isBuiltIn => boolean().withDefault(const Constant(false))();

  /// Provenance of the recipe: 'user' (author), 'learned' (auto-drafted by the
  /// agent from a successful run), or 'builtin'. The [isBuiltIn] column stays
  /// authoritative for built-ins; this column only distinguishes user vs learned
  /// among non-built-in rows, so existing rows correctly backfill to 'user'.
  TextColumn get origin => text().withDefault(const Constant('user'))();

  /// User toggle to keep a learned skill but exclude it from run-start retrieval.
  BoolColumn get learnedDisabled =>
      boolean().withDefault(const Constant(false))();

  /// Outcome counters used to evaluate automatically learned recipes.
  IntColumn get successCount => integer().withDefault(const Constant(0))();
  IntColumn get failureCount => integer().withDefault(const Constant(0))();
  DateTimeColumn get lastOutcomeAt => dateTime().nullable()();

  /// Learned-recipe lifecycle: 'trial', 'active', or 'demoted'. Existing rows
  /// predate automatic evaluation and therefore backfill as confirmed active.
  TextColumn get promotionState =>
      text().withDefault(const Constant('active'))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  TextColumn get syncId => text().nullable()();
  IntColumn get localRevision => integer().withDefault(const Constant(0))();
  BoolColumn get pendingSync => boolean().withDefault(const Constant(false))();
  BoolColumn get isDeleted => boolean().withDefault(const Constant(false))();
}

/// Explicit, user-visible memories — the single memory store for both agentic
/// runs and normal chat (the former ToolData "persistent memory" was
/// consolidated in here as the [AgentMemoryType.record] type). Syncable across
/// devices via the `sync_agent_memories` Supabase table (encrypted payload,
/// subscription-gated), and included in normal database backups.
class AgentMemories extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get memoryUuid => text().withLength(max: 64)();
  TextColumn get type => textEnum<AgentMemoryType>()();
  TextColumn get title => text().withLength(max: 160)();
  TextColumn get summary => text().withLength(max: 2000)();
  TextColumn get detailsJson => text().nullable()();
  TextColumn get scope => textEnum<AgentMemoryScope>()();
  IntColumn get projectId => integer().nullable().references(
    Projects,
    #id,
    onDelete: KeyAction.setNull,
  )();
  IntColumn get conversationId => integer().nullable().references(
    Conversations,
    #id,
    onDelete: KeyAction.setNull,
  )();
  TextColumn get sourceKind => text()
      .map(const AgentMemorySourceKindConverter())
      .withDefault(const Constant('user'))();
  TextColumn get sourceLabel => text().withLength(max: 120).nullable()();
  IntColumn get sourceAgentRunId => integer().nullable().references(
    AgentRuns,
    #id,
    onDelete: KeyAction.setNull,
  )();
  IntColumn get sourceProjectFileId => integer().nullable().references(
    ProjectFiles,
    #id,
    onDelete: KeyAction.setNull,
  )();
  IntColumn get sourceWorkspaceFileId => integer().nullable().references(
    AgentWorkspaceFiles,
    #id,
    onDelete: KeyAction.setNull,
  )();
  TextColumn get provenanceJson => text().nullable()();
  RealColumn get confidence => real().withDefault(const Constant(1.0))();
  TextColumn get confidenceReason => text().withLength(max: 240).nullable()();
  BoolColumn get isUserVisible => boolean().withDefault(const Constant(true))();
  BoolColumn get includeInHydration =>
      boolean().withDefault(const Constant(true))();
  TextColumn get status =>
      textEnum<AgentMemoryStatus>().withDefault(const Constant('active'))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get deletedAt => dateTime().nullable()();
  TextColumn get createdBy =>
      text().withLength(max: 32).withDefault(const Constant('user'))();
  TextColumn get updatedBy =>
      text().withLength(max: 32).withDefault(const Constant('user'))();
  TextColumn get deletedBy => text().withLength(max: 32).nullable()();
  BoolColumn get isDeleted => boolean().withDefault(const Constant(false))();

  // Sync fields (v33). AgentMemories became syncable when the ToolData
  // "persistent memory" store was consolidated into it; the encrypted payload
  // rides the per-entity `sync_agent_memories` Supabase table.
  TextColumn get syncId => text().nullable()();
  IntColumn get localRevision => integer().withDefault(const Constant(0))();
  BoolColumn get pendingSync => boolean().withDefault(const Constant(false))();
}

/// File stored in a project vault under app-owned project storage.
class ProjectFiles extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get projectId => integer().references(Projects, #id)();
  TextColumn get filePath => text()();
  TextColumn get fileName => text().withLength(max: 255)();
  TextColumn get kind => textEnum<ProjectFileKind>()();
  TextColumn get mimeType => text().nullable()();
  IntColumn get fileSize => integer()();
  TextColumn get contentHash => text().nullable()();
  TextColumn get extractedText => text().nullable()();
  TextColumn get metadata => text().nullable()();
  IntColumn get currentRevision => integer().withDefault(const Constant(1))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get deletedAt => dateTime().nullable()();
  TextColumn get deletedBy => text().nullable()();

  TextColumn get syncId => text().nullable()();
  IntColumn get localRevision => integer().withDefault(const Constant(0))();
  BoolColumn get pendingSync => boolean().withDefault(const Constant(false))();
  BoolColumn get isDeleted => boolean().withDefault(const Constant(false))();
}

/// Immutable project file revision pointer. Each overwrite writes a new
/// physical file and advances ProjectFiles.currentRevision.
class ProjectFileRevisions extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get projectFileId => integer().references(ProjectFiles, #id)();
  IntColumn get revisionNumber => integer()();
  TextColumn get filePath => text()();
  IntColumn get fileSize => integer()();
  TextColumn get contentHash => text().nullable()();
  TextColumn get mimeType => text().nullable()();
  TextColumn get metadata => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  TextColumn get createdBy => text().withDefault(const Constant('user'))();
  IntColumn get agentRunId => integer().nullable().references(AgentRuns, #id)();
}

// ============ Connector Metadata Tables (v30) ============

/// Local-only connector account metadata. OAuth/session material is stored
/// outside Drift in an account-scoped secure-storage namespace.
class ConnectorAccounts extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get accountUuid => text().withLength(max: 64)();
  TextColumn get provider => text().withLength(max: 64)();
  TextColumn get providerAccountIdHash => text().withLength(max: 128)();
  TextColumn get displayEmail => text().withLength(max: 254).nullable()();
  TextColumn get displayName => text().withLength(max: 255).nullable()();
  TextColumn get status =>
      text().withLength(max: 32).withDefault(const Constant('connected'))();
  TextColumn get grantedScopesJson =>
      text().withDefault(const Constant('[]'))();
  TextColumn get metadata => text().nullable()();
  TextColumn get lastErrorType => text().withLength(max: 80).nullable()();
  DateTimeColumn get lastAuthAt => dateTime().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get disconnectedAt => dateTime().nullable()();
}

/// Local-only connector item metadata. Content bodies, OCR text, raw payloads,
/// and sync tombstones are intentionally not represented here.
class ConnectorItems extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get itemUuid => text().withLength(max: 64)();
  IntColumn get accountId => integer().references(
    ConnectorAccounts,
    #id,
    onDelete: KeyAction.cascade,
  )();
  TextColumn get provider => text().withLength(max: 64)();
  TextColumn get itemType => text().withLength(max: 64)();
  TextColumn get providerItemId => text().withLength(max: 512).nullable()();
  TextColumn get providerItemIdHash => text().withLength(max: 128)();
  TextColumn get parentProviderItemId =>
      text().withLength(max: 512).nullable()();
  TextColumn get parentProviderItemIdHash =>
      text().withLength(max: 128).nullable()();
  TextColumn get threadProviderItemId =>
      text().withLength(max: 512).nullable()();
  TextColumn get threadProviderItemIdHash =>
      text().withLength(max: 128).nullable()();
  TextColumn get title => text().withLength(max: 512).nullable()();
  TextColumn get mimeType => text().withLength(max: 127).nullable()();
  DateTimeColumn get providerCreatedAt => dateTime().nullable()();
  DateTimeColumn get providerUpdatedAt => dateTime().nullable()();
  DateTimeColumn get firstSeenAt =>
      dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get lastSeenAt => dateTime().withDefault(currentDateAndTime)();
  TextColumn get snippet => text().withLength(max: 500).nullable()();
  TextColumn get stableHash => text().withLength(max: 128).nullable()();
  TextColumn get versionToken => text().withLength(max: 512).nullable()();
  BoolColumn get isDeleted => boolean().withDefault(const Constant(false))();
  DateTimeColumn get deletedAt => dateTime().nullable()();
  TextColumn get metadata => text().nullable()();
}

/// Local-only connector incremental sync cursor metadata. Bearer-like cursor
/// secrets must be stored outside Drift and referenced by pointer only.
class ConnectorSyncCursors extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get accountId => integer().references(
    ConnectorAccounts,
    #id,
    onDelete: KeyAction.cascade,
  )();
  TextColumn get provider => text().withLength(max: 64)();
  TextColumn get itemType => text().withLength(max: 64)();
  TextColumn get cursorKind => text().withLength(max: 64)();

  /// Despite the name, this never stores raw provider cursor/bearer
  /// material: the repository only accepts secure-storage pointer values
  /// here (see ConnectorMetadataRepository cursor validation).
  TextColumn get cursorToken => text().withLength(max: 2048).nullable()();
  DateTimeColumn get cursorUpdatedAt => dateTime().nullable()();
  TextColumn get status =>
      text().withLength(max: 32).withDefault(const Constant('idle'))();
  DateTimeColumn get lastStartedAt => dateTime().nullable()();
  DateTimeColumn get lastCompletedAt => dateTime().nullable()();
  TextColumn get errorType => text().withLength(max: 80).nullable()();
  TextColumn get metadata => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
}

// ============ Sync Tables (v10) ============

/// Sync operation type enum
enum SyncOperation { create, update, delete }

/// SyncQueue table - tracks pending sync operations
/// Operations are queued here and processed in order
class SyncQueue extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get entityType =>
      text()(); // 'message', 'conversation', 'attachment'
  IntColumn get entityId => integer()(); // Local ID of the entity
  TextColumn get syncId => text().nullable()(); // Remote sync ID if known
  TextColumn get operation =>
      textEnum<SyncOperation>()(); // create, update, delete
  IntColumn get baseRevision => integer().nullable()();
  BoolColumn get hasAttemptedWrite =>
      boolean().withDefault(const Constant(false))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  IntColumn get retryCount =>
      integer().withDefault(const Constant(0))(); // Number of retry attempts
  DateTimeColumn get lastAttempt =>
      dateTime().nullable()(); // Last sync attempt
  TextColumn get errorMessage => text().nullable()(); // Last error message
}

/// SyncState table - tracks overall sync state per entity type
/// Used to know where to resume syncing from
class SyncState extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get entityType => text()
      .unique()(); // 'message', 'conversation', 'folder' - unique per entity type
  DateTimeColumn get lastSyncAt =>
      dateTime().nullable()(); // Last successful sync
  TextColumn get lastSyncCursor =>
      text().nullable()(); // Pagination cursor for resuming
  BoolColumn get syncEnabled => boolean().withDefault(
    const Constant(true),
  )(); // Whether sync is enabled for this type
}

/// WorkspaceOwners table (v41) - durable proof of which accounts have owned
/// this workspace.
///
/// Ownership was previously inferred from `subscription_cache`, which sign-out
/// deletes while leaving the data behind — so a workspace could present the
/// wrong owner and be auto-imported into someone else's account. Rows here are
/// opaque HMACs (see [WorkspaceOwnershipLabel]) and are deliberately NOT
/// cleared on sign-out; that is the entire point of the table.
class WorkspaceOwners extends Table {
  IntColumn get id => integer().autoIncrement()();

  /// HMAC of the owning account under the per-install secret. Opaque: it
  /// identifies no account to anyone who does not already hold both the
  /// secret and a candidate user id.
  TextColumn get ownerLabel => text().unique()();

  DateTimeColumn get firstSeenAt =>
      dateTime().withDefault(currentDateAndTime)();
}

// ============ Subscription Tables (v16) ============

/// Subscription status enum
enum SubscriptionPlanStatus { none, active, cancelled, expired, gracePeriod }

/// SubscriptionCache table - caches subscription status for offline access
/// This is synced from Supabase and used to gate premium features
class SubscriptionCache extends Table {
  IntColumn get id => integer().autoIncrement()();

  /// Supabase user ID this subscription belongs to
  TextColumn get userId => text()();

  /// Whether user has Pro subscription (quick check flag)
  BoolColumn get isPro => boolean().withDefault(const Constant(false))();

  /// Plan identifier: 'free', 'pro_monthly', 'pro_yearly'
  TextColumn get planId => text().withDefault(const Constant('free'))();

  /// Subscription status
  TextColumn get status => textEnum<SubscriptionPlanStatus>()();

  /// When subscription expires (null for free)
  DateTimeColumn get expiresAt => dateTime().nullable()();

  /// When this cache entry was created/updated
  DateTimeColumn get cachedAt => dateTime().withDefault(currentDateAndTime)();

  /// When we last verified with server (for staleness check)
  DateTimeColumn get lastVerifiedAt => dateTime().nullable()();

  /// RevenueCat customer ID for linking
  TextColumn get revenueCatId => text().nullable()();

  /// When free trial was started (null if never used)
  DateTimeColumn get trialStartedAt => dateTime().nullable()();

  /// When free trial expires
  DateTimeColumn get trialExpiresAt => dateTime().nullable()();
}

// ============ Tool Data Tables (v20) ============

/// ToolData table - stores structured data from tool calls, scoped to conversations
class ToolData extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get conversationId => integer().references(Conversations, #id)();
  TextColumn get category => text()(); // e.g., "meal", "expense", "task"
  TextColumn get data => text()(); // JSON object with record fields
  TextColumn get tags =>
      text().nullable()(); // JSON array of strings for filtering
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  // Sync fields
  TextColumn get syncId => text().nullable()();
  IntColumn get localRevision => integer().withDefault(const Constant(0))();
  BoolColumn get pendingSync => boolean().withDefault(const Constant(false))();
  BoolColumn get isDeleted => boolean().withDefault(const Constant(false))();
}

/// One-shot key/value stash written by schema migrations for data that a
/// later step OUTSIDE the database isolate must consume (e.g. folds into
/// SharedPreferences, which is unreachable from migration code because the
/// database runs via NativeDatabase.createInBackground). Consumers delete
/// their rows after applying them; the table is normally empty.
///
/// First use: migration v35 stashes the default system prompt's two legacy
/// skill flags for the one-time AgentChatSettings fold.
class LegacyMigrationStash extends Table {
  TextColumn get stashKey => text()();
  TextColumn get stashValue => text()();

  @override
  Set<Column> get primaryKey => {stashKey};
}

// ============ Inactive private-file manifest (v53) ============

/// Immutable private object revisions. The account SQLCipher DB protects names
/// and proofs; explicit owner keys prevent accidental cross-owner references.
class PrivateFileObjects extends Table {
  TextColumn get ownerNamespace => text()();
  TextColumn get objectId => text()();
  IntColumn get revision => integer()();
  IntColumn get formatVersion => integer().withDefault(const Constant(1))();
  IntColumn get keyId => integer().withDefault(const Constant(1))();
  IntColumn get logicalLength => integer()();
  TextColumn get logicalSha256 => text().nullable()();
  IntColumn get ciphertextLength => integer().nullable()();
  TextColumn get ciphertextSha256 => text().nullable()();
  TextColumn get displayName => text().nullable()();
  TextColumn get mimeType => text().nullable()();
  TextColumn get state => text().withDefault(const Constant('planned'))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  @override
  Set<Column> get primaryKey => {ownerNamespace, objectId, revision};
  @override
  List<String> get customConstraints => [
    "CHECK (owner_namespace = 'guest' OR (length(owner_namespace) = 64 AND owner_namespace NOT GLOB '*[^0-9a-f]*'))",
    'CHECK (revision >= 0 AND logical_length >= 0 AND format_version BETWEEN 1 AND 255 AND key_id BETWEEN 1 AND 2147483647)',
    "CHECK (state IN ('planned','verified','live','deletePending','deleted'))",
    "CHECK (state = 'planned' OR (logical_sha256 IS NOT NULL AND length(logical_sha256) = 64 AND logical_sha256 NOT GLOB '*[^0-9a-f]*' AND ciphertext_length IS NOT NULL AND ciphertext_length >= 0 AND ciphertext_sha256 IS NOT NULL AND length(ciphertext_sha256) = 64 AND ciphertext_sha256 NOT GLOB '*[^0-9a-f]*'))",
  ];
}

/// Logical aliases retain their identity through private publication and retirement.
/// A retired alias keeps its receipt without granting bytes or a native locator.
/// Live provider activation remains separately guarded.
class PrivateFileReferences extends Table {
  TextColumn get ownerNamespace => text()();
  TextColumn get referenceId => text()();
  TextColumn get ownerKind => text()();
  TextColumn get entityId => text()();
  TextColumn get slot => text()();
  TextColumn get storageKind => text().withDefault(const Constant('legacy'))();
  TextColumn get legacyLocator => text().nullable()();
  TextColumn get sourceFingerprint => text().nullable()();
  TextColumn get objectId => text().nullable()();
  IntColumn get revision => integer().nullable()();
  IntColumn get referenceVersion => integer().withDefault(const Constant(0))();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  @override
  Set<Column> get primaryKey => {ownerNamespace, referenceId};
  @override
  List<String> get customConstraints => [
    "CHECK (owner_namespace = 'guest' OR (length(owner_namespace) = 64 AND owner_namespace NOT GLOB '*[^0-9a-f]*'))",
    'UNIQUE (owner_namespace, owner_kind, entity_id, slot)',
    'FOREIGN KEY (owner_namespace, object_id, revision) REFERENCES private_file_objects (owner_namespace, object_id, revision) ON DELETE RESTRICT',
    'CHECK (reference_version >= 0)',
    "CHECK ((storage_kind = 'legacy' AND legacy_locator IS NOT NULL AND length(legacy_locator) > 0 AND source_fingerprint IS NOT NULL AND length(source_fingerprint) > 0 AND object_id IS NULL AND revision IS NULL) OR (storage_kind = 'private' AND legacy_locator IS NULL AND object_id IS NOT NULL AND revision IS NOT NULL) OR (storage_kind = 'retired' AND legacy_locator IS NULL AND object_id IS NULL AND revision IS NULL AND reference_version > 0 AND source_fingerprint IS NOT NULL AND length(source_fingerprint) = 64 AND source_fingerprint NOT GLOB '*[^0-9a-f]*'))",
  ];
}

/// Durable compare-and-set journal. Process nonce and graph generation identify
/// authority; timestamps are diagnostic and never transfer ownership.
class PrivateFileOperations extends Table {
  TextColumn get ownerNamespace => text()();
  TextColumn get operationId => text()();
  TextColumn get processNonce => text()();
  IntColumn get graphGeneration => integer()();
  TextColumn get kind => text()();
  TextColumn get phase => text().withDefault(const Constant('planned'))();
  TextColumn get referenceId => text().nullable()();
  IntColumn get expectedReferenceVersion => integer().nullable()();
  TextColumn get sourceFingerprint => text().nullable()();
  TextColumn get sourceLocator => text().nullable()();
  TextColumn get expectedReferencesJson =>
      text().withDefault(const Constant('[]'))();
  TextColumn get targetObjectId => text()();
  IntColumn get targetRevision => integer()();
  TextColumn get failureCode => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  @override
  Set<Column> get primaryKey => {ownerNamespace, operationId};
  @override
  List<String> get customConstraints => [
    "CHECK (owner_namespace = 'guest' OR (length(owner_namespace) = 64 AND owner_namespace NOT GLOB '*[^0-9a-f]*'))",
    'UNIQUE (owner_namespace, operation_id, target_object_id, target_revision)',
    'FOREIGN KEY (owner_namespace, target_object_id, target_revision) REFERENCES private_file_objects (owner_namespace, object_id, revision) ON DELETE RESTRICT',
    'FOREIGN KEY (owner_namespace, reference_id) REFERENCES private_file_references (owner_namespace, reference_id) ON DELETE RESTRICT',
    "CHECK (graph_generation >= 0 AND length(process_nonce) = 64 AND process_nonce NOT GLOB '*[^0-9a-f]*')",
    "CHECK (phase IN ('planned','written','verified','committed','deletePending','done','abortPending','aborted'))",
    'CHECK ((reference_id IS NULL AND expected_reference_version IS NULL) OR (reference_id IS NOT NULL AND expected_reference_version IS NOT NULL AND expected_reference_version >= 0))',
  ];
}

/// Prewritten producer/consumer lease ownership. There is deliberately no
/// expiry column: a clock cannot prove that native I/O or a process has stopped.
class PrivateFileLeases extends Table {
  TextColumn get ownerNamespace => text()();
  TextColumn get leaseId => text()();
  TextColumn get operationId => text()();
  TextColumn get objectId => text()();
  IntColumn get revision => integer()();
  TextColumn get processNonce => text()();
  IntColumn get graphGeneration => integer()();
  TextColumn get kind => text()();
  TextColumn get state => text().withDefault(const Constant('planned'))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
  @override
  Set<Column> get primaryKey => {ownerNamespace, leaseId};
  @override
  List<String> get customConstraints => [
    "CHECK (owner_namespace = 'guest' OR (length(owner_namespace) = 64 AND owner_namespace NOT GLOB '*[^0-9a-f]*'))",
    'FOREIGN KEY (owner_namespace, operation_id, object_id, revision) REFERENCES private_file_operations (owner_namespace, operation_id, target_object_id, target_revision) ON DELETE RESTRICT',
    'FOREIGN KEY (owner_namespace, object_id, revision) REFERENCES private_file_objects (owner_namespace, object_id, revision) ON DELETE RESTRICT',
    "CHECK (graph_generation >= 0 AND length(process_nonce) = 64 AND process_nonce NOT GLOB '*[^0-9a-f]*')",
    "CHECK (kind IN ('producer','consumer'))",
    "CHECK (state IN ('planned','active','revoked','cleanupPending','closed'))",
  ];
}
