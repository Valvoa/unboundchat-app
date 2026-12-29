// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/utils/markdown_normalizer.dart';
import '../../../../core/utils/utf16_sanitizer.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/markdown_image.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../chat/presentation/widgets/bubbles/code_bubble.dart';
import '../../../chat/presentation/widgets/bubbles/markdown_block_builders.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../../settings/presentation/widgets/settings_card.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../../../workspace/presentation/widgets/workspace_entry_row.dart'
    show WorkspaceFileGlyph;
import '../../data/providers/agent_artifacts_provider.dart';
import '../../data/providers/runtime_hub_providers.dart';
import '../../data/repositories/agent_skill_store_repository.dart';
import '../../domain/skills/skill_batch_planner.dart';
import '../../domain/skills/skill_model.dart';
import '../widgets/runtime_v2/runtime_learning_receipts.dart'
    show RuntimeDiffView, RuntimeLearningChange;
import 'runtime_hub_keys.dart';
import 'runtime_hub_skill_labels.dart';
import 'runtime_hub_skills_tab.dart';
import 'runtime_hub_widgets.dart';

/// One skill: its SKILL.md, support files, version history with diffs and
/// rollback, and Pin, Adopt, Export and Archive/Restore.
class RuntimeHubSkillDetailScreen extends ConsumerWidget {
  /// Creates the page for the skill called [name].
  const RuntimeHubSkillDetailScreen({super.key, required this.name});

  /// The skill name.
  final String name;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final skills = ref.watch(runtimeHubSkillsProvider);
    return SettingsScaffold(
      key: const ValueKey(RuntimeHubKeys.skillDetail),
      title: name,
      child: skills.view(
        data: (all) {
          final skill = all.where((skill) => skill.name == name).firstOrNull;
          if (skill == null) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.xl),
                child: Text(
                  AppLocalizations.of(context)!.runtimeHubSkillGone,
                  textAlign: TextAlign.center,
                  style: AppTypography.note.copyWith(
                    fontSize: 13,
                    color: context.chroma.textTertiary,
                  ),
                ),
              ),
            );
          }
          return _SkillBody(skill: skill);
        },
        loading: () => const Center(child: CircularProgressIndicator()),
        event: LogEvents.agentRuntimeHubLoadDegraded,
        fields: {'section': LogValue.token('skill_detail')},
        style: AsyncErrorStyle.panel,
        onRetry: () => ref.invalidate(runtimeHubSkillsProvider),
      ),
    );
  }
}

class _SkillBody extends ConsumerWidget {
  const _SkillBody({required this.skill});

