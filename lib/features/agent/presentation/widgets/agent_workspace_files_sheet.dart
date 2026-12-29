// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/scenario_keys.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../data/providers/agent_workspace_files_provider.dart';
import '../../data/repositories/agent_workspace_repository.dart';
import 'agent_file_glyph.dart';

class AgentWorkspaceFilesSheet extends ConsumerStatefulWidget {
  const AgentWorkspaceFilesSheet({
    super.key,
    required this.run,
    this.onOpenFile,
    this.readOnly = false,
  });

  final AgentRun run;
  final Future<void> Function(AgentWorkspaceFile file)? onOpenFile;
  final bool readOnly;

  static Future<void> show({
    required BuildContext context,
    required AgentRun run,
    Future<void> Function(AgentWorkspaceFile file)? onOpenFile,
    bool readOnly = false,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: context.chroma.surface,
      barrierColor: Colors.black.withValues(alpha: 0.42),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.m)),
      ),
      builder: (_) => SafeArea(
        top: false,
        child: AgentWorkspaceFilesSheet(
          run: run,
          onOpenFile: onOpenFile,
          readOnly: readOnly,
        ),
      ),
    );
  }

  @override
  ConsumerState<AgentWorkspaceFilesSheet> createState() =>
      _AgentWorkspaceFilesSheetState();
}

class _AgentWorkspaceFilesSheetState
    extends ConsumerState<AgentWorkspaceFilesSheet> {
  bool _adding = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final entries = ref.watch(agentWorkspaceFileEntriesProvider(widget.run.id));
    return Semantics(
      key: const ValueKey(ScenarioKeys.agentWorkspaceFilesSheet),
      container: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.78,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _Header(
              adding: _adding,
              readOnly: widget.readOnly,
              onAdd: _addFiles,
              onClose: () => Navigator.pop(context),
            ),
            Divider(height: 1, color: context.chroma.borderSubtle),
            Flexible(
              child: entries.when(
                data: (files) => files.isEmpty
                    ? _EmptyState(
                        adding: _adding,
                        readOnly: widget.readOnly,
                        onAdd: _addFiles,
                      )
                    : ListView.separated(
                        shrinkWrap: true,
                        padding: const EdgeInsets.symmetric(
                          vertical: AppSpacing.s,
                        ),
                        itemCount: files.length,
                        separatorBuilder: (_, _) => Divider(
                          height: 1,
                          color: context.chroma.borderSubtle,
                        ),
                        itemBuilder: (_, index) => _WorkspaceFileRow(
                          entry: files[index],
                          canOpen: widget.onOpenFile != null,
                          readOnly: widget.readOnly,
                          onOpen: () => _openFile(files[index]),
                          onPreview: () => _showPreview(files[index]),
                          onRemove: () => _confirmRemove(files[index]),
                        ),
                      ),
                loading: () => const Padding(
                  padding: EdgeInsets.all(AppSpacing.l),
                  child: Center(child: CircularProgressIndicator()),
                ),
                error: (error, _) {
                  AppLogger.instance.event(
                    LogEvents.uiSectionUnavailable,
                    fields: {
                      'entityKind': LogValue.token(
                        'agent_workspace_files_sheet',
                      ),
                      'errorRuntimeType': LogValue.errorType(error),
                      'errorCode': LogValue.errorCode(
                        AppErrorCode.asyncReadFailed,
                      ),
                    },
                    error: error,
                  );
                  return Padding(
                    padding: const EdgeInsets.all(AppSpacing.l),
                    child: Text(
                      l10n.agentRunTimelineError,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 13,
                        color: context.chroma.textTertiary,
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _addFiles() async {
    if (widget.readOnly) return;
    if (_adding) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() => _adding = true);
    try {
      final result = await ref
          .read(agentWorkspaceFilesControllerProvider)
          .pickAndAddFiles(run: widget.run);
      if (!mounted) return;
      if (result.rejectedCount > 0) {
        AppFeedback.warning(context, l10n.agentWorkspaceFilesSkipped);
      }
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentWorkspaceFileMutationDegraded,
        fields: {
          'action': LogValue.token('add'),
          'run': LogValue.ref(LogRef.rowId(widget.run.id)),
        },
        error: error,
        localErrorDetail: true,
      );
      if (!mounted) return;
      AppFeedback.error(context, l10n.agentWorkspaceFilesAddFailed);
    } finally {
      if (mounted) setState(() => _adding = false);
    }
  }

  Future<void> _showPreview(AgentWorkspaceFileEntry entry) async {
    final preview = await ref
        .read(agentWorkspaceFilesControllerProvider)
        .preview(runId: widget.run.id, fileId: entry.id);
    if (!mounted || preview == null) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: context.chroma.surface,
      barrierColor: Colors.black.withValues(alpha: 0.42),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.m)),
      ),
      builder: (_) =>
          SafeArea(top: false, child: _PreviewSheet(preview: preview)),
    );
  }

  Future<void> _openFile(AgentWorkspaceFileEntry entry) async {
    final callback = widget.onOpenFile;
    if (callback == null) return;
    final file = await ref
        .read(agentWorkspaceFilesControllerProvider)
        .workspaceFile(runId: widget.run.id, fileId: entry.id);
    if (!mounted || file == null) return;
    await callback(file);
  }

  Future<void> _confirmRemove(AgentWorkspaceFileEntry entry) async {
    if (widget.readOnly) return;
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: context.chroma.surface,
        surfaceTintColor: Colors.transparent,
        title: Text(
          l10n.agentWorkspaceFilesRemoveConfirmTitle,
          style: TextStyle(color: context.chroma.textPrimary),
        ),
        content: Text(
          l10n.agentWorkspaceFilesRemoveConfirmMessage(entry.fileName),
          style: TextStyle(color: context.chroma.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(
              l10n.cancel,
              style: TextStyle(color: context.chroma.textSecondary),
            ),
          ),
          FilledButton(
            style: AppButtonStyles.danger(context.chroma),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(l10n.agentWorkspaceFilesRemoveConfirmAction),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      final removed = await ref
          .read(agentWorkspaceFilesControllerProvider)
          .softDelete(runId: widget.run.id, fileId: entry.id);
      if (!removed && mounted) {
        AppFeedback.error(context, l10n.agentWorkspaceFilesRemoveFailed);
      }
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentWorkspaceFileMutationDegraded,
        fields: {
          'action': LogValue.token('remove'),
          'run': LogValue.ref(LogRef.rowId(widget.run.id)),
          'file': LogValue.ref(LogRef.rowId(entry.id)),
        },
        error: error,
        localErrorDetail: true,
      );
      if (!mounted) return;
      AppFeedback.error(context, l10n.agentWorkspaceFilesRemoveFailed);
    }
  }
}

