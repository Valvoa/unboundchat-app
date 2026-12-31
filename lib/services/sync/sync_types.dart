// SPDX-License-Identifier: MIT
/// Shared sync value types: run state, status snapshots, results, and
/// quarantine records.
///
/// Extracted from sync_service.dart to keep the orchestrator under the
/// large-file threshold; re-exported from there so import sites keep working.
library;

import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/config/app_config.dart';
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'sync_log.dart';

/// Ends a running cycle before its next send once device sync is off or its
/// switch cannot be read. Whoever throws it has already published the status.
const deviceSyncStopped = AsyncOperationCancelledException(
  'device_sync_disabled',
);

/// Sync status
enum SyncState {
  /// Not syncing, idle
  idle,

  /// Currently syncing
  syncing,

  /// Sync disabled or not configured
  disabled,

  /// Offline, waiting for connection
  offline,

  /// Error occurred during sync
  error,
}

/// Readiness shown by the shared projection; engine admission is unchanged.
/// [encryptionSetupRequired] is a signed-in account whose sync encryption has
/// not been set up yet; it keeps its specific, actionable label.
enum SyncPresentationReadiness {
  ready,
  configuring,
  notConfigured,
  encryptionSetupRequired,
  locked,
}

/// Stable, non-localized reason for a user-visible sync status.
///
/// Codes are explicit literals so diagnostics remain stable in obfuscated
/// release builds.
enum SyncStatusReason {
  syncing,
  uploadingChanges,
  downloadingChanges,
  syncingAttachments,
  recoveringUncertainUpload,
  recoveringPreviousUploads,
  complete,
  pendingRetry,
  pendingDependencies,
  localRepairRequired,
  networkErrorWillRetry,
  aadUpgradePreparing,
  encryptionUpgradePreparing,
  quarantinedItems,
  reauthenticationRequired,
  accountWiped,
  accountWipeHandlingFailed,
  accountValidityCheckFailed,
  aadUpgradeBlocked,
  encryptionUpgradeBlocked,
  subscriptionRequired,
  serverWriteDenied,
  syncCapabilityBootstrapFailed,
  realtimePullFailed,
  fullSyncFailed,
  pushFailed,
  forceResyncFailed;

  String get code => switch (this) {
    SyncStatusReason.syncing => 'syncing',
    SyncStatusReason.uploadingChanges => 'uploading_changes',
    SyncStatusReason.downloadingChanges => 'downloading_changes',
    SyncStatusReason.syncingAttachments => 'syncing_attachments',
    SyncStatusReason.recoveringUncertainUpload => 'recovering_uncertain_upload',
    SyncStatusReason.recoveringPreviousUploads => 'recovering_previous_uploads',
    SyncStatusReason.complete => 'complete',
    SyncStatusReason.pendingRetry => 'pending_retry',
    SyncStatusReason.pendingDependencies => 'pending_dependencies',
    SyncStatusReason.localRepairRequired => 'local_repair_required',
    SyncStatusReason.networkErrorWillRetry => 'network_error_will_retry',
    SyncStatusReason.aadUpgradePreparing => 'aad_upgrade_preparing',
    SyncStatusReason.encryptionUpgradePreparing =>
      'encryption_upgrade_preparing',
    SyncStatusReason.quarantinedItems => 'quarantined_items',
    SyncStatusReason.reauthenticationRequired => 'reauthentication_required',
    SyncStatusReason.accountWiped => 'account_wiped',
    SyncStatusReason.accountWipeHandlingFailed =>
      'account_wipe_handling_failed',
    SyncStatusReason.accountValidityCheckFailed =>
      'account_validity_check_failed',
    SyncStatusReason.aadUpgradeBlocked => 'aad_upgrade_blocked',
    SyncStatusReason.encryptionUpgradeBlocked => 'encryption_upgrade_blocked',
    SyncStatusReason.subscriptionRequired => 'subscription_required',
    SyncStatusReason.serverWriteDenied => 'server_write_denied',
    SyncStatusReason.syncCapabilityBootstrapFailed =>
      'sync_capability_bootstrap_failed',
    SyncStatusReason.realtimePullFailed => 'realtime_pull_failed',
    SyncStatusReason.fullSyncFailed => 'full_sync_failed',
    SyncStatusReason.pushFailed => 'push_failed',
    SyncStatusReason.forceResyncFailed => 'force_resync_failed',
  };
}