  final SkillPackage skill;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    final versions = ref.watch(runtimeHubSkillVersionsProvider(skill.name));
    final current = versions.value?.firstOrNull;
    final files = skill.files.keys.toList()..sort();
    final meta = [
      runtimeHubCategoryLabel(l10n, skill.category),
      if (current != null) l10n.runtimeHubSkillVersion(current.versionNumber),
      if (skill.updatedAt != null)
        l10n.runtimeHubSkillUpdated(runtimeHubDate(context, skill.updatedAt!)),
      l10n.runtimeHubSkillUses(skill.useCount),
    ].join(' · ');
    return ListView(
      padding: EdgeInsets.only(
        bottom: AppSpacing.xl + MediaQuery.paddingOf(context).bottom,
      ),
      children: [
        RuntimeHubCard(
          margin: const EdgeInsets.fromLTRB(
            AppSpacing.l,
            AppSpacing.l,
            AppSpacing.l,
            0,
          ),
          padding: const EdgeInsets.all(14),
          color: c.surface,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: c.surfaceRaised,
                      borderRadius: BorderRadius.circular(AppRadius.tile),
                      border: Border.all(color: c.borderSubtle),
                    ),
                    alignment: Alignment.center,
                    child: Icon(
                      runtimeHubProvenanceIcon(skill.provenance),
                      size: 18,
                      color: c.accentInk,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.m),
                  Expanded(
                    child: Wrap(
                      spacing: 6,
                      runSpacing: AppSpacing.xs,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        RuntimeHubSkillTags(skill: skill),
                        if (skill.pinned)
                          RuntimeHubTag(
                            label: l10n.runtimeHubTagPinned,
                            tone: RuntimeHubTagTone.accent,
                          ),
                      ],
                    ),
                  ),
                ],
              ),
              if (skill.description.isNotEmpty) ...[
                const SizedBox(height: AppSpacing.m),
                Text(
                  skill.description,
                  style: AppTypography.note.copyWith(
                    fontSize: 13.5,
                    color: c.textSecondary,
                  ),
                ),
              ],
              const SizedBox(height: AppSpacing.s),
              Text(
                meta,
                style: AppTypography.metaMono.copyWith(color: c.textTertiary),
              ),
              const SizedBox(height: AppSpacing.m),
              _Actions(skill: skill, versions: versions.value ?? const []),
            ],
          ),
        ),
        if (_explanation(l10n, skill) case final text?)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.l,
              AppSpacing.m,
              AppSpacing.l,
              0,
            ),
            child: AppCallout(
              tone: skill.state == SkillState.stale
                  ? CalloutTone.warning
                  : CalloutTone.info,
              icon: skill.state == SkillState.stale
                  ? AppIcons.hourglass
                  : AppIcons.infoOutline,
              message: text,
            ),
          ),
        RuntimeHubSectionHeader(label: l10n.runtimeHubSkillInstructions),
        RuntimeHubCard(
          margin: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
          padding: const EdgeInsets.all(AppSpacing.l),
          color: c.surface,
          // Rendered like an assistant reply: Open Rail body type, inline
          // code chips and accent list markers.
          child: SelectionArea(
            child: GptMarkdown(
              normalizeMarkdownForRendering(
                Utf16Sanitizer.prepareForTextLayout(skill.body),
              ),
              style: AppTypography.chatBody.copyWith(color: c.textPrimary),
              imageBuilder: buildMarkdownImage,
              highlightBuilder: MarkdownBlockBuilders.inlineCode,
              unOrderedListBuilder: MarkdownBlockBuilders.unordered,
              orderedListBuilder: MarkdownBlockBuilders.ordered,
              codeBuilder: (_, language, code, closed) =>
                  CodeBubble(language: language, code: code),
            ),
          ),
        ),
        if (files.isNotEmpty) ...[
          RuntimeHubSectionHeader(
            label: l10n.runtimeHubSkillFiles(files.length),
          ),
          _Group(
            children: [
              for (final path in files)
                _FileRow(path: path, file: skill.files[path]!),
            ],
          ),
        ],
        RuntimeHubSectionHeader(label: l10n.runtimeHubSkillHistory),
        versions.view(
          data: (list) => list.isEmpty
              ? RuntimeHubNote(l10n.runtimeHubSkillNoHistory)
              : _Group(
                  children: [
                    for (var i = 0; i < list.length; i++)
                      _VersionRow(
                        skill: skill,
                        info: list[i],
                        previous: i + 1 < list.length ? list[i + 1] : null,
                        current: i == 0,
                      ),
                  ],
                ),
          loading: () => const Padding(
            padding: EdgeInsets.all(AppSpacing.l),
            child: Center(child: CircularProgressIndicator()),
          ),
          event: LogEvents.agentRuntimeHubLoadDegraded,
          fields: {'section': LogValue.token('skill_history')},
          onRetry: () =>
              ref.invalidate(runtimeHubSkillVersionsProvider(skill.name)),
        ),
      ],
    );
  }

  String? _explanation(AppLocalizations l10n, SkillPackage skill) {
    if (skill.state == SkillState.archived) {
      return l10n.runtimeHubSkillArchivedExplain;
    }
    if (skill.state == SkillState.stale) {
      return l10n.runtimeHubSkillStaleExplain;
    }
    return switch (skill.provenance) {
      SkillProvenance.agent => l10n.runtimeHubSkillLearnedExplain,
      SkillProvenance.imported => l10n.runtimeHubSkillImportedExplain,
      _ => null,
    };
  }
}

