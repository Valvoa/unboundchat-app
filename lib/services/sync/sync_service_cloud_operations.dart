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

/// Whether account and consent still allow another group of rows. New chats go
/// first through [pushChats], unless an unconfirmed create needs a pull first,
/// then [announce] tells other devices. Both take time, so it checks again.
Future<bool> _maySend(
  SyncService owner, [
  Future<void> Function()? pushChats,
  Future<void> Function()? announce,
]) async {
  Future<bool> allowed() async {
    owner._ownershipGuard.requireOwnedAuthenticatedPartition();
    if (owner.isWiping) return false;
    await owner._requireSyncOn();
    return true;
  }

  if (!await allowed()) return false;
  if (pushChats == null) return true;
  if (await hasUntriedChanges(owner._db) &&
      !await owner._queueManager.hasAttemptedCreate()) {
    await pushChats();
  }
  await announce?.call();
  return allowed();
}
