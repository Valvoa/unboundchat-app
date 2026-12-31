// SPDX-License-Identifier: MIT
import 'sync_types.dart';

/// Runtime parents must settle before legacy chats; dependent rows follow
/// legacy messages and attachment publication within the same pull horizon.
///
/// A push splits [parents]: chats need their [projects], while no chat needs
/// [skills], so a long skill queue goes up after what the person wrote.
enum RuntimeV2SyncPhase { parents, projects, skills, dependents }

/// Content-free outcome of one bounded runtime phase.
final class RuntimeV2SyncOutcome {
  const RuntimeV2SyncOutcome({
    this.changedCount = 0,
    this.deferredCount = 0,
    this.failedCount = 0,
    this.localOnlyCount = 0,
    this.remoteCleanupPendingCount = 0,
    this.writeBlockReason,
    this.unavailableDeviceReminders = 0,
    this.deviceReminderRetryCount = 0,
    this.quarantined = const [],
  });

  final int changedCount;
  final int deferredCount;
  final int failedCount;
  final int localOnlyCount;
  final int remoteCleanupPendingCount;

  /// A confirmed server policy refusal, distinct from an uncertain row failure.
  final String? writeBlockReason;
  final int unavailableDeviceReminders;
  final int deviceReminderRetryCount;
  final List<SyncQuarantinedRow> quarantined;

  RuntimeV2SyncOutcome combine(RuntimeV2SyncOutcome other) =>
      RuntimeV2SyncOutcome(
        changedCount: changedCount + other.changedCount,
        deferredCount: deferredCount + other.deferredCount,
        failedCount: failedCount + other.failedCount,
        localOnlyCount: localOnlyCount + other.localOnlyCount,
        remoteCleanupPendingCount:
            remoteCleanupPendingCount + other.remoteCleanupPendingCount,
        writeBlockReason: writeBlockReason ?? other.writeBlockReason,
        unavailableDeviceReminders:
            unavailableDeviceReminders + other.unavailableDeviceReminders,
        deviceReminderRetryCount:
            deviceReminderRetryCount + other.deviceReminderRetryCount,
        quarantined: [...quarantined, ...other.quarantined],
      );
}

/// Holds the affected cursor until the named parent commits; it never turns
/// an unavailable parent into a permanently orphaned or acknowledged row.
final class RuntimeV2SyncDependencyMissing implements Exception {
  const RuntimeV2SyncDependencyMissing(this.parentType);
  final String parentType;

  @override
  String toString() => 'runtime_v2_parent_missing:$parentType';
}