class _Header extends StatelessWidget {
  const _Header({
    required this.adding,
    required this.readOnly,
    required this.onAdd,
    required this.onClose,
  });

  final bool adding;
  final bool readOnly;
  final VoidCallback onAdd;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 14, 8, 10),
      child: Row(
        children: [
          Expanded(
            child: Text(
              l10n.agentWorkspaceFilesSheetTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.screenTitle.copyWith(
                color: context.chroma.textPrimary,
              ),
            ),
          ),
          if (!readOnly)
            Semantics(
              button: true,
              label: l10n.agentWorkspaceFilesAddSemantic,
              child: OutlinedButton.icon(
                key: const ValueKey(ScenarioKeys.agentWorkspaceFilesAddButton),
                onPressed: adding ? null : onAdd,
                icon: const Icon(AppIcons.fileUploadOutlined, size: 15),
                label: Text(
                  adding
                      ? l10n.agentWorkspaceFilesAdding
                      : l10n.agentWorkspaceFilesAdd,
                ),
                style: OutlinedButton.styleFrom(
                  foregroundColor: context.chroma.accent,
                  side: BorderSide(color: context.chroma.accentBorder),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  minimumSize: const Size(0, 44),
                ),
              ),
            ),
          if (!readOnly) const SizedBox(width: AppSpacing.xs),
          IconButton(
            tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
            onPressed: onClose,
            icon: Icon(AppIcons.close, color: context.chroma.textTertiary),
          ),
        ],
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({
    required this.adding,
    required this.readOnly,
    required this.onAdd,
  });

  final bool adding;
  final bool readOnly;
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.l),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            AppIcons.fileUploadOutlined,
            size: 24,
            color: context.chroma.textTertiary,
          ),
          const SizedBox(height: AppSpacing.s),
          Text(
            l10n.agentWorkspaceFilesEmptyTitle,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: context.chroma.textSecondary,
            ),
          ),
          if (!readOnly) ...[
            const SizedBox(height: AppSpacing.m),
            Semantics(
              button: true,
              label: l10n.agentWorkspaceFilesAddSemantic,
              child: FilledButton.icon(
                onPressed: adding ? null : onAdd,
                icon: const Icon(AppIcons.fileUploadOutlined, size: 15),
                label: Text(
                  adding
                      ? l10n.agentWorkspaceFilesAdding
                      : l10n.agentWorkspaceFilesAdd,
                ),
                style: FilledButton.styleFrom(
                  backgroundColor: context.chroma.accent,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  minimumSize: Size.zero,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _WorkspaceFileRow extends StatelessWidget {
  const _WorkspaceFileRow({
    required this.entry,
    required this.canOpen,
    required this.readOnly,
    required this.onOpen,
    required this.onPreview,
    required this.onRemove,
  });

  final AgentWorkspaceFileEntry entry;
  final bool canOpen;
  final bool readOnly;
  final VoidCallback onOpen;
  final VoidCallback onPreview;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final kind = _kindLabel(l10n, entry.kind);
    final size = l10n.agentRunFileSize(_formatBytes(entry.fileSize));
    final created = l10n.agentWorkspaceFilesCreated(
      _formatDateTime(context, entry.createdAt),
    );
    final mime = entry.mimeType == null
        ? null
        : l10n.agentWorkspaceFilesMime(entry.mimeType!);
    final status = _statusLabel(l10n, entry.extractionStatus);
    final details = [kind, ?mime, size, created].join(' · ');
    return Semantics(
      container: true,
      label: '${entry.fileName}. $details. $status',
      child: Padding(
        key: ValueKey(
          '${ScenarioKeys.agentWorkspaceFileRowPrefix}.${entry.id}',
        ),
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.l,
          vertical: AppSpacing.m,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            AgentFileGlyph(fileName: entry.fileName),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.fileName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: context.chroma.textPrimary,
                      height: 1.25,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    details,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 12,
                      color: context.chroma.textTertiary,
                      height: 1.25,
                    ),
                  ),
                  const SizedBox(height: 5),
                  _StatusPill(status: entry.extractionStatus, label: status),
                ],
              ),
            ),
            const SizedBox(width: AppSpacing.s),
            if (canOpen)
              Semantics(
                button: true,
                label: l10n.agentRunOpenFile,
                child: IconButton(
                  tooltip: l10n.agentRunOpenFile,
                  onPressed: onOpen,
                  icon: Icon(
                    AppIcons.openInFull,
                    size: 18,
                    color: context.chroma.accent,
                  ),
                ),
              ),
            Semantics(
              button: true,
              label: l10n.agentWorkspaceFilesPreviewSemantic(entry.fileName),
              child: IconButton(
                key: ValueKey(
                  '${ScenarioKeys.agentWorkspaceFilePreviewPrefix}.${entry.id}',
                ),
                tooltip: entry.hasPreview
                    ? l10n.agentWorkspaceFilesPreview
                    : l10n.agentWorkspaceFilesPreviewUnavailable,
                onPressed: entry.hasPreview ? onPreview : null,
                icon: Icon(
                  AppIcons.visibilityOutlined,
                  size: 18,
                  color: entry.hasPreview
                      ? context.chroma.accent
                      : context.chroma.textDisabled,
                ),
              ),
            ),
            if (!readOnly)
              Semantics(
                button: true,
                label: l10n.agentWorkspaceFilesRemoveSemantic(entry.fileName),
                child: IconButton(
                  key: ValueKey(
                    '${ScenarioKeys.agentWorkspaceFileDeletePrefix}.${entry.id}',
                  ),
                  tooltip: l10n.agentWorkspaceFilesRemove,
                  onPressed: onRemove,
                  icon: Icon(
                    AppIcons.deleteOutline,
                    size: 18,
                    color: context.chroma.danger,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.status, required this.label});

  final AgentWorkspaceExtractionStatus status;
  final String label;

  @override
  Widget build(BuildContext context) {
    final color = switch (status) {
      AgentWorkspaceExtractionStatus.extracted => context.chroma.success,
      AgentWorkspaceExtractionStatus.empty => context.chroma.textDisabled,
      AgentWorkspaceExtractionStatus.unsupported => context.chroma.warning,
      AgentWorkspaceExtractionStatus.failed => context.chroma.danger,
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(AppRadius.s),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontFamily: AppTypography.fontFamily,
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

class _PreviewSheet extends StatelessWidget {
  const _PreviewSheet({required this.preview});

  final AgentWorkspaceFilePreview preview;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final text = preview.text;
    return Semantics(
      key: const ValueKey(ScenarioKeys.agentWorkspaceFilePreviewSheet),
      container: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.72,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 8, 10),
              child: Row(
                children: [
                  Icon(
                    AppIcons.visibilityOutlined,
                    size: 18,
                    color: context.chroma.accent,
                  ),
                  const SizedBox(width: AppSpacing.s),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.agentWorkspaceFilesPreviewTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: AppTypography.fontFamily,
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            color: context.chroma.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          preview.fileName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: AppTypography.fontFamily,
                            fontSize: 12,
                            color: context.chroma.textTertiary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: MaterialLocalizations.of(
                      context,
                    ).closeButtonTooltip,
                    onPressed: () => Navigator.pop(context),
                    icon: Icon(
                      AppIcons.close,
                      color: context.chroma.textTertiary,
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: context.chroma.borderSubtle),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.all(AppSpacing.l),
                children: [
                  Wrap(
                    spacing: AppSpacing.s,
                    runSpacing: AppSpacing.xs,
                    children: [
                      _InfoPill(label: l10n.agentWorkspaceFilesLocalCopy),
                      _InfoPill(
                        label: _statusLabel(l10n, preview.status),
                        status: preview.status,
                      ),
                      if (preview.isTruncated)
                        _InfoPill(
                          label: l10n.agentWorkspaceFilesPreviewTruncated,
                          status: AgentWorkspaceExtractionStatus.unsupported,
                        ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.m),
                  if (text == null)
                    Text(
                      l10n.agentWorkspaceFilesPreviewUnavailable,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 13,
                        color: context.chroma.textTertiary,
                        height: 1.35,
                      ),
                    )
                  else
                    SelectableText(
                      text,
                      style: AppTypography.mono.copyWith(
                        fontSize: 12,
                        color: context.chroma.textSecondary,
                        height: 1.35,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _InfoPill extends StatelessWidget {
  const _InfoPill({required this.label, this.status});

  final String label;
  final AgentWorkspaceExtractionStatus? status;

  @override
  Widget build(BuildContext context) {
    final color = switch (status) {
      AgentWorkspaceExtractionStatus.extracted => context.chroma.success,
      AgentWorkspaceExtractionStatus.empty => context.chroma.textDisabled,
      AgentWorkspaceExtractionStatus.unsupported => context.chroma.warning,
      AgentWorkspaceExtractionStatus.failed => context.chroma.danger,
      null => context.chroma.accent,
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(AppRadius.s),
        border: Border.all(color: color.withValues(alpha: 0.32)),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontFamily: AppTypography.fontFamily,
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

String _kindLabel(AppLocalizations l10n, AgentWorkspaceFileKind kind) {
  return switch (kind) {
    AgentWorkspaceFileKind.document => l10n.agentRunFileKindDocument,
    AgentWorkspaceFileKind.image => l10n.agentRunFileKindImage,
    AgentWorkspaceFileKind.data => l10n.agentRunFileKindData,
    AgentWorkspaceFileKind.artifact => l10n.agentRunFileKindArtifact,
  };
}

String _statusLabel(
  AppLocalizations l10n,
  AgentWorkspaceExtractionStatus status,
) {
  return switch (status) {
    AgentWorkspaceExtractionStatus.extracted =>
      l10n.agentWorkspaceExtractionExtracted,
    AgentWorkspaceExtractionStatus.empty => l10n.agentWorkspaceExtractionEmpty,
    AgentWorkspaceExtractionStatus.unsupported =>
      l10n.agentWorkspaceExtractionUnsupported,
    AgentWorkspaceExtractionStatus.failed =>
      l10n.agentWorkspaceExtractionFailed,
  };
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  final kb = bytes / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(kb < 10 ? 1 : 0)} KB';
  final mb = kb / 1024;
  if (mb < 1024) return '${mb.toStringAsFixed(mb < 10 ? 1 : 0)} MB';
  final gb = mb / 1024;
  return '${gb.toStringAsFixed(gb < 10 ? 1 : 0)} GB';
}

String _formatDateTime(BuildContext context, DateTime value) {
  final local = value.toLocal();
  final material = MaterialLocalizations.of(context);
  final media = MediaQuery.maybeOf(context);
  final time = material.formatTimeOfDay(
    TimeOfDay.fromDateTime(local),
    alwaysUse24HourFormat: media?.alwaysUse24HourFormat ?? false,
  );
  return '${material.formatShortDate(local)} $time';
}
