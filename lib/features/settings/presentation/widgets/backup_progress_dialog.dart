// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../services/backup/backup_models.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_event.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/open_rail/pixel_progress.dart';
import 'dialog_primitives.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Dialog showing backup/restore progress.
class BackupProgressDialog<T> extends StatefulWidget {
  final String title;
  final Future<T> Function(BackupProgressCallback onProgress) operation;
  final VoidCallback? onCancel;
  final LogEvent failureEvent;

  /// Signals that this presentation is gone, including Navigator disposal.
  /// Runs after disposal so an operation owner can safely update providers.
  final VoidCallback? onDisposed;

  const BackupProgressDialog({
    super.key,
    required this.title,
    required this.operation,
    this.onCancel,
    this.onDisposed,
    this.failureEvent = LogEvents.uiActionFailed,
  });

  @override
  State<BackupProgressDialog<T>> createState() =>
      _BackupProgressDialogState<T>();
}

class _BackupProgressDialogState<T> extends State<BackupProgressDialog<T>> {
  BackupProgress _progress = const BackupProgress(
    stage: BackupStage.preparing,
    progress: 0,
  );
  bool _cancellationRequested = false;
  T? _result;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _startOperation();
  }

  @override
  void dispose() {
    final onDisposed = widget.onDisposed;
    if (onDisposed != null) scheduleMicrotask(onDisposed);
    super.dispose();
  }

  Future<void> _startOperation() async {
    try {
      _result = await widget.operation((progress) {
        if (!_cancellationRequested && mounted) {
          setState(() => _progress = progress);
        }
      });
      if (mounted) {
        Navigator.of(context).pop(_result);
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        widget.failureEvent,
        fields: {'stage': LogValue.token(_progress.stage.name)},
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        setState(() {
          _error = error;
          _progress = const BackupProgress(
            stage: BackupStage.failed,
            progress: 0,
          );
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final isFailed = _progress.stage == BackupStage.failed;
    final isCancelling = _cancellationRequested && !isFailed;
    final error = _error;
    final failureMessage = switch (error) {
      BackupException(type: BackupErrorType.databaseError)
          when widget.failureEvent == LogEvents.backupRestoreFailed =>
        l10n.restoreFailed(l10n.agentFailureRecoveryRetryLater),
      BackupException(:final type) when type.isOutcomeUnknown =>
        l10n.backupCreationUnconfirmed,
      _ => l10n.unknownError,
    };
    final canCancel =
        widget.onCancel != null &&
        _progress.cancellable &&
        !_cancellationRequested;

    return AppDialog(
      icon: isFailed ? AppIcons.errorOutline : AppIcons.history,
      iconColor: isFailed ? context.chroma.danger : context.chroma.accent,
      title: widget.title,
      titleAlign: TextAlign.center,
      maxWidth: 380,
      body: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PopScope<Object?>(
            canPop: isFailed,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop && canCancel) _requestCancellation();
            },
            child: const SizedBox.shrink(),
          ),
          if (isFailed && _error != null)
            AppCallout(
              tone: CalloutTone.error,
              icon: AppIcons.errorOutline,
              message: failureMessage,
            )
          else ...[
            PixelProgress(
              value: _progress.progress,
              semanticLabel: widget.title,
            ),
            const SizedBox(height: AppSpacing.m),
            Row(
              children: [
                Expanded(
                  child: Text(
                    isCancelling
                        ? l10n.agentProgressCancelling
                        : _getStageText(l10n, _progress.stage),
                    style: AppTypography.supporting.copyWith(
                      color: context.chroma.textSecondary,
                    ),
                  ),
                ),
                Text(
                  '${_progress.progressPercent}%',
                  style: AppTypography.mono.copyWith(
                    color: context.chroma.textPrimary,
                  ),
                ),
              ],
            ),
            if (_progress.currentItem != null) ...[
              const SizedBox(height: 2),
              Center(
                child: Text(
                  _progress.currentItem!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.supporting.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                ),
              ),
            ],
            if (_progress.totalItems != null &&
                _progress.processedItems != null) ...[
              const SizedBox(height: 4),
              Center(
                child: Text(
                  '${_progress.processedItems} / ${_progress.totalItems}',
                  style: AppTypography.mono.copyWith(
                    fontSize: 11,
                    color: context.chroma.textTertiary,
                  ),
                ),
              ),
            ],
          ],
        ],
      ),
      actions: [
        if (isFailed)
          AppDialogButton(
            label: MaterialLocalizations.of(context).closeButtonLabel,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => Navigator.of(context).pop(),
          )
        else if (canCancel)
          AppDialogButton(
            label: MaterialLocalizations.of(context).cancelButtonLabel,
            variant: AppDialogButtonVariant.ghost,
            onPressed: _requestCancellation,
          ),
      ],
    );
  }

  void _requestCancellation() {
    if (_cancellationRequested ||
        widget.onCancel == null ||
        !_progress.cancellable) {
      return;
    }
    setState(() => _cancellationRequested = true);
    widget.onCancel!();
  }

  String _getStageText(AppLocalizations l10n, BackupStage stage) {
    switch (stage) {
      case BackupStage.preparing:
        return l10n.preparing;
      case BackupStage.exportingDatabase:
        return l10n.exportingDatabase;
      case BackupStage.exportingPreferences:
        return l10n.exportingPreferences;
      case BackupStage.exportingApiKeys:
        return l10n.exportingApiKeys;
      case BackupStage.packingAttachments:
        return l10n.packingAttachments;
      case BackupStage.creatingArchive:
        return l10n.creatingArchive;
      case BackupStage.encrypting:
        return l10n.encrypting;
      case BackupStage.uploading:
        return l10n.uploadingToCloud;
      case BackupStage.downloading:
        return l10n.downloadingBackup;
      case BackupStage.decrypting:
        return l10n.decrypting;
      case BackupStage.extractingArchive:
        return l10n.extractingArchive;
      case BackupStage.restoringDatabase:
        return l10n.restoringDatabase;
      case BackupStage.restoringPreferences:
        return l10n.restoringPreferences;
      case BackupStage.restoringApiKeys:
        return l10n.restoringApiKeys;
      case BackupStage.restoringAttachments:
        return l10n.restoringAttachments;
      case BackupStage.complete:
        return l10n.complete;
      case BackupStage.failed:
        return l10n.failed;
    }
  }
}