class _Group extends StatelessWidget {
  const _Group({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => SettingsCard(children: children);
}

class _Actions extends ConsumerStatefulWidget {
  const _Actions({required this.skill, required this.versions});

  final SkillPackage skill;
  final List<SkillVersionInfo> versions;

  @override
  ConsumerState<_Actions> createState() => _ActionsState();
}

class _ActionsState extends ConsumerState<_Actions> {
  bool _busy = false;

  SkillPackage get skill => widget.skill;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final archived = skill.state == SkillState.archived;
    final canUndo = widget.versions.length > 1;
    return Wrap(
      spacing: AppSpacing.s,
      runSpacing: 0,
      children: [
        PillChip(
          key: const ValueKey(RuntimeHubKeys.skillPin),
          icon: skill.pinned ? AppIcons.pushPinOff : AppIcons.pushPin,
          label: skill.pinned
              ? l10n.runtimeHubSkillUnpin
              : l10n.runtimeHubSkillPin,
          on: skill.pinned,
          onTap: _busy ? null : _togglePin,
        ),
        if (skill.provenance != SkillProvenance.user)
          PillChip(
            key: const ValueKey(RuntimeHubKeys.skillAdopt),
            icon: AppIcons.personOutline,
            label: l10n.runtimeHubSkillAdopt,
            onTap: _busy ? null : _adopt,
          ),
        PillChip(
          key: const ValueKey(RuntimeHubKeys.skillExport),
          icon: AppIcons.shareOutlined,
          label: l10n.export,
          onTap: _busy ? null : _export,
        ),
        if (canUndo)
          PillChip(
            key: const ValueKey(RuntimeHubKeys.skillUndo),
            icon: AppIcons.rotateCcw,
            label: l10n.runtimeHubSkillUndoLast,
            onTap: _busy ? null : _undoLast,
          ),
        PillChip(
          key: const ValueKey(RuntimeHubKeys.skillArchive),
          icon: archived ? AppIcons.restore : AppIcons.fileArchive,
          label: archived ? l10n.restore : l10n.runtimeHubSkillArchive,
          onTap: _busy ? null : (archived ? _restore : _archive),
        ),
      ],
    );
  }

  Future<bool> _guard(String action, Future<void> Function() run) async {
    final ok = await runGuardedAction<bool>(
      context,
      event: LogEvents.agentRuntimeHubSkillActionFailed,
      fields: {'action': LogValue.token(action)},
      setBusy: (busy) => setState(() => _busy = busy),
      failureMessage: (l10n) => l10n.runtimeHubActionFailed,
      action: () async {
        await run();
        return true;
      },
    );
    return ok == true && mounted;
  }

  Future<SkillRepository> get _repo =>
      ref.read(runtimeHubSkillRepositoryProvider.future);

  Future<void> _togglePin() async {
    final l10n = AppLocalizations.of(context)!;
    final next = !skill.pinned;
    if (await _guard(
      'pin',
      () async => (await _repo).setPinned(skill.name, next),
    )) {
      if (!mounted) return;
      AppFeedback.success(
        context,
        next ? l10n.runtimeHubSkillPinned : l10n.runtimeHubSkillUnpinned,
      );
    }
  }

  Future<void> _adopt() async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showRuntimeHubConfirm(
      context,
      title: l10n.runtimeHubSkillAdoptTitle(skill.name),
      body: switch (skill.provenance) {
        SkillProvenance.bundled => l10n.runtimeHubSkillAdoptBundledBody,
        _ => l10n.runtimeHubSkillAdoptBody,
      },
      confirm: l10n.runtimeHubSkillAdopt,
    );
    if (!confirmed || !mounted) return;
    if (await _guard('adopt', () async => (await _repo).adopt(skill.name))) {
      if (!mounted) return;
      AppFeedback.success(context, l10n.runtimeHubSkillAdopted);
    }
  }

