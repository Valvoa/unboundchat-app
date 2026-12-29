// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/local_data/local_data_identity.dart';
import '../../features/settings/presentation/widgets/sync_unlock_prompt_host.dart';
import '../../services/backup/backup_models.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';

/// Process-local completion of a restore whose Navigator may be disposed.
final class PendingBackupRestore {
  PendingBackupRestore(this.identity, void Function() releaseSuppression)
    : result = null,
      presentationOpen = true,
      _suppression = _RestoreSuppression(releaseSuppression);

  PendingBackupRestore._completed(PendingBackupRestore pending, this.result)
    : identity = pending.identity,
      presentationOpen = pending.presentationOpen,
      _suppression = pending._suppression;

  PendingBackupRestore._presentationClosed(PendingBackupRestore pending)
    : identity = pending.identity,
      result = pending.result,
      presentationOpen = false,
      _suppression = pending._suppression;

  final bool presentationOpen;
  final LocalDataIdentity identity;
  final RestoreResult? result;
  final _RestoreSuppression _suppression;

  void release() => _suppression.release();
}

final class _RestoreSuppression {
  _RestoreSuppression(this._release);
  void Function()? _release;

  void release() {
    final callback = _release;
    _release = null;
    callback?.call();
  }
}

/// Deliberately has no watched partition services: database replacement must
/// not invalidate the owner of the operation's completion.
final pendingBackupRestoreProvider =
    NotifierProvider<PendingBackupRestoreNotifier, PendingBackupRestore?>(
      PendingBackupRestoreNotifier.new,
    );

/// Holds one restore outcome across a router replacement.
class PendingBackupRestoreNotifier extends Notifier<PendingBackupRestore?> {
  @override
  PendingBackupRestore? build() {
    ref.listen(localDataIdentityProvider, (previous, current) {
      final pending = state;
      if (pending != null && pending.identity != current) {
        state = null;
        pending.release();
      }
    });
    return null;
  }

  Future<RestoreResult> run(Future<RestoreResult> Function() operation) async {
    if (state != null) throw StateError('A restore is already pending');
    final prompts = ref.read(syncUnlockPromptCoordinatorProvider.notifier);
    prompts.suppress();
    final pending = PendingBackupRestore(
      ref.read(localDataIdentityProvider),
      () {
        if (ref.mounted) prompts.releaseSuppression();
      },
    );
    state = pending;
    RestoreResult result;
    try {
      result = await operation();
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.backupRestoreFailed,
        error: error,
        stackTrace: stackTrace,
      );
      result = RestoreResult.failure('Restore failed', BackupErrorType.unknown);
    }
    if (!ref.mounted) return result;
    final current = state;
    if (current == null ||
        !identical(current._suppression, pending._suppression)) {
      return result;
    }
    if (!result.success) {
      AppLogger.instance.event(
        result.errorType == BackupErrorType.cancelled
            ? LogEvents.backupRestoreCancelled
            : LogEvents.backupRestoreFailed,
        fields: {
          'backupErrorType': LogValue.name(
            result.errorType ?? BackupErrorType.unknown,
          ),
        },
      );
    }
    // Keep only the outcome, never paths, keys, or raw service errors.
    state = PendingBackupRestore._completed(
      current,
      switch (result.partialSummary) {
        final summary? => RestoreResult.partial(
          summary: summary,
          postInstallErrorType: result.errorType,
        ),
        null when result.success => RestoreResult.success(),
        null => RestoreResult.failure(
          'Restore failed',
          result.errorType ?? BackupErrorType.unknown,
        ),
      },
    );
    return result;
  }

  void presentationClosed(PendingBackupRestore original) {
    if (!ref.mounted) return;
    final current = state;
    if (current == null ||
        !identical(current._suppression, original._suppression)) {
      return;
    }
    state = PendingBackupRestore._presentationClosed(current);
  }

  PendingBackupRestore? takeForResume(PendingBackupRestore expected) {
    if (!identical(state, expected) ||
        expected.result == null ||
        expected.presentationOpen) {
      return null;
    }
    if (ref.read(localDataPartitionAccessProvider) !=
        LocalDataPartitionAccess.ready) {
      return null;
    }
    state = null;
    if (ref.read(localDataIdentityProvider) != expected.identity) {
      expected.release();
      return null;
    }
    return expected;
  }
}
