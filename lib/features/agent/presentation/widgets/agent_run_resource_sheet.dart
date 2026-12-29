// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/scenario_keys.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../projects/data/repositories/project_repository.dart';
import '../../../revisions/data/providers/revision_compare_provider.dart';
import '../../../revisions/presentation/widgets/revision_compare_sheet.dart';
import '../../data/repositories/agent_run_repository.dart';

typedef AgentRunSourceAction = Future<void> Function(AgentRunSource source);
typedef AgentRunWorkspaceFileAction =
    Future<void> Function(AgentWorkspaceFile file);

class AgentRunResourceSheet {
  const AgentRunResourceSheet._();

  static Future<void> showSources({
    required BuildContext context,
    required List<AgentRunSource> sources,
    AgentRunSourceAction? onOpenSource,
  }) {
    final l10n = AppLocalizations.of(context)!;
    return _showSheet(
      context: context,
      title: l10n.sources,
      emptyText: l10n.agentRunNoSources,
      children: [
        for (final (index, source) in sources.indexed)
          _SourceResourceRow(
            number: index + 1,
            source: source,
            onOpenSource: onOpenSource,
          ),
      ],
    );
  }

  static Future<void> showWorkspaceFiles({
    required BuildContext context,
    required List<AgentWorkspaceFile> files,
    AgentRunWorkspaceFileAction? onOpenFile,
  }) {
    final l10n = AppLocalizations.of(context)!;
    final visible = files
        .where((file) => file.kind != AgentWorkspaceFileKind.artifact)
        .toList(growable: false);
    return _showSheet(
      context: context,
      title: l10n.files,
      emptyText: l10n.agentRunNoFiles,
      children: [
        for (final file in visible)
          _FileResourceRow(file: file, onOpenFile: onOpenFile),
      ],
    );
  }

  static Future<void> showProjectFileRevisions({
    required BuildContext context,
    required List<AgentRunProjectFileRevision> revisions,
  }) {
    final l10n = AppLocalizations.of(context)!;
    return _showSheet(
      context: context,
      title: l10n.agentRunProjectFilesSheetTitle,
      emptyText: l10n.agentRunNoProjectFiles,
      children: [
        for (final revision in revisions)
          _ProjectFileRevisionResourceRow(change: revision),
      ],
    );
  }

  static Future<void> _showSheet({
    required BuildContext context,
    required String title,
    required String emptyText,
    required List<Widget> children,
  }) {
    return showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheetContext) {
        return SafeArea(
          top: false,
          child: _ResourceSheetScaffold(
            title: title,
            emptyText: emptyText,
            children: children,
          ),
        );
      },
    );
  }
}

class _ResourceSheetScaffold extends StatelessWidget {
  const _ResourceSheetScaffold({
    required this.title,
    required this.emptyText,
    required this.children,
  });

  final String title;
  final String emptyText;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.72,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(16, 14, 8, 10),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.screenTitle.copyWith(
                      color: context.chroma.textPrimary,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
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
            child: children.isEmpty
                ? Padding(
                    padding: const EdgeInsets.all(AppSpacing.l),
                    child: Text(
                      emptyText,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 13,
                        color: context.chroma.textTertiary,
                      ),
                    ),
                  )
                : ListView.separated(
                    shrinkWrap: true,
                    padding: const EdgeInsets.symmetric(vertical: AppSpacing.s),
                    itemCount: children.length,
                    separatorBuilder: (_, _) =>
                        Divider(height: 1, color: context.chroma.borderSubtle),
                    itemBuilder: (_, index) => children[index],
                  ),
          ),
        ],
      ),
    );
  }
}

class _ProjectFileRevisionResourceRow extends StatelessWidget {
  const _ProjectFileRevisionResourceRow({required this.change});