  Future<void> _archive() async {
    final l10n = AppLocalizations.of(context)!;
    final name = skill.name;
    final previous = skill.state;
    final repo = await _repo;
    if (!mounted) return;
    if (await _guard(
      'archive',
      () => repo.setState(name, SkillState.archived),
    )) {
      if (!mounted) return;
      AppFeedback.show(
        context,
        message: l10n.runtimeHubSkillArchived,
        level: FeedbackLevel.info,
        actionLabel: l10n.runtimeActivityUndo,
        onAction: () =>
            runtimeHubUndo('archive', () => repo.setState(name, previous)),
      );
    }
  }

  Future<void> _restore() async {
    final l10n = AppLocalizations.of(context)!;
    if (await _guard(
      'restore',
      () async => (await _repo).setState(skill.name, SkillState.active),
    )) {
      if (!mounted) return;
      AppFeedback.success(context, l10n.runtimeHubSkillRestored);
    }
  }

  Future<void> _undoLast() async {
    final l10n = AppLocalizations.of(context)!;
    final target = widget.versions[1].versionNumber;
    final confirmed = await showRuntimeHubConfirm(
      context,
      title: l10n.runtimeHubSkillUndoTitle,
      body: l10n.runtimeHubSkillRollbackBody(target),
      confirm: l10n.runtimeHubSkillUndoLast,
    );
    if (!confirmed || !mounted) return;
    await runtimeHubRollback(context, ref, skill.name, target);
  }

  Future<void> _export() async {
    final l10n = AppLocalizations.of(context)!;
    final transfer = ref.read(runtimeHubSkillTransferProvider);
    final port = ref.read(agentArtifactTransferPortProvider);
    AgentArtifactTransferStatus? status;
    await _guard('export', () async {
      final result = await port.saveOrShare(
        bytes: transfer.exportZip(skill),
        fileName: '${skill.name}.zip',
        mimeType: 'application/zip',
        dialogTitle: l10n.export,
      );
      status = result.status;
      if (result.status == AgentArtifactTransferStatus.failed) {
        throw StateError('skill_export_failed');
      }
    });
    if (!mounted) return;
    if (status == AgentArtifactTransferStatus.completed) {
      AppFeedback.success(context, l10n.runtimeHubSkillExported);
    }
  }
}

/// Saves [versionNumber] of [name] as a new version and offers Undo.
Future<void> runtimeHubRollback(
  BuildContext context,
  WidgetRef ref,
  String name,
  int versionNumber,
) async {
  final repo = await ref.read(runtimeHubSkillRepositoryProvider.future);
  if (!context.mounted) return;
  final before = (await repo.versions(name)).firstOrNull?.versionNumber;
  if (!context.mounted) return;
  final ok = await runGuardedAction<bool>(
    context,
    event: LogEvents.agentRuntimeHubSkillActionFailed,
    fields: {'action': LogValue.token('rollback')},
    failureMessage: (l10n) => l10n.runtimeHubActionFailed,
    action: () async {
      await repo.rollback(name, versionNumber, actor: SkillActor.user);
      return true;
    },
  );
  if (ok != true || !context.mounted) return;
  final l10n = AppLocalizations.of(context)!;
  AppFeedback.show(
    context,
    message: l10n.runtimeHubSkillRolledBack(versionNumber),
    level: FeedbackLevel.success,
    actionLabel: before == null ? null : l10n.runtimeActivityUndo,
    onAction: before == null
        ? null
        : () => runtimeHubUndo(
            'rollback',
            () => repo.rollback(name, before, actor: SkillActor.user),
          ),
  );
}

/// A two-button confirmation dialog.
Future<bool> showRuntimeHubConfirm(
  BuildContext context, {
  required String title,
  required String body,
  required String confirm,
  bool destructive = false,
}) async {
  final l10n = AppLocalizations.of(context)!;
  final result = await showAppDialog<bool>(
    context: context,
    builder: (dialogContext) => AppDialog(
      title: title,
      body: Text(
        body,
        style: AppTypography.note.copyWith(
          fontSize: 14,
          color: dialogContext.chroma.textSecondary,
        ),
      ),
      actions: [
        AppDialogButton(
          label: l10n.cancel,
          variant: AppDialogButtonVariant.ghost,
          onPressed: () => Navigator.of(dialogContext).pop(false),
        ),
        AppDialogButton(
          label: confirm,
          variant: destructive
              ? AppDialogButtonVariant.destructive
              : AppDialogButtonVariant.primary,
          onPressed: () => Navigator.of(dialogContext).pop(true),
        ),
      ],
    ),
  );
  return result == true;
}