/// Internal control-flow failure that carries a stable sync classification.
final class SyncReasonException with LoggableError implements Exception {
  const SyncReasonException(this.reason, {this.cause});

  final SyncStatusReason reason;
  final Object? cause;

  @override
  String get errorCode =>
      cause is LoggableError ? (cause as LoggableError).errorCode : reason.code;

  @override
  Map<String, LogValue> get fields =>
      cause is LoggableError ? (cause as LoggableError).fields : const {};

  @override
  String toString() => errorCode;
}

/// A source-identified invariant failure. StateError compatibility preserves
/// existing control flow while the declared code survives release obfuscation.
final class SyncStateError extends StateError with LoggableError {
  SyncStateError(this.errorCode, super.message);

  @override
  final String errorCode;

  @override
  Map<String, LogValue> get fields => const {};
}

/// The server horizon is unknown, so advancing a v2 cursor would lose data.
final class SyncHorizonUnavailableException
    with LoggableError
    implements Exception {
  const SyncHorizonUnavailableException();

  @override
  String get errorCode => AppErrorCode.syncChangeHorizonUnavailable;

  @override
  Map<String, LogValue> get fields => const {};

  @override
  String toString() => SyncBlockReason.changeHorizonUnavailable;
}

/// Returns privacy-safe diagnostic detail for a sync failure.
///
/// Prefer the stable taxonomy code when the error provides one. The caller's
/// fallback remains an honest description for uncoded errors, but must not be
/// used to choose the user-visible [SyncStatusReason].
String syncDiagnosticDetail(Object error, {required String fallback}) {
  return error is LoggableError ? error.errorCode : fallback;
}

/// Sync status with details
class SyncStatus {
  final SyncState state;

  /// Unlock proof in the UI snapshot; it never grants engine admission.
  final SyncPresentationReadiness presentationReadiness;
  final double progress;
  final SyncStatusReason? reason;
  // Technical diagnostic detail only; user-visible copy comes from [reason].
  final String? message;
  final int pendingChanges;

  /// Named client obligations and neutral server housekeeping from this cycle.
  final SyncRemainingWork remainingWork;

  /// Requested native reminders this device cannot deliver without permission
  /// or platform support. Their portable cloud intent remains intact.
  final int unavailableDeviceReminders;
  final int repairRequiredCount;
  final DateTime? lastSyncTime;
  final String? errorMessage;

  /// Safe identity of one failure, retained by presentation copies.
  final String diagnosticFailureRef;

  // Pending counts by entity type for detailed UPLOAD progress display
  final int pendingFolders;
  final int pendingConversations;
  final int pendingMessages;
  final int pendingAttachments;

  // Counts by entity type for detailed DOWNLOAD progress display
  final int downloadingFolders;
  final int downloadingConversations;
  final int downloadingMessages;

  // Phase-specific attachment progress. Kept separate from the overall
  // counters because totalItems also includes internal sync records.
  final bool isSyncingAttachments;
  final int syncingAttachmentsTotal;
  final int syncedAttachments;

  // Accurate progress tracking - total items and completed count
  final int totalItems;
  final int completedItems;
  final String? currentItem; // Currently processing item description