  final AgentRunProjectFileRevision change;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final title = _safeFileName(change.file.fileName);
    final mimeType = _safeText(
      change.revision.mimeType ?? change.file.mimeType,
    );
    final details = [
      _projectFileKindLabel(l10n, change.file.kind),
      l10n.agentFileOperationRevision(
        change.revision.revisionNumber.toString(),
      ),
      l10n.agentRunFileSize(_formatBytes(change.revision.fileSize)),
      ?mimeType,
    ].join(' . ');
    return Semantics(
      container: true,
      label: '$title. $details',
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.l,
          vertical: AppSpacing.m,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Icon(
              _projectFileIcon(change.file.kind),
              size: 16,
              color: context.chroma.accent,
            ),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: context.chroma.textPrimary,
                      height: 1.25,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    details,
                    maxLines: 2,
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
            const SizedBox(width: AppSpacing.s),
            Semantics(
              button: true,
              label: l10n.revisionCompareOpenSemantic(title),
              child: IconButton(
                key: ValueKey(
                  '${ScenarioKeys.projectFileComparePrefix}.${change.file.id}.${change.revision.revisionNumber}',
                ),
                tooltip: l10n.revisionCompareTitle,
                onPressed: () => RevisionCompareSheet.show(
                  context: context,
                  target: RevisionCompareTarget.projectFile(
                    projectId: change.file.projectId,
                    fileId: change.file.id,
                    displayName: title,
                  ),
                  initialBaseRevision: change.revision.revisionNumber > 1
                      ? change.revision.revisionNumber - 1
                      : change.revision.revisionNumber,
                  initialTargetRevision: change.revision.revisionNumber,
                ),
                icon: const Icon(AppIcons.history, size: 18),
                color: context.chroma.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SourceResourceRow extends StatelessWidget {
  const _SourceResourceRow({
    required this.number,
    required this.source,
    this.onOpenSource,
  });

  final int number;
  final AgentRunSource source;
  final AgentRunSourceAction? onOpenSource;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final displayUrl =
        _safeDisplayUrl(source.url) ?? l10n.agentRunSourceHostUnknown;
    final title = _safeText(source.title) ?? displayUrl;
    final snippet = _safeText(source.snippet);
    final kind = _sourceKindLabel(l10n, source.sourceKind);
    final canOpen =
        onOpenSource != null || _launchableWebUri(source.url) != null;
    return Semantics(
      container: true,
      label:
          '$number. $title. $kind. $displayUrl'
          '${snippet == null ? '' : '. $snippet'}',
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.l,
          vertical: AppSpacing.m,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Container(
              width: 26,
              height: 26,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: context.chroma.accentContainer,
                borderRadius: AppRadius.rPill,
              ),
              child: Text(
                '$number',
                style: AppTypography.mono.copyWith(
                  color: context.chroma.accentInk,
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.rowTitle.copyWith(
                      color: context.chroma.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '$kind · $displayUrl',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.supporting.copyWith(
                      color: context.chroma.textTertiary,
                    ),
                  ),
                  if (snippet != null) ...[
                    const SizedBox(height: 5),
                    Text(
                      snippet,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.supporting.copyWith(
                        color: context.chroma.textSecondary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (canOpen) ...[
              const SizedBox(width: AppSpacing.s),
              Semantics(
                button: true,
                label: l10n.agentRunOpenSource,
                child: IconButton(
                  key: ValueKey(
                    '${ScenarioKeys.agentRunResourceActionPrefix}.source.${source.id}',
                  ),
                  tooltip: l10n.agentRunOpenSource,
                  onPressed: () => _openSource(source, onOpenSource),
                  icon: Icon(
                    AppIcons.openInNew,
                    size: 18,
                    color: context.chroma.accent,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _openSource(
    AgentRunSource source,
    AgentRunSourceAction? callback,
  ) async {
    if (callback != null) {
      await callback(source);
      return;
    }
    final uri = _launchableWebUri(source.url);
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }
}

class _FileResourceRow extends StatelessWidget {
  const _FileResourceRow({required this.file, this.onOpenFile});

  final AgentWorkspaceFile file;
  final AgentRunWorkspaceFileAction? onOpenFile;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final title = _safeFileName(file.fileName);
    final kind = _fileKindLabel(l10n, file.kind);
    final details = [
      kind,
      l10n.agentRunFileSize(_formatBytes(file.fileSize)),
      if (_safeText(file.mimeType) != null) _safeText(file.mimeType)!,
    ].join(' . ');
    return Semantics(
      container: true,
      label: '$title. $details',
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.l,
          vertical: AppSpacing.m,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Icon(_fileIcon(file.kind), size: 16, color: context.chroma.accent),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: context.chroma.textPrimary,
                      height: 1.25,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    details,
                    maxLines: 2,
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
            if (onOpenFile != null) ...[
              const SizedBox(width: AppSpacing.s),
              Semantics(
                button: true,
                label: file.kind == AgentWorkspaceFileKind.artifact
                    ? l10n.agentRunOpenArtifact
                    : l10n.agentRunOpenFile,
                child: IconButton(
                  key: ValueKey(
                    '${ScenarioKeys.agentRunResourceActionPrefix}.file.${file.id}',
                  ),
                  tooltip: file.kind == AgentWorkspaceFileKind.artifact
                      ? l10n.agentRunOpenArtifact
                      : l10n.agentRunOpenFile,
                  onPressed: () => onOpenFile!(file),
                  icon: Icon(
                    AppIcons.openInFull,
                    size: 18,
                    color: context.chroma.accent,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  IconData _fileIcon(AgentWorkspaceFileKind kind) {
    return switch (kind) {
      AgentWorkspaceFileKind.document => AppIcons.descriptionOutlined,
      AgentWorkspaceFileKind.image => AppIcons.image,
      AgentWorkspaceFileKind.data => AppIcons.dataObject,
      AgentWorkspaceFileKind.artifact => AppIcons.saveOutlined,
    };
  }
}

String? _safeText(String? value) {
  final trimmed = value?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  return trimmed.replaceAll(RegExp(r'[\r\n\t]+'), ' ');
}

String _safeFileName(String value) {
  final normalized = value.trim().split(RegExp(r'[\\/]')).last.trim();
  if (normalized.isEmpty) return 'file';
  return normalized.replaceAll(RegExp(r'[\r\n\t]+'), ' ');
}

String? _safeDisplayUrl(String? rawUrl) {
  final uri = _launchableWebUri(rawUrl);
  if (uri == null || uri.host.isEmpty) return null;
  final path = uri.path.trim();
  if (path.isEmpty || path == '/') return uri.host;
  return '${uri.host}$path';
}

Uri? _launchableWebUri(String? rawUrl) {
  final sanitized = sanitizeAgentSourceUrl(rawUrl);
  if (sanitized == null) return null;
  final uri = Uri.tryParse(sanitized);
  if (uri == null) return null;
  if (uri.scheme != 'https' && uri.scheme != 'http') return null;
  return uri;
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

String _sourceKindLabel(AppLocalizations l10n, AgentRunSourceKind kind) {
  return switch (kind) {
    AgentRunSourceKind.web => l10n.agentRunSourceKindWeb,
    AgentRunSourceKind.workspaceFile => l10n.agentRunSourceKindWorkspaceFile,
    AgentRunSourceKind.generated => l10n.agentRunSourceKindGenerated,
  };
}

String _fileKindLabel(AppLocalizations l10n, AgentWorkspaceFileKind kind) {
  return switch (kind) {
    AgentWorkspaceFileKind.document => l10n.agentRunFileKindDocument,
    AgentWorkspaceFileKind.image => l10n.agentRunFileKindImage,
    AgentWorkspaceFileKind.data => l10n.agentRunFileKindData,
    AgentWorkspaceFileKind.artifact => l10n.agentRunFileKindArtifact,
  };
}

String _projectFileKindLabel(AppLocalizations l10n, ProjectFileKind kind) {
  return switch (kind) {
    ProjectFileKind.document => l10n.agentRunFileKindDocument,
    ProjectFileKind.image => l10n.agentRunFileKindImage,
    ProjectFileKind.data => l10n.agentRunFileKindData,
    ProjectFileKind.binary => l10n.agentRunFileKindBinary,
    ProjectFileKind.artifact => l10n.agentRunFileKindArtifact,
  };
}

IconData _projectFileIcon(ProjectFileKind kind) {
  return switch (kind) {
    ProjectFileKind.document => AppIcons.descriptionOutlined,
    ProjectFileKind.image => AppIcons.image,
    ProjectFileKind.data => AppIcons.dataObject,
    ProjectFileKind.binary => AppIcons.insertDriveFile,
    ProjectFileKind.artifact => AppIcons.saveOutlined,
  };
}
