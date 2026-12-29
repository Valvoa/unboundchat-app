// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/scenario_keys.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/capability_tag.dart';
import '../../../connectors/data/google/google_contact_recipient_resolver.dart';
import '../../../connectors/data/sync/connector_metadata_sync_models.dart';
import '../../../chat/presentation/providers/chat_providers.dart';
import '../../../chat/presentation/widgets/bubbles/code_bubble.dart';
import '../../../../shared/widgets/markdown_image.dart';
import '../../../revisions/data/providers/revision_compare_provider.dart';
import '../../../revisions/presentation/widgets/revision_compare_sheet.dart';
import '../../data/providers/agent_artifacts_provider.dart';
import '../../domain/agent_calendar_event_draft.dart';
import '../../domain/agent_email_draft.dart';
import 'agent_file_glyph.dart';

part 'artifact_browser/artifact_draft_editors.dart';
part 'artifact_browser/artifact_editor_components.dart';
part 'artifact_browser/artifact_preview_sheet.dart';

class AgentArtifactBrowserSheet extends ConsumerWidget {
  const AgentArtifactBrowserSheet({super.key, required this.run});

  final AgentRun run;

  static Future<void> show({
    required BuildContext context,
    required AgentRun run,
  }) {
    return showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) =>
          SafeArea(top: false, child: AgentArtifactBrowserSheet(run: run)),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final entries = ref.watch(agentArtifactEntriesProvider(run.id));
    return Semantics(
      key: const ValueKey(ScenarioKeys.agentArtifactBrowserSheet),
      container: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.78,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _Header(onClose: () => Navigator.pop(context)),
            Divider(height: 1, color: context.chroma.borderSubtle),
            Flexible(
              child: entries.when(
                data: (artifacts) => artifacts.isEmpty
                    ? const _EmptyState()
                    : ListView.separated(
                        shrinkWrap: true,
                        padding: const EdgeInsets.symmetric(
                          vertical: AppSpacing.s,
                        ),
                        itemCount: artifacts.length,
                        separatorBuilder: (_, _) => Divider(
                          height: 1,
                          color: context.chroma.borderSubtle,
                        ),
                        itemBuilder: (_, index) => _ArtifactRow(
                          runId: run.id,
                          entry: artifacts[index],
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
                        'agent_artifact_browser_sheet',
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
                      l10n.agentArtifactsLoadFailed,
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
}

class _Header extends StatelessWidget {
  const _Header({required this.onClose});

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
              l10n.agentRunArtifactsSheetTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.screenTitle.copyWith(
                color: context.chroma.textPrimary,
              ),
            ),
          ),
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
  const _EmptyState();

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
            AppIcons.saveOutlined,
            size: 24,
            color: context.chroma.textTertiary,
          ),
          const SizedBox(height: AppSpacing.s),
          Text(
            l10n.agentArtifactsEmptyTitle,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: context.chroma.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}

class _ArtifactRow extends ConsumerWidget {
  const _ArtifactRow({required this.runId, required this.entry});

  final int runId;
  final AgentArtifactEntry entry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final details = entry.isEmailDraft
        ? _emailDraftDetails(l10n, context, entry)
        : entry.isCalendarEventDraft
        ? _calendarEventDraftDetails(l10n, context, entry)
        : [
            _previewKindLabel(l10n, entry.previewKind),
            l10n.agentRunFileSize(_formatBytes(entry.fileSize)),
            l10n.agentArtifactsCreated(
              _formatDateTime(context, entry.createdAt),
            ),
            if (entry.mimeType != null)
              l10n.agentWorkspaceFilesMime(entry.mimeType!),
          ].join(' · ');
    return Semantics(
      container: true,
      label: '${entry.fileName}. $details',
      child: Padding(
        key: ValueKey('${ScenarioKeys.agentArtifactRowPrefix}.${entry.id}'),
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.l,
          vertical: AppSpacing.m,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            AgentFileGlyph(
              fileName: entry.fileName,
              label: entry.isEmailDraft
                  ? 'MAIL'
                  : entry.isCalendarEventDraft
                  ? 'ICS'
                  : null,
            ),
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
                  if (entry.isGenerated &&
                      !entry.isEmailDraft &&
                      !entry.isCalendarEventDraft) ...[
                    const SizedBox(height: 5),
                    _InfoPill(label: l10n.agentArtifactsGenerated),
                  ] else if (entry.isEmailDraft ||
                      entry.isCalendarEventDraft) ...[
                    const SizedBox(height: 5),
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: CapabilityTag(
                        label: l10n.agentEmailDraftLocalBadge,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: AppSpacing.s),
            Semantics(
              button: true,
              label: l10n.agentArtifactsOpenSemantic(entry.fileName),
              child: IconButton(
                key: ValueKey(
                  '${ScenarioKeys.agentArtifactOpenPrefix}.${entry.id}',
                ),
                tooltip: l10n.agentRunOpenArtifact,
                onPressed: () => _showPreview(context, ref),
                icon: Icon(
                  entry.canPreview
                      ? AppIcons.visibilityOutlined
                      : AppIcons.infoOutline,
                  size: 18,
                  color: context.chroma.accentInk,
                ),
              ),
            ),
            Semantics(
              button: true,
              label: l10n.revisionCompareOpenSemantic(entry.fileName),
              child: IconButton(
                key: ValueKey(
                  '${ScenarioKeys.agentArtifactComparePrefix}.${entry.id}',
                ),
                tooltip: l10n.revisionCompareTitle,
                onPressed: () => _showCompare(context),
                icon: Icon(
                  AppIcons.history,
                  size: 18,
                  color: context.chroma.accentInk,
                ),
              ),
            ),
            Semantics(
              button: true,
              label: l10n.agentArtifactsExportSemantic(entry.fileName),
              child: Builder(
                builder: (exportContext) => IconButton(
                  key: ValueKey(
                    '${ScenarioKeys.agentArtifactExportPrefix}.${entry.id}',
                  ),
                  tooltip: l10n.export,
                  onPressed: () => _export(exportContext, ref),
                  icon: Icon(
                    AppIcons.downloadOutlined,
                    size: 18,
                    color: context.chroma.accentInk,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showPreview(BuildContext context, WidgetRef ref) async {
    if (entry.isEmailDraft) {
      await _showEmailDraftEditor(context, ref);
      return;
    }
    if (entry.isCalendarEventDraft) {
      await _showCalendarEventDraftEditor(context, ref);
      return;
    }
    final preview = await ref
        .read(agentArtifactsControllerProvider)
        .preview(runId: runId, fileId: entry.id);
    if (!context.mounted || preview == null) return;
    await showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => SafeArea(
        top: false,
        child: _ArtifactPreviewSheet(runId: runId, preview: preview),
      ),
    );
  }

  Future<void> _showCompare(BuildContext context) {
    return RevisionCompareSheet.show(
      context: context,
      target: RevisionCompareTarget.agentArtifact(
        runId: runId,
        fileId: entry.id,
        displayName: entry.fileName,
      ),
    );
  }

  Future<void> _showEmailDraftEditor(
    BuildContext context,
    WidgetRef ref,
  ) async {
    final draft = await ref
        .read(agentArtifactsControllerProvider)
        .emailDraft(runId: runId, fileId: entry.id);
    if (!context.mounted) return;
    await showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => SafeArea(
        top: false,
        child: _EmailDraftEditorSheet(
          runId: runId,
          entry: entry,
          initialDraft: draft,
        ),
      ),
    );
  }

  Future<void> _showCalendarEventDraftEditor(
    BuildContext context,
    WidgetRef ref,
  ) async {
    final draft = await ref
        .read(agentArtifactsControllerProvider)
        .calendarEventDraft(runId: runId, fileId: entry.id);
    if (!context.mounted) return;
    await showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => SafeArea(
        top: false,
        child: _CalendarEventDraftEditorSheet(
          runId: runId,
          entry: entry,
          initialDraft: draft,
        ),
      ),
    );
  }

  Future<void> _export(BuildContext context, WidgetRef ref) async {
    await _confirmAndExportArtifact(
      context: context,
      ref: ref,
      runId: runId,
      entry: entry,
    );
  }
}
