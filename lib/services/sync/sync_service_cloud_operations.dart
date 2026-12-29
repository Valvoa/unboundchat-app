// SPDX-License-Identifier: MIT
part of 'sync_service.dart';

/// The session a cloud account read ran under changed before its wipe result
/// was acted on, the same refusal a change during the read itself produces.
const _staleCloudReadSession = FailureDiagnostic(
  reason: 'stale_auth_evidence',
  errorCode: AppErrorCode.syncAuthCancelled,
  outcome: LogOutcome.blocked,
);

/// Signs out the session [authority] was read under, then releases it.
Future<SyncResult?> _completeCloudAccountWipeTransition(
  SyncService owner,
  SyncAccountOperationAuthority authority,
) async {
  try {
    if (!authority.isCurrent()) {
      // Nothing was signed out, so the fence raised for that session is lifted.
      owner.setWiping(false);
      AppLogger.instance.event(
        _staleCloudReadSession.cloudAccountEvent,
        fields: {
          'stage': LogValue.token('partition_transition'),
          ..._staleCloudReadSession.fields,
        },
      );
      return SyncResult.failureForReason(
        SyncStatusReason.accountValidityCheckFailed,
      );
    }
    await owner._auth.handleCloudAccountWiped(authority: authority);
    return null;
  } catch (error) {
    final diagnostic = FailureDiagnostic.cloudAccount(error);
    AppLogger.instance.event(
      diagnostic.cloudAccountEvent,
      fields: {
        'stage': LogValue.token('partition_transition'),
        ...diagnostic.fields,
      },
      error: diagnostic,
    );
    return SyncResult.failureForReason(
      SyncStatusReason.accountWipeHandlingFailed,
      detail: syncDiagnosticDetail(
        error,
        fallback: SyncLog.errorSummary(error),
      ),
    );
  } finally {
    await authority.close();
  }
}

SyncResult? _fullSyncQuiescingFailure(SyncService owner, String runId) {
  if (owner._ciphertextMigration.allWorkQuiescing) {
    AppLogger.instance.event(
      LogEvents.syncCycleBlocked,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'errorCode': LogValue.errorCode(
          SyncStatusReason.aadUpgradePreparing.code,
        ),
        'reason': LogValue.name(SyncStatusReason.aadUpgradePreparing),
      },
    );
    return SyncResult.failureForReason(SyncStatusReason.aadUpgradePreparing);
  }
  return null;
}

void _logFullSyncWritesQuiescing(String runId) {
  AppLogger.instance.event(
    LogEvents.syncCycleStarted,
    fields: {
      'runRef': LogValue.ref(SyncLog.runRef(runId)),
      'mode': LogValue.token('pull_only'),
      'reason': LogValue.token('ciphertext_quiescing'),
    },
  );
}
