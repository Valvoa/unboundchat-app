// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/app_icons.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../features/settings/data/providers/settings_service_providers.dart';
import '../../features/settings/presentation/widgets/sync_unlock_prompt_host.dart';
import '../../l10n/app_localizations.dart';
import '../../services/backup/backup_models.dart'
    show BackupErrorType, BackupErrorTypeCode;
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../providers/pending_backup_restore.dart';
import '../utils/app_overlays.dart';
import 'app_feedback.dart';
import 'sync_locked_banner.dart';

/// Reattaches restore completion to the rebuilt router after database cutover.
class BackupRestoreCompletionHost extends ConsumerStatefulWidget {
  const BackupRestoreCompletionHost({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<BackupRestoreCompletionHost> createState() =>
      _BackupRestoreCompletionHostState();
}

class _BackupRestoreCompletionHostState
    extends ConsumerState<BackupRestoreCompletionHost> {
  PendingBackupRestore? _scheduled;
  PendingBackupRestore? _active;

  @override
  void dispose() {
    final active = _active;
    if (active != null) scheduleMicrotask(active.release);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pending = ref.watch(pendingBackupRestoreProvider);
    final access = ref.watch(localDataPartitionAccessProvider);
    if (pending?.result != null &&
        !pending!.presentationOpen &&
        access == LocalDataPartitionAccess.ready &&
        !identical(_scheduled, pending)) {
      _scheduled = pending;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        final claimed = ref
            .read(pendingBackupRestoreProvider.notifier)
            .takeForResume(pending);
        if (claimed == null) return;
        _active = claimed;
        try {
          await _complete(claimed);
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.backupRestoreFailed,
            error: error,
            stackTrace: stackTrace,
          );
        } finally {
          claimed.release();
          if (identical(_active, claimed)) _active = null;
        }
      });
    }
    return widget.child;
  }

  bool _owns(PendingBackupRestore pending) =>
      mounted &&
      ref.read(localDataPartitionAccessProvider) ==
          LocalDataPartitionAccess.ready &&
      ref.read(localDataIdentityProvider) == pending.identity;

  Future<void> _complete(PendingBackupRestore pending) async {
    if (!mounted || !_owns(pending)) return;
    final l10n = AppLocalizations.of(context)!;
    final result = pending.result!;
    if (result.errorType == BackupErrorType.cancelled) return;
    if (!result.success) {
      AppFeedback.error(
        context,
        l10n.restoreFailed(switch (result.errorType?.errorCode) {
          AppErrorCode.backupIncompatibleVersion => l10n.requiredUpdate,
          AppErrorCode.backupCorrupted ||
          AppErrorCode.backupChecksumMismatch ||
          AppErrorCode.backupDecryptionFailed => l10n.corruptedBackup,
          AppErrorCode.backupInvalidSecurityKey => l10n.invalidSecurityKey,
          AppErrorCode.backupDatabaseError =>
            l10n.agentFailureRecoveryRetryLater,
          AppErrorCode.backupFileAccessDenied =>
            l10n.backupFailureReasonFileAccess,
          AppErrorCode.backupSizeLimitExceeded =>
            l10n.backupFailureReasonSizeLimit,
          AppErrorCode.backupInsufficientStorage =>
            l10n.backupFailureReasonStorage,
          _ => l10n.unknownError,
        }),
      );
      return;
    }
    final summary = result.partialSummary;
    await showAppDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(l10n.restoreComplete),
        content: Text(
          summary == null
              ? l10n.restoreCompleteMessage
              : '${l10n.backupRestorePartialComplete(summary.omittedAttachmentCount)}'
                    '\n\n${l10n.restoreCompleteMessage}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(MaterialLocalizations.of(dialogContext).okButtonLabel),
          ),
        ],
      ),
    );
    if (!mounted || !_owns(pending)) return;
    SyncUnlockPromptResult? unlockResult;
    if (ref.read(syncUnlockStateProvider).isUnlockRequired) {
      unlockResult = await showSyncUnlockPrompt(
        context: context,
        ref: ref,
        ignoreSuppression: true,
      );
    }
    if (!mounted || !_owns(pending)) return;
    if (unlockResult == SyncUnlockPromptResult.unlocked) {
      await showAppDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => AlertDialog(
          icon: const Icon(AppIcons.cloudSyncOutlined),
          title: Text(l10n.syncing),
          content: Text(l10n.syncUploadingDeviceData),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(
                MaterialLocalizations.of(dialogContext).okButtonLabel,
              ),
            ),
          ],
        ),
      );
    }
    if (!mounted || !_owns(pending)) return;
    await ref.read(settingsSentryLifecycleProvider).flushAndExit();
  }
}