  SyncStatus({
    required this.state,
    this.presentationReadiness = SyncPresentationReadiness.ready,
    this.progress = 0,
    this.reason,
    this.message,
    this.pendingChanges = 0,
    this.remainingWork = const SyncRemainingWork(),
    this.unavailableDeviceReminders = 0,
    this.repairRequiredCount = 0,
    this.lastSyncTime,
    this.errorMessage,
    String? diagnosticFailureRef,
    this.pendingFolders = 0,
    this.pendingConversations = 0,
    this.pendingMessages = 0,
    this.pendingAttachments = 0,
    this.downloadingFolders = 0,
    this.downloadingConversations = 0,
    this.downloadingMessages = 0,
    this.isSyncingAttachments = false,
    this.syncingAttachmentsTotal = 0,
    this.syncedAttachments = 0,
    this.totalItems = 0,
    this.completedItems = 0,
    this.currentItem,
  }) : diagnosticFailureRef =
           diagnosticFailureRef ?? SyncLog.ref(SyncLog.newRunId());

  /// Only unapplied remote rows remain; uploads and local repair are clear.
  bool get isQuarantineOnly =>
      state == SyncState.error &&
      reason == SyncStatusReason.quarantinedItems &&
      pendingChanges == 0 &&
      repairRequiredCount == 0 &&
      errorMessage == SyncStatusReason.quarantinedItems.code;

  /// Calculate progress based on completed/total items
  double get calculatedProgress {
    if (totalItems == 0) return progress;
    return completedItems / totalItems;
  }

  SyncStatus copyWith({
    SyncState? state,
    SyncPresentationReadiness? presentationReadiness,
    double? progress,
    SyncStatusReason? reason,
    String? message,
    int? pendingChanges,
    SyncRemainingWork? remainingWork,
    int? unavailableDeviceReminders,
    int? repairRequiredCount,
    DateTime? lastSyncTime,
    String? errorMessage,
    int? pendingFolders,
    int? pendingConversations,
    int? pendingMessages,
    int? pendingAttachments,
    int? downloadingFolders,
    int? downloadingConversations,
    int? downloadingMessages,
    bool? isSyncingAttachments,
    int? syncingAttachmentsTotal,
    int? syncedAttachments,
    int? totalItems,
    int? completedItems,
    String? currentItem,
  }) {
    return SyncStatus(
      diagnosticFailureRef:
          (state != null && state != this.state) ||
              (reason != null && reason != this.reason) ||
              (errorMessage != null && errorMessage != this.errorMessage)
          ? null
          : diagnosticFailureRef,
      state: state ?? this.state,
      presentationReadiness:
          presentationReadiness ?? this.presentationReadiness,
      progress: progress ?? this.progress,
      reason: reason ?? this.reason,
      message: message ?? this.message,
      pendingChanges: pendingChanges ?? this.pendingChanges,
      remainingWork: remainingWork ?? this.remainingWork,
      unavailableDeviceReminders:
          unavailableDeviceReminders ?? this.unavailableDeviceReminders,
      repairRequiredCount: repairRequiredCount ?? this.repairRequiredCount,
      lastSyncTime: lastSyncTime ?? this.lastSyncTime,
      errorMessage: errorMessage ?? this.errorMessage,
      pendingFolders: pendingFolders ?? this.pendingFolders,
      pendingConversations: pendingConversations ?? this.pendingConversations,
      pendingMessages: pendingMessages ?? this.pendingMessages,
      pendingAttachments: pendingAttachments ?? this.pendingAttachments,
      downloadingFolders: downloadingFolders ?? this.downloadingFolders,
      downloadingConversations:
          downloadingConversations ?? this.downloadingConversations,
      downloadingMessages: downloadingMessages ?? this.downloadingMessages,
      isSyncingAttachments: isSyncingAttachments ?? this.isSyncingAttachments,
      syncingAttachmentsTotal:
          syncingAttachmentsTotal ?? this.syncingAttachmentsTotal,
      syncedAttachments: syncedAttachments ?? this.syncedAttachments,
      totalItems: totalItems ?? this.totalItems,
      completedItems: completedItems ?? this.completedItems,
      currentItem: currentItem ?? this.currentItem,
    );
  }
}

