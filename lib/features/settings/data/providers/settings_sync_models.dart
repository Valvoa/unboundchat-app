// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import '../../../../services/sync/sync_auth_service.dart'
    show
        CloudDataStats,
        SyncAuthResult,
        SyncGenerationReauthenticationIdentity,
        WipeRemoteResult;
import '../../../../services/sync/sync_conflict_handler.dart'
    show ConflictResolution, ConflictResolutionBatchResult, SyncConflict;
import '../../../../services/sync/sync_types.dart'
    show SyncResult, SyncStatusReason;

final class SettingsGenerationReauthentication {
  const SettingsGenerationReauthentication({
    required this.salt,
    required this.fromGeneration,
    required this.toGeneration,
  });

  final Uint8List salt;
  final int? fromGeneration;
  final int toGeneration;

  SyncGenerationReauthenticationIdentity toService() {
    return SyncGenerationReauthenticationIdentity(
      salt: salt,
      fromGeneration: fromGeneration,
      toGeneration: toGeneration,
    );
  }
}

class SettingsSyncAuthResult {
  const SettingsSyncAuthResult({
    required this.success,
    this.error,
    this.errorCode,
    required this.isNewUser,
  });

  final bool success;
  final String? error;
  final String? errorCode;
  final bool isNewUser;

  factory SettingsSyncAuthResult.fromService(SyncAuthResult result) {
    return SettingsSyncAuthResult(
      success: result.success,
      error: result.error,
      errorCode: result.errorCode,
      isNewUser: result.isNewUser,
    );
  }
}

class SettingsCloudDataStats {
  const SettingsCloudDataStats({
    required this.conversationCount,
    required this.messageCount,
  });

  final int conversationCount;
  final int messageCount;

  bool get hasData => conversationCount > 0 || messageCount > 0;

  factory SettingsCloudDataStats.fromService(CloudDataStats stats) {
    return SettingsCloudDataStats(
      conversationCount: stats.conversationCount,
      messageCount: stats.messageCount,
    );
  }
}

/// Why a cloud wipe was refused before anything was wiped.
enum SettingsWipeRefusal {
  /// The server confirmed this account cannot set sync up again.
  notEntitled('not_entitled'),

  /// The entitlement answer is unknown; the person may retry.
  entitlementCheckFailed('entitlement_check_failed'),

  /// No cloud wipe is offered now; see `syncIdentityResetOfferedProvider`.
  identityResetPaused('identity_reset_paused');

  const SettingsWipeRefusal(this.diagnosticToken);

  /// Content-free `reason` on the remote-wipe blocked event.
  final String diagnosticToken;
}

class SettingsWipeRemoteResult {
  const SettingsWipeRemoteResult({
    required this.success,
    this.error,
    this.errorCode,
    this.outcomeUnknown = false,
    this.refusedBeforeWipe,
    required this.conversationsDeleted,
    required this.messagesDeleted,
    required this.attachmentsDeleted,
  });

  /// Nothing was sent to the wipe RPC and the local reset never began.
  const SettingsWipeRemoteResult.refused(
    SettingsWipeRefusal this.refusedBeforeWipe, {
    this.errorCode,
  }) : success = false,
       error = null,
       outcomeUnknown = false,
       conversationsDeleted = 0,
       messagesDeleted = 0,
       attachmentsDeleted = 0;

  final bool success;
  final String? error;
  final String? errorCode;
  final bool outcomeUnknown;
  final SettingsWipeRefusal? refusedBeforeWipe;
  final int conversationsDeleted;
  final int messagesDeleted;
  final int attachmentsDeleted;

  factory SettingsWipeRemoteResult.fromService(WipeRemoteResult result) {
    return SettingsWipeRemoteResult(
      success: result.success,
      error: result.error,
      errorCode: result.errorCode,
      outcomeUnknown: result.outcomeUnknown,
      conversationsDeleted: result.conversationsDeleted,
      messagesDeleted: result.messagesDeleted,
      attachmentsDeleted: result.attachmentsDeleted,
    );
  }
}

class SettingsAttachmentDeleteResult {
  const SettingsAttachmentDeleteResult({
    required this.success,
    this.error,
    required this.deletedCount,
    this.releaseUploads,
  });

  final bool success;
  final String? error;
  final int deletedCount;
  final void Function()? releaseUploads;
}

class SettingsSyncResult {
  const SettingsSyncResult({
    required this.success,
    this.reason,
    this.error,
    this.remainingPendingCount = 0,
    this.repairRequiredCount = 0,
  });

  final bool success;
  final SyncStatusReason? reason;
  final String? error;
  final int remainingPendingCount;
  final int repairRequiredCount;

  factory SettingsSyncResult.fromService(SyncResult result) {
    return SettingsSyncResult(
      success: result.success,
      reason: result.reason,
      error: result.error,
      remainingPendingCount: result.remainingPendingCount,
      repairRequiredCount: result.repairRequiredCount,
    );
  }
}

class SettingsSyncConflict {
  const SettingsSyncConflict({
    required this.id,
    required this.entityType,
    required this.localId,
    this.conflictId,
    required this.localTitle,
    this.remoteTitle,
    required this.localUpdatedAt,
    this.remoteUpdatedAt,
    required this.hasConflictCopy,
  });

  final int id;
  final String entityType;
  final int localId;
  final int? conflictId;
  final String localTitle;
  final String? remoteTitle;
  final DateTime localUpdatedAt;
  final DateTime? remoteUpdatedAt;
  final bool hasConflictCopy;

  factory SettingsSyncConflict.fromService(SyncConflict conflict) {
    return SettingsSyncConflict(
      id: conflict.id,
      entityType: conflict.entityType,
      localId: conflict.localId,
      conflictId: conflict.conflictId,
      localTitle: conflict.localTitle,
      remoteTitle: conflict.remoteTitle,
      localUpdatedAt: conflict.localUpdatedAt,
      remoteUpdatedAt: conflict.remoteUpdatedAt,
      hasConflictCopy: conflict.hasConflictCopy,
    );
  }
}

final class SettingsConflictResolutionBatchResult {
  const SettingsConflictResolutionBatchResult({
    required this.resolved,
    required this.failed,
  });

  final int resolved;
  final int failed;

  int get total => resolved + failed;

  factory SettingsConflictResolutionBatchResult.fromService(
    ConflictResolutionBatchResult result,
  ) {
    return SettingsConflictResolutionBatchResult(
      resolved: result.resolved,
      failed: result.failed,
    );
  }
}

enum SettingsConflictResolution {
  keepLocal,
  keepRemote,
  keepBoth,
  merge;

  ConflictResolution toService() {
    switch (this) {
      case SettingsConflictResolution.keepLocal:
        return ConflictResolution.keepLocal;
      case SettingsConflictResolution.keepRemote:
        return ConflictResolution.keepRemote;
      case SettingsConflictResolution.keepBoth:
        return ConflictResolution.keepBoth;
      case SettingsConflictResolution.merge:
        return ConflictResolution.merge;
    }
  }
}
