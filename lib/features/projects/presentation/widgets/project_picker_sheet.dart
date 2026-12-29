// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../chat/presentation/widgets/conversation_icon.dart';
import '../../data/repositories/project_repository.dart';
import '../providers/project_providers.dart';
import 'runtime_project_dialogs.dart';
import 'project_editor_dialog.dart';

class ProjectPickerSheet extends ConsumerStatefulWidget {
  const ProjectPickerSheet({
    super.key,
    required this.selectedProjectId,
    this.conversationTitle,
    required this.onSelected,
  });

  final int? selectedProjectId;
  final String? conversationTitle;
  final Future<void> Function(Project? project) onSelected;

  @override
  ConsumerState<ProjectPickerSheet> createState() => _ProjectPickerSheetState();

  static Future<void> show({
    required BuildContext context,
    required int? selectedProjectId,
    String? conversationTitle,
    required Future<void> Function(Project? project) onSelected,
  }) {
    return showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => SafeArea(
        top: false,
        child: ProjectPickerSheet(
          selectedProjectId: selectedProjectId,
          conversationTitle: conversationTitle,
          onSelected: onSelected,
        ),
      ),
    );
  }
}

class _ProjectPickerSheetState extends ConsumerState<ProjectPickerSheet> {
  bool _selecting = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final projectsAsync = ref.watch(projectsProvider);
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.78,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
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
                    children: [
                      Text(
                        widget.selectedProjectId == null
                            ? l10n.attachProject
                            : l10n.changeProject,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.sheetTitle.copyWith(
                          color: context.chroma.textPrimary,
                        ),
                      ),
                      if (widget.conversationTitle case final title?)
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppTypography.supporting.copyWith(
                            color: context.chroma.textTertiary,
                          ),
                        ),
                    ],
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
            child: projectsAsync.when(
              data: (projects) => ListView(
                shrinkWrap: true,
                // Bottom system-nav inset: modal sheets only apply the
                // top/side safe areas, so the list must clear the
                // edge-to-edge navigation bar itself.
                padding: EdgeInsetsDirectional.fromSTEB(
                  AppSpacing.l,
                  AppSpacing.s,
                  AppSpacing.l,
                  AppSpacing.s + MediaQuery.paddingOf(context).bottom,
                ),
                children: [
                  Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(AppRadius.m),
                      border: Border.all(color: context.chroma.borderSubtle),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Column(
                      children: [
                        if (widget.selectedProjectId != null)
                          _ProjectPickerActionRow(
                            icon: AppIcons.linkOff,
                            label: l10n.detachProject,
                            onTap: _selecting
                                ? null
                                : () => _selectProject(context, null),
                          ),
                        if (widget.selectedProjectId != null)
                          Divider(
                            height: 1,
                            color: context.chroma.borderSubtle,
                          ),
                        _ProjectPickerActionRow(
                          icon: AppIcons.add,
                          label: l10n.createProject,
                          onTap: _selecting
                              ? null
                              : () => _createProject(context, ref),
                        ),
                        if (projects.isNotEmpty)
                          Divider(
                            height: 1,
                            color: context.chroma.borderSubtle,
                          ),
                        if (projects.isEmpty)
                          Padding(
                            padding: const EdgeInsets.all(AppSpacing.l),
                            child: Text(
                              l10n.noProjects,
                              textAlign: TextAlign.center,
                              style: AppTypography.supporting.copyWith(
                                color: context.chroma.textTertiary,
                              ),
                            ),
                          ),
                        for (
                          var index = 0;
                          index < projects.length;
                          index++
                        ) ...[
                          if (index > 0)
                            Divider(
                              height: 1,
                              color: context.chroma.borderSubtle,
                            ),
                          _ProjectPickerRow(
                            project: projects[index],
                            selected:
                                projects[index].id == widget.selectedProjectId,
                            onTap: _selecting
                                ? null
                                : () =>
                                      _selectProject(context, projects[index]),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
              loading: () => const Padding(
                padding: EdgeInsets.all(AppSpacing.l),
                child: Center(child: CircularProgressIndicator()),
              ),
              error: (error, _) {
                AppLogger.instance.event(
                  LogEvents.uiSectionUnavailable,
                  fields: {
                    'entityKind': LogValue.token('project_picker_sheet'),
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
    );
  }

  Future<void> _selectProject(BuildContext context, Project? project) async {
    if (_selecting) return;

    final selected = await runGuardedAction<bool>(
      context,
      event: LogEvents.chatConversationProjectUpdateFailed,
      within: InteractionBudgets.storage,
      setBusy: (busy) => setState(() => _selecting = busy),
      failureMessage: (l10n) => l10n.unknownError,
      action: () async {
        await widget.onSelected(project);
        return true;
      },
    );
    if (selected == true && context.mounted) {
      Navigator.pop(context);
    }
  }

  Future<void> _createProject(BuildContext context, WidgetRef ref) async {
    Project? created;
    final result = await showProjectEditor(
      context,
      onSubmit: (editorContext, values) async {
        created = await runProjectAction(
          editorContext,
          'create',
          () => ref
              .read(projectRepositoryProvider)
              .createProject(name: values['name'] ?? '', icon: values['icon']),
        );
        return created != null;
      },
    );
    final project = created;
    if (result == null || project == null || !context.mounted) return;
    await _selectProject(context, project);
  }
}

class _ProjectPickerRow extends StatelessWidget {
  const _ProjectPickerRow({
    required this.project,
    required this.selected,
    required this.onTap,
  });

  final Project project;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      onTap: onTap,
      leading: Container(
        width: 36,
        height: 36,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: context.chroma.surfaceRaised,
          borderRadius: BorderRadius.circular(AppRadius.s),
          border: Border.all(color: context.chroma.borderSubtle),
        ),
        child: folderIconWidget(
          project.icon,
          size: 20,
          color: selected
              ? context.chroma.accentInk
              : context.chroma.textSecondary,
        ),
      ),
      title: Text(
        project.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: AppTypography.rowTitle.copyWith(
          color: context.chroma.textPrimary,
        ),
      ),
      trailing: selected
          ? Icon(AppIcons.check, size: 18, color: context.chroma.accentInk)
          : null,
    );
  }
}

class _ProjectPickerActionRow extends StatelessWidget {
  const _ProjectPickerActionRow({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      onTap: onTap,
      leading: Container(
        width: 36,
        height: 36,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: context.chroma.surfaceRaised,
          borderRadius: BorderRadius.circular(AppRadius.s),
          border: Border.all(color: context.chroma.borderSubtle),
        ),
        child: Icon(icon, size: 20, color: context.chroma.accent),
      ),
      title: Text(
        label,
        style: AppTypography.rowTitle.copyWith(
          color: context.chroma.textPrimary,
        ),
      ),
    );
  }
}