/// A remote row that was fetched and decrypted but could not be applied to the
/// local database.
///
/// Quarantine exists because the alternative — aborting the pull on the first
/// unapplicable row — turned one bad row into a permanently wedged account:
/// the run never reached its push phase, so the queued mutation that forced
/// the reconciling pull never drained, and every later run repeated the same
/// failure from the same cursor. A quarantined row is retried on every
/// subsequent cycle (the entity cursor is held below it) and the run is
/// reported as degraded, never as success.
class SyncQuarantinedRow {
  final String entityType;

  /// Hashed row reference, safe to log.
  final String syncRef;

  /// Which step of the local apply threw, e.g. `insert` or `bind`.
  final String step;

  /// Privacy-safe classification from [SyncLog.errorSummary].
  final String summary;

  /// Server `updated_at` of the row, used to hold the cursor below it.
  final DateTime? serverUpdatedAt;

  const SyncQuarantinedRow({
    required this.entityType,
    required this.syncRef,
    required this.step,
    required this.summary,
    this.serverUpdatedAt,
  });

  @override
  String toString() => '$entityType $syncRef step=$step ($summary)';
}

/// Stable reasons why a sync cycle could not write.
///
/// These values cross service/scheduler boundaries, so keep them distinct:
/// only [subscriptionRequired] is allowed to trigger subscription UI and pause
/// automatic sync for the session.
abstract final class SyncBlockReason {
  static const alreadyInProgress = 'SYNC_ALREADY_IN_PROGRESS';
  static const subscriptionRequired = 'SUBSCRIPTION_REQUIRED';
  static const entitlementUnverified = 'ENTITLEMENT_UNVERIFIED';
  static const writesPaused = 'WRITES_PAUSED';
  static const serverWriteDenied = 'SERVER_WRITE_DENIED';

  /// The change-sequence horizon RPC did not answer while this device already
  /// holds v2 cursors. Retryable by design: the alternative is a silent
  /// downgrade to the v1 timestamp cursor, which permanently skips rows
  /// committed out of timestamp order.
  static const changeHorizonUnavailable = 'CHANGE_HORIZON_UNAVAILABLE';

  static bool isRetryable(String? reason) {
    return reason == entitlementUnverified ||
        reason == writesPaused ||
        reason == changeHorizonUnavailable;
  }
}

/// Reduces a write denial to the block reason this build is allowed to show.
///
/// Keyed on [AppConfig.kSubscriptionsEnabled], the single switch that says
/// whether this build sells a subscription at all. It is false on Apple
/// pure-BYOK builds today, where attributing a denial to a missing
/// subscription would show paywall copy in a build that has nothing to sell —
/// an App Store 3.1.1 risk and a dead end for the user. A server RLS/42501
/// denial is reported as the neutral [SyncBlockReason.serverWriteDenied]
/// instead. Flip that switch back on and this returns the reason unchanged,
/// so Apple behaves exactly like Android does today.
///
/// Every producer of [SyncBlockReason.subscriptionRequired] routes through
/// this single choke point, so a new call site cannot reintroduce the copy.
/// Behaviour where subscriptions are sold is unchanged: the reason is
/// returned exactly as given.
///
/// [source] names the producing call site as a bounded token; no user content
/// and no error text crosses this boundary.
String resolveWriteDenialBlockReason(String reason, {required String source}) {
  if (reason != SyncBlockReason.subscriptionRequired ||
      AppConfig.kSubscriptionsEnabled) {
    return reason;
  }
  AppLogger.instance.event(
    LogEvents.syncWriteDenialRemapped,
    fields: {
      'source': LogValue.token(source),
      'reason': LogValue.token(SyncBlockReason.serverWriteDenied),
    },
  );
  return SyncBlockReason.serverWriteDenied;
}

