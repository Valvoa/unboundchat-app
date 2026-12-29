// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import 'package:unboundchat/core/config/theme.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/scenario_keys.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/open_rail/kit/list_stagger.dart';
import '../../data/repositories/project_repository.dart';
import '../../../revisions/data/providers/revision_compare_provider.dart';
import '../../../revisions/presentation/widgets/revision_compare_sheet.dart';
import '../providers/project_providers.dart';
import '../screens/runtime_project_detail_screen.dart';
import '../screens/runtime_projects_screen.dart';

class ProjectFilesSheet extends ConsumerStatefulWidget {
  const ProjectFilesSheet({super.key, required this.project});

  final Project project;

  static Future<void> show({
    required BuildContext context,
    required Project project,
  }) {
    // Agent runtime v2: a project's files live in its workspace mount, so the
    // project chip and menu open the project's own Files tab instead.
    return openRuntimeProject(
      context,
      project.id,
      tab: RuntimeProjectTab.files,
    );
  }

  @override
  ConsumerState<ProjectFilesSheet> createState() => _ProjectFilesSheetState();
}

class _ProjectFilesSheetState extends ConsumerState<ProjectFilesSheet> {
  bool _adding = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final entries = ref.watch(projectFileEntriesProvider(widget.project.id));
    return Semantics(
      key: const ValueKey(ScenarioKeys.projectFilesSheet),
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
              projectName: widget.project.name,
              fileCount: entries.whenOrNull(data: (files) => files.length) ?? 0,
              adding: _adding,
              onAdd: _addFiles,
              onClose: () => Navigator.pop(context),
            ),
            Divider(height: 1, color: context.chroma.borderSubtle),
            Flexible(
              child: entries.when(
                data: (files) => files.isEmpty
                    ? _EmptyState(adding: _adding, onAdd: _addFiles)
                    : ListView.separated(
                        shrinkWrap: true,
                        // Bottom system-nav inset: modal sheets only apply
                        // the top/side safe areas, so the list must clear
                        // the edge-to-edge navigation bar itself.
                        padding: EdgeInsets.only(
                          top: AppSpacing.s,
                          bottom:
                              AppSpacing.s +
                              MediaQuery.paddingOf(context).bottom,
                        ),
                        itemCount: files.length,
                        separatorBuilder: (_, _) => Divider(
                          height: 1,
                          color: context.chroma.borderSubtle,
                        ),
                        itemBuilder: (_, index) => StaggeredReveal(
                          index: index,
                          step: AppMotionFx.projectFileStagger,
                          child: _ProjectFileRow(
                            entry: files[index],
                            onPreview: () => _showPreview(files[index]),
                            onCompare: () => _showCompare(files[index]),
                            onRemove: () => _confirmRemove(files[index]),
                          ),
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
                      'entityKind': LogValue.token('project_files_sheet'),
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
                      style: AppTypography.supporting.copyWith(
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
    if (_adding) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() => _adding = true);
    try {
      final result = await ref
          .read(projectFilesControllerProvider)
          .pickAndAddFiles(project: widget.project);
      if (!mounted) return;
      if (result.rejectedCount > 0) {
        AppFeedback.warning(context, l10n.projectFilesSkipped);
      }
    } catch (_) {
      if (!mounted) return;
      AppFeedback.error(context, l10n.projectFilesAddFailed);
    } finally {
      if (mounted) setState(() => _adding = false);
    }
  }

  Future<void> _showPreview(ProjectFileEntry entry) async {
    final preview = await ref
        .read(projectFilesControllerProvider)
        .preview(projectId: widget.project.id, fileId: entry.id);
    if (!mounted || preview == null) return;
    await showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) =>
          SafeArea(top: false, child: _PreviewSheet(preview: preview)),
    );
  }

  Future<void> _showCompare(ProjectFileEntry entry) {
    return RevisionCompareSheet.show(
      context: context,
      target: RevisionCompareTarget.projectFile(
        projectId: widget.project.id,
        fileId: entry.id,
        displayName: entry.fileName,
      ),
    );
  }

  Future<void> _confirmRemove(ProjectFileEntry entry) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: context.chroma.surface,
        surfaceTintColor: Colors.transparent,
        title: Text(
          l10n.projectFilesRemoveConfirmTitle,
          style: AppTypography.sheetTitle.copyWith(
            color: context.chroma.textPrimary,
          ),
        ),
        content: Text(
          l10n.projectFilesRemoveConfirmMessage(entry.fileName),
          style: AppTypography.supporting.copyWith(
            color: context.chroma.textSecondary,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(
              l10n.cancel,
              style: AppTypography.controlLabel.copyWith(
                color: context.chroma.textSecondary,
              ),
            ),
          ),
          FilledButton(
            style: AppButtonStyles.danger(context.chroma),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(l10n.projectFilesRemoveConfirmAction),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      final removed = await ref
          .read(projectFilesControllerProvider)
          .tombstone(projectId: widget.project.id, fileId: entry.id);
      if (!removed && mounted) {
        AppFeedback.error(context, l10n.projectFilesRemoveFailed);
      }
    } catch (_) {
      if (!mounted) return;
      AppFeedback.error(context, l10n.projectFilesRemoveFailed);
    }
  }
}

class _Header extends StatelessWidget {
  const _Header({
    required this.projectName,
    required this.fileCount,
    required this.adding,
    required this.onAdd,
    required this.onClose,
  });