class _FileRow extends StatelessWidget {
  const _FileRow({required this.path, required this.file});

  final String path;
  final SkillFile file;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    final size = utf8.encode(file.content).length;
    return Interactive(
      key: ValueKey(RuntimeHubKeys.skillFile(path)),
      style: InteractiveStyle.settingsRow,
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.l,
        10,
        AppSpacing.l,
        10,
      ),
      semanticLabel: path,
      onTap: () => _showFile(context),
      child: ExcludeSemantics(
        child: Row(
          children: [
            WorkspaceFileGlyph(name: path),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    path,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.metaMono.copyWith(
                      fontSize: 12.5,
                      color: c.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    l10n.runtimeHubSkillFileSize(
                      runtimeHubNumber(context, size),
                    ),
                    style: AppTypography.note.copyWith(
                      fontSize: 11.5,
                      color: c.textTertiary,
                    ),
                  ),
                ],
              ),
            ),
            Icon(AppIcons.chevronRight, size: 14, color: c.textDisabled),
          ],
        ),
      ),
    );
  }

  Future<void> _showFile(BuildContext context) {
    return showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheetContext) => _SheetFrame(
        title: path,
        child: SelectionArea(
          child: Text(
            file.content,
            style: AppTypography.codeMono.copyWith(
              color: sheetContext.chroma.textPrimary,
            ),
          ),
        ),
      ),
    );
  }
}

class _VersionRow extends ConsumerWidget {
  const _VersionRow({
    required this.skill,
    required this.info,
    required this.previous,
    required this.current,
  });

  final SkillPackage skill;
  final SkillVersionInfo info;
  final SkillVersionInfo? previous;
  final bool current;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    final source = runtimeHubVersionSource(l10n, info.actor, info.reason);
    final date = runtimeHubDate(context, info.createdAt);
    final title = l10n.runtimeHubSkillVersion(info.versionNumber);
    return Interactive(
      key: ValueKey(RuntimeHubKeys.skillVersion(info.versionNumber)),
      style: InteractiveStyle.settingsRow,
      semanticLabel: [
        title,
        if (current) l10n.runtimeHubTagCurrent,
        source,
        date,
      ].join(', '),
      onTap: () => _open(context, ref),
      child: ExcludeSemantics(
        child: Row(
          children: [
            SizedBox(
              width: 20,
              child: Center(
                child: Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    color: current ? c.accent : c.textDisabled,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.s),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        title,
                        style: AppTypography.rowTitle.copyWith(
                          fontSize: 13.5,
                          color: c.textPrimary,
                        ),
                      ),
                      if (current)
                        RuntimeHubTag(
                          label: l10n.runtimeHubTagCurrent,
                          tone: RuntimeHubTagTone.accent,
                        ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '$source · $date',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.note.copyWith(color: c.textTertiary),
                  ),
                ],
              ),
            ),
            Icon(AppIcons.chevronRight, size: 14, color: c.textDisabled),
          ],
        ),
      ),
    );
  }

  Future<void> _open(BuildContext context, WidgetRef ref) async {
    final restore = await showAppSheet<int>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _VersionSheet(
        name: skill.name,
        info: info,
        previous: previous,
        current: current,
      ),
    );
    if (restore == null || !context.mounted) return;
    await runtimeHubRollback(context, ref, skill.name, restore);
  }
}

class _VersionSheet extends ConsumerWidget {
  const _VersionSheet({
    required this.name,
    required this.info,
    required this.previous,
    required this.current,
  });