/// Classifies only a confirmed privilege refusal using the shared build policy.
/// Transport failures and unknown outcomes retain their retry semantics.
String? serverWriteBlockReason(Object error, {required String source}) {
  final cause = SyncLog.unwrapCause(error);
  final text = cause is PostgrestException
      ? [
          cause.message,
          cause.code,
          cause.details,
          cause.hint,
        ].whereType<Object>().join(' ').toLowerCase()
      : cause.toString().toLowerCase();
  if (!text.contains('42501') &&
      !text.contains('row-level security') &&
      !text.contains('insufficient_privilege')) {
    return null;
  }
  return resolveWriteDenialBlockReason(
    text.contains('can_user_sync')
        ? SyncBlockReason.subscriptionRequired
        : SyncBlockReason.serverWriteDenied,
    source: source,
  );
}

/// The user-visible status reason for an already-resolved write denial.
///
/// Pure: the subscription decision was already made by
/// [resolveWriteDenialBlockReason] where the denial was produced, so this only
/// projects the block reason onto the status taxonomy.
SyncStatusReason writeDenialStatusReason(String? blockReason) =>
    blockReason == SyncBlockReason.subscriptionRequired
    ? SyncStatusReason.subscriptionRequired
    : SyncStatusReason.serverWriteDenied;

/// Whether [reason] may pause automatic sync and light subscription UI.
///
/// False whenever [AppConfig.kSubscriptionsEnabled] is false: with nothing to
/// buy, pausing the scheduler until a purchase happens would strand the user
/// forever. Belt-and-braces beside [resolveWriteDenialBlockReason] — if a
/// future server change ever produced the reason again, the scheduler still
/// must not act on it.
bool pausesSyncForSubscription(SyncStatusReason? reason) =>
    reason == SyncStatusReason.subscriptionRequired &&
    AppConfig.kSubscriptionsEnabled;

/// Separate client work from server housekeeping. Cleanup is observable but
/// cannot make a completed transfer fail or become a waiting local change.
class SyncRemainingWork {
  const SyncRemainingWork({
    this.localChanges = 0,
    this.serverCleanup = 0,
    this.reminderRetries = 0,
    this.deferredDependencies = 0,
  });

  /// Unsent local rows, including held retries.
  final int localChanges;

  /// Server-owned blob deletion jobs; these do not block client convergence.
  final int serverCleanup;

  /// Device reminder actions which still need a retry.
  final int reminderRetries;

  /// Remote rows waiting for their required parent.
  final int deferredDependencies;

  /// Client work which still prevents a clean cycle.
  int get pending => localChanges + reminderRetries + deferredDependencies;

  @override
  bool operator ==(Object other) =>
      other is SyncRemainingWork &&
      localChanges == other.localChanges &&
      serverCleanup == other.serverCleanup &&
      reminderRetries == other.reminderRetries &&
      deferredDependencies == other.deferredDependencies;

  @override
  int get hashCode => Object.hash(
    localChanges,
    serverCleanup,
    reminderRetries,
    deferredDependencies,
  );
}

/// Result of a sync operation
class SyncResult {
  final bool success;
  final int pushedCount;
  final int pulledCount;

  final int conflictCount;
  final int remainingPendingCount;

  /// Named client obligations and neutral server housekeeping from this cycle.
  final SyncRemainingWork remainingWork;
  final int unavailableDeviceReminders;
  final int repairRequiredCount;
  final SyncStatusReason? reason;
  final String? error;

  /// Retain typed evidence across pipeline results; summaries cannot preserve
  /// deadlines, ownership refusals or stable source error codes.
  final Object? cause;
  final Set<String> conflictedEntityTypes;

  /// Rows this run could not apply. Non-empty means the run did useful work
  /// but must not be reported as clean.
  final List<SyncQuarantinedRow> quarantined;