  final String projectName;
  final int fileCount;
  final bool adding;
  final VoidCallback onAdd;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 14, 8, 10),
      child: Row(
        children: [
          Icon(
            AppIcons.folderOpenOutlined,
            size: 18,
            color: context.chroma.accent,
          ),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  projectName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.sheetTitle.copyWith(
                    color: context.chroma.textPrimary,
                  ),
                ),
                Text(
                  l10n.projectFileCount(fileCount),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.supporting.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                ),
              ],
            ),
          ),
          Semantics(
            button: true,
            label: l10n.projectFilesAddSemantic,
            child: IconButton(
              key: const ValueKey(ScenarioKeys.projectFilesAddButton),
              onPressed: adding ? null : onAdd,
              tooltip: adding ? l10n.projectFilesAdding : l10n.projectFilesAdd,
              icon: const Icon(AppIcons.add),
            ),
          ),
          const SizedBox(width: AppSpacing.xs),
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
  const _EmptyState({required this.adding, required this.onAdd});

  final bool adding;
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.xl),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              AppIcons.folderOpenOutlined,
              size: 34,
              color: context.chroma.textTertiary,
            ),
            const SizedBox(height: AppSpacing.m),
            Text(
              l10n.projectFilesEmptyTitle,
              textAlign: TextAlign.center,
              style: AppTypography.rowTitle.copyWith(
                color: context.chroma.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              l10n.projectFilesEmptySubtitle,
              textAlign: TextAlign.center,
              style: AppTypography.supporting.copyWith(
                color: context.chroma.textTertiary,
              ),
            ),
            const SizedBox(height: AppSpacing.l),
            OutlinedButton.icon(
              onPressed: adding ? null : onAdd,
              icon: const Icon(AppIcons.fileUploadOutlined, size: 16),
              label: Text(
                adding ? l10n.projectFilesAdding : l10n.projectFilesAdd,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ProjectFileRow extends StatelessWidget {
  const _ProjectFileRow({
    required this.entry,
    required this.onPreview,
    required this.onCompare,
    required this.onRemove,
  });

  final ProjectFileEntry entry;
  final VoidCallback onPreview;
  final VoidCallback onCompare;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      key: ValueKey('${ScenarioKeys.projectFileRowPrefix}.${entry.id}'),
      button: true,
      label: entry.fileName,
      child: ListTile(
        leading: Container(
          width: 36,
          height: 36,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: context.chroma.surfaceRaised,
            borderRadius: BorderRadius.circular(AppRadius.s),
            border: Border.all(color: context.chroma.borderSubtle),
          ),
          child: Text(
            p.extension(entry.fileName).replaceFirst('.', '').toUpperCase(),
            maxLines: 1,
            overflow: TextOverflow.clip,
            style: AppTypography.tagMono.copyWith(
              color: context.chroma.textSecondary,
            ),
          ),
        ),
        title: Text(
          entry.fileName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: AppTypography.rowTitle.copyWith(
            color: context.chroma.textPrimary,
          ),
        ),
        subtitle: Text(
          '${_formatBytes(entry.fileSize)} - r${entry.currentRevision} - '
          '${_statusLabel(l10n, entry.extractionStatus)}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: AppTypography.supporting.copyWith(
            color: context.chroma.textTertiary,
          ),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              key: ValueKey(
                '${ScenarioKeys.projectFilePreviewPrefix}.${entry.id}',
              ),
              tooltip: l10n.agentWorkspaceFilesPreview,
              onPressed: entry.hasPreview ? onPreview : null,
              icon: const Icon(AppIcons.visibilityOutlined, size: 19),
              color: context.chroma.textSecondary,
            ),
            Semantics(
              button: true,
              label: l10n.revisionCompareOpenSemantic(entry.fileName),
              child: IconButton(
                key: ValueKey(
                  '${ScenarioKeys.projectFileComparePrefix}.${entry.id}',
                ),
                tooltip: l10n.revisionCompareTitle,
                onPressed: onCompare,
                icon: const Icon(AppIcons.history, size: 19),
                color: context.chroma.textSecondary,
              ),
            ),
            IconButton(
              key: ValueKey(
                '${ScenarioKeys.projectFileDeletePrefix}.${entry.id}',
              ),
              tooltip: l10n.delete,
              onPressed: onRemove,
              icon: const Icon(AppIcons.deleteOutline, size: 19),
              color: context.chroma.danger,
            ),
          ],
        ),
      ),
    );
  }
}