  final String name;
  final SkillVersionInfo info;
  final SkillVersionInfo? previous;
  final bool current;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final after = ref.watch(
      runtimeHubSkillVersionProvider((name, info.versionNumber)),
    );
    final prior = previous;
    final before = prior == null
        ? const AsyncData<SkillPackage?>(null)
        : ref.watch(
            runtimeHubSkillVersionProvider((name, prior.versionNumber)),
          );
    final body = switch ((before, after)) {
      (AsyncData(value: final b), AsyncData(value: final a)) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            prior == null
                ? l10n.runtimeHubSkillFirstVersion
                : l10n.runtimeHubSkillChangesSince(prior.versionNumber),
            style: AppTypography.note.copyWith(
              color: context.chroma.textTertiary,
            ),
          ),
          const SizedBox(height: AppSpacing.s),
          for (final change in runtimeHubSkillChanges(b, a)) ...[
            RuntimeDiffView(change: change),
            const SizedBox(height: AppSpacing.s),
          ],
          if (runtimeHubSkillChanges(b, a).isEmpty)
            Text(
              l10n.runtimeHubSkillNoTextChanges,
              style: AppTypography.note.copyWith(
                color: context.chroma.textTertiary,
              ),
            ),
        ],
      ),
      (AsyncError(), _) || (_, AsyncError()) => Text(
        l10n.runtimeHubSkillVersionUnavailable,
        style: AppTypography.note.copyWith(color: context.chroma.danger),
      ),
      _ => const Padding(
        padding: EdgeInsets.all(AppSpacing.l),
        child: Center(child: CircularProgressIndicator()),
      ),
    };
    return _SheetFrame(
      title: l10n.runtimeHubSkillVersion(info.versionNumber),
      subtitle:
          '${runtimeHubVersionSource(l10n, info.actor, info.reason)} · '
          '${runtimeHubDate(context, info.createdAt)}',
      actions: current
          ? const []
          : [
              RuntimeHubButton(
                key: const ValueKey(RuntimeHubKeys.skillVersionRestore),
                label: l10n.runtimeHubSkillRestoreVersion,
                icon: AppIcons.rotateCcw,
                onPressed: () => Navigator.of(context).pop(info.versionNumber),
              ),
            ],
      child: body,
    );
  }
}

/// The text differences between two saved versions of one skill: SKILL.md
/// first, then every support file that was added, changed or removed.
List<RuntimeLearningChange> runtimeHubSkillChanges(
  SkillPackage? before,
  SkillPackage? after,
) {
  final changes = <RuntimeLearningChange>[];
  final beforeMd = before?.toSkillMd();
  final afterMd = after?.toSkillMd();
  if (beforeMd != afterMd) {
    changes.add(
      RuntimeLearningChange(
        title: 'SKILL.md',
        before: beforeMd,
        after: afterMd,
      ),
    );
  }
  final paths = {...?before?.files.keys, ...?after?.files.keys}.toList()
    ..sort();
  for (final path in paths) {
    final a = before?.files[path]?.content;
    final b = after?.files[path]?.content;
    if (a == b) continue;
    changes.add(RuntimeLearningChange(title: path, before: a, after: b));
  }
  return changes;
}

class _SheetFrame extends StatelessWidget {
  const _SheetFrame({
    required this.title,
    required this.child,
    this.subtitle,
    this.actions = const [],
  });

  final String title;
  final String? subtitle;
  final Widget child;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.85,
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.l,
          AppSpacing.m,
          AppSpacing.l,
          AppSpacing.l,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              header: true,
              child: Text(
                title,
                style: AppTypography.sheetTitle.copyWith(color: c.textPrimary),
              ),
            ),
            if (subtitle != null) ...[
              const SizedBox(height: AppSpacing.xs),
              Text(
                subtitle!,
                style: AppTypography.note.copyWith(color: c.textTertiary),
              ),
            ],
            const SizedBox(height: AppSpacing.m),
            Flexible(child: SingleChildScrollView(child: child)),
            const SizedBox(height: AppSpacing.m),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: AppSpacing.s,
              runSpacing: AppSpacing.s,
              children: [
                RuntimeHubButton(
                  label: l10n.close,
                  ghost: true,
                  onPressed: () => Navigator.of(context).pop(),
                ),
                ...actions,
              ],
            ),
          ],
        ),
      ),
    );
  }
}