  SyncResult({
    required this.success,
    this.pushedCount = 0,
    this.pulledCount = 0,
    this.conflictCount = 0,
    this.remainingPendingCount = 0,
    this.remainingWork = const SyncRemainingWork(),
    this.unavailableDeviceReminders = 0,
    this.repairRequiredCount = 0,
    this.reason,
    this.error,
    this.cause,
    this.conflictedEntityTypes = const {},
    this.quarantined = const [],
  });

  /// Whether the run completed while leaving rows unapplied.
  bool get isDegraded => success && quarantined.isNotEmpty;

  /// The reason, when the server refused this account's writes altogether.
  String? get writeDenial => switch (error) {
    SyncBlockReason.subscriptionRequired ||
    SyncBlockReason.serverWriteDenied => error,
    _ => null,
  };

  factory SyncResult.success({
    SyncRemainingWork remainingWork = const SyncRemainingWork(),
    int pushedCount = 0,
    int pulledCount = 0,
    int conflictCount = 0,
    int unavailableDeviceReminders = 0,
    int repairRequiredCount = 0,
  }) {
    return SyncResult(
      success: true,
      remainingWork: remainingWork,
      pushedCount: pushedCount,
      pulledCount: pulledCount,
      conflictCount: conflictCount,
      unavailableDeviceReminders: unavailableDeviceReminders,
      repairRequiredCount: repairRequiredCount,
    );
  }

  /// A run that finished its work but left [quarantined] rows unapplied.
  ///
  /// Deliberately `success: true`: the remaining phases (push, attachments)
  /// must still run, because holding them back is what made a single bad row
  /// unrecoverable. The caller is responsible for finalizing this as degraded.
  factory SyncResult.partial({
    SyncRemainingWork remainingWork = const SyncRemainingWork(),
    required List<SyncQuarantinedRow> quarantined,
    int pushedCount = 0,
    int pulledCount = 0,
    int conflictCount = 0,
    int remainingPendingCount = 0,
    int unavailableDeviceReminders = 0,
    int repairRequiredCount = 0,
  }) {
    assert(quarantined.isNotEmpty, 'partial result needs a quarantined row');
    return SyncResult(
      success: true,
      remainingWork: remainingWork,
      pushedCount: pushedCount,
      pulledCount: pulledCount,
      conflictCount: conflictCount,
      unavailableDeviceReminders: unavailableDeviceReminders,
      repairRequiredCount: repairRequiredCount,
      remainingPendingCount: remainingPendingCount,
      reason: SyncStatusReason.quarantinedItems,
      quarantined: quarantined,
    );
  }

  factory SyncResult.failure(
    String error, {
    Object? cause,
    SyncStatusReason? reason,
    SyncRemainingWork remainingWork = const SyncRemainingWork(),
    int pushedCount = 0,
    int unavailableDeviceReminders = 0,
    int repairRequiredCount = 0,
    Set<String> conflictedEntityTypes = const {},
  }) {
    return SyncResult(
      success: false,
      remainingWork: remainingWork,
      reason: reason,
      error: error,
      cause: cause,
      pushedCount: pushedCount,
      unavailableDeviceReminders: unavailableDeviceReminders,
      repairRequiredCount: repairRequiredCount,
      conflictedEntityTypes: conflictedEntityTypes,
    );
  }

  factory SyncResult.failureForReason(
    SyncStatusReason reason, {
    String? detail,
    SyncRemainingWork remainingWork = const SyncRemainingWork(),
    int pushedCount = 0,
    int unavailableDeviceReminders = 0,
    int repairRequiredCount = 0,
    Set<String> conflictedEntityTypes = const {},
  }) {
    return SyncResult.failure(
      detail ?? reason.code,
      remainingWork: remainingWork,
      reason: reason,
      pushedCount: pushedCount,
      unavailableDeviceReminders: unavailableDeviceReminders,
      repairRequiredCount: repairRequiredCount,
      conflictedEntityTypes: conflictedEntityTypes,
    );
  }
}