class _PreviewSheet extends StatelessWidget {
  const _PreviewSheet({required this.preview});

  final ProjectFilePreview preview;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final text = preview.text;
    return Semantics(
      key: const ValueKey(ScenarioKeys.projectFilePreviewSheet),
      container: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.78,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(16, 14, 8, 10),
              child: Row(
                children: [
                  Icon(
                    AppIcons.visibilityOutlined,
                    size: 18,
                    color: context.chroma.accent,
                  ),
                  const SizedBox(width: AppSpacing.s),
                  Expanded(
                    child: Text(
                      preview.fileName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.sheetTitle.copyWith(
                        color: context.chroma.textPrimary,
                      ),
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
              child: text == null || text.trim().isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(AppSpacing.xl),
                        child: Text(
                          l10n.projectFilesPreviewUnavailable,
                          textAlign: TextAlign.center,
                          style: AppTypography.supporting.copyWith(
                            color: context.chroma.textTertiary,
                          ),
                        ),
                      ),
                    )
                  : SingleChildScrollView(
                      padding: EdgeInsetsDirectional.fromSTEB(
                        AppSpacing.l,
                        AppSpacing.l,
                        AppSpacing.l,
                        AppSpacing.l + MediaQuery.paddingOf(context).bottom,
                      ),
                      child: SelectableText(
                        text,
                        style: AppTypography.chatBody.copyWith(
                          color: context.chroma.textPrimary,
                        ),
                      ),
                    ),
            ),
            if (preview.isTruncated)
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(16, 0, 16, 14),
                child: Text(
                  l10n.agentWorkspaceFilesPreviewTruncated,
                  style: AppTypography.supporting.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

String _statusLabel(AppLocalizations l10n, ProjectFileExtractionStatus status) {
  return switch (status) {
    ProjectFileExtractionStatus.extracted =>
      l10n.agentWorkspaceExtractionExtracted,
    ProjectFileExtractionStatus.empty => l10n.agentWorkspaceExtractionEmpty,
    ProjectFileExtractionStatus.unsupported =>
      l10n.agentWorkspaceExtractionUnsupported,
    ProjectFileExtractionStatus.failed => l10n.agentWorkspaceExtractionFailed,
  };
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
}
