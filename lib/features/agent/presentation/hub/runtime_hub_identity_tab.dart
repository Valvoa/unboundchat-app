// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_config.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../../shared/widgets/open_rail/open_corner.dart';
import '../../../chat/domain/ai_safety_policy.dart';
import '../../../chat/presentation/providers/ai_safety_policy_provider.dart';
import '../../../chat/presentation/widgets/conversation_icon.dart';
import '../../../models/data/repositories/model_repository.dart';
import '../../../settings/presentation/providers/system_prompt_provider.dart';
import '../../../settings/presentation/screens/system_prompts_screen_body.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../../settings/presentation/widgets/system_prompt_editor_dialog.dart';
import '../../data/providers/runtime_hub_providers.dart';
import '../settings/runtime_soul_editor_screen.dart';
import '../settings/runtime_soul_store.dart';
import 'runtime_hub_keys.dart';
import 'runtime_hub_widgets.dart';

/// Identity & Personalities: the agent's SOUL and the optional tone overlays
/// (refinement §1 "Split the Hermes way").
class RuntimeHubIdentityTab extends ConsumerWidget {
  /// Creates the tab. [onOpenSkills] switches the hub to the Skills tab.
  const RuntimeHubIdentityTab({super.key, required this.onOpenSkills});

  /// Opens the Skills tab.
  final VoidCallback onOpenSkills;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final prompts = ref.watch(systemPromptsProvider);
    final retired = ref.watch(runtimeHubRetiredPersonaCountProvider);
    return ListView(
      padding: const EdgeInsets.only(bottom: AppSpacing.xl),
      children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.m,
            AppSpacing.m,
            AppSpacing.m,
            0,
          ),
          child: _IdentityCard(),
        ),
        if (ref.watch(includeAiSafetyPolicyProvider))
          const _SafetyInstructionCard(),
        RuntimeHubSectionHeader(
          label: l10n.runtimeSettingsPersonalitiesTitle,
          trailing: const _NewPersonalityButton(),
        ),
        RuntimeHubNote(l10n.runtimeHubPersonalitiesNote),
        prompts.view(
          data: (list) => _PersonalityGrid(prompts: list, host: context),
          loading: () => const Padding(
            padding: EdgeInsets.all(AppSpacing.xl),
            child: Center(child: CircularProgressIndicator()),
          ),
          event: LogEvents.settingsSystemPromptListLoadFailed,
          onRetry: () => ref.invalidate(systemPromptsProvider),
        ),
        if ((retired.value ?? 0) > 0) _RetiredNote(onOpenSkills: onOpenSkills),
      ],
    );
  }
}

class _IdentityCard extends ConsumerWidget {
  const _IdentityCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    final soul = ref.watch(runtimeSoulDocumentProvider);
    final custom = soul.value?.isCustom ?? false;
    final summary = soul.when(
      data: (document) => document.isCustom
          ? runtimeHubSoulSummary(document.text)
          : l10n.runtimeHubIdentityBuiltInBody,
      loading: () => l10n.loading,
      error: (error, _) {
        AppLogger.instance.event(
          LogEvents.uiSectionUnavailable,
          fields: {
            'entityKind': LogValue.token('runtime_hub_identity_tab'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: error,
        );
        return l10n.runtimeSettingsIdentityLoadFailed;
      },
    );
    return Semantics(
      key: const ValueKey(RuntimeHubKeys.identityCard),
      container: true,
      child: OpenCornerBox(
        radius: AppRadius.m,
        background: c.surfaceRaised,
        padding: const EdgeInsetsDirectional.fromSTEB(14, 14, 14, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: c.accentContainer,
                    borderRadius: BorderRadius.circular(AppRadius.tile),
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    AppIcons.fingerprint,
                    size: 18,
                    color: c.accentInk,
                  ),
                ),
                const SizedBox(width: AppSpacing.m),
                Expanded(
                  child: Wrap(
                    spacing: AppSpacing.s,
                    runSpacing: AppSpacing.xs,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        l10n.runtimeSettingsIdentityTitle,
                        style: AppTypography.rowTitle.copyWith(
                          color: c.textPrimary,
                        ),
                      ),
                      if (soul.hasValue)
                        RuntimeHubTag(
                          label: custom
                              ? l10n.runtimeHubTagCustom
                              : l10n.runtimeHubTagBuiltIn,
                          tone: custom
                              ? RuntimeHubTagTone.accent
                              : RuntimeHubTagTone.neutral,
                        ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.m),
            Text(
              summary,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.note.copyWith(
                fontSize: 13.5,
                color: c.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              l10n.runtimeHubIdentityFootnote,
              style: AppTypography.note.copyWith(color: c.textTertiary),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                PillChip(
                  key: const ValueKey(RuntimeHubKeys.identityEdit),
                  icon: AppIcons.editOutlined,
                  label: l10n.edit,
                  onTap: () async {
                    await Navigator.of(context).push(
                      platformPageRoute(
                        builder: (_) => const RuntimeSoulEditorScreen(),
                      ),
                    );
                    ref.invalidate(runtimeSoulDocumentProvider);
                  },
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// The first readable lines of a SOUL document, without Markdown markers.
/// Headings are skipped unless the document has nothing else.
String runtimeHubSoulSummary(String text) {
  final lines = <String>[];
  final headings = <String>[];
  for (final raw in text.split('\n')) {
    var line = raw.trim();
    if (line.isEmpty || line == '---' || line.startsWith('```')) continue;
    final heading = line.startsWith('#');
    line = line
        .replaceFirst(RegExp(r'^#{1,6}\s*'), '')
        .replaceFirst(RegExp(r'^[-*+]\s+'), '')
        .replaceAll(RegExp(r'[*_`]'), '')
        .trim();
    if (line.isEmpty) continue;
    (heading ? headings : lines).add(line);
    if (lines.length == 4) break;
  }
  return (lines.isEmpty ? headings : lines).join(' ');
}

class _NewPersonalityButton extends ConsumerWidget {
  const _NewPersonalityButton();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    return PillChip(
      key: const ValueKey(RuntimeHubKeys.personalityNew),
      icon: AppIcons.add,
      label: l10n.runtimeHubPersonalityNew,
      onTap: () => SystemPromptsBody.showCreate(context, ref),
    );
  }
}

/// Own personalities first, then the built-in tones, each alphabetical. The
/// order is stable, so tapping a card never moves it.
List<SystemPrompt> runtimeHubSortPersonalities(List<SystemPrompt> prompts) =>
    [...prompts]..sort((a, b) {
      if (a.isBuiltIn != b.isBuiltIn) return a.isBuiltIn ? 1 : -1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });

class _PersonalityGrid extends ConsumerWidget {
  const _PersonalityGrid({required this.prompts, required this.host});

  final List<SystemPrompt> prompts;

  /// The tab's context: it outlives a card that a delete removes.
  final BuildContext host;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sorted = runtimeHubSortPersonalities(prompts);
    final hasDefault = prompts.any((prompt) => prompt.isDefault);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.m),
      child: LayoutBuilder(
        builder: (context, constraints) {
          const gap = AppSpacing.s;
          const minCard = 150.0;
          final columns = ((constraints.maxWidth + gap) / (minCard + gap))
              .floor()
              .clamp(1, 4);
          final cards = <Widget>[
            _NoneCard(selected: !hasDefault, host: host),
            for (final prompt in sorted)
              _PersonalityCard(prompt: prompt, host: host),
          ];
          // Equal-height rows keep the grid calm when descriptions differ.
          return Column(
            children: [
              for (var start = 0; start < cards.length; start += columns)
                Padding(
                  padding: EdgeInsets.only(top: start == 0 ? 0 : gap),
                  child: IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var i = start; i < start + columns; i++) ...[
                          if (i > start) const SizedBox(width: gap),
                          Expanded(
                            child: i < cards.length
                                ? cards[i]
                                : const SizedBox.shrink(),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _NoneCard extends ConsumerWidget {
  const _NoneCard({required this.selected, required this.host});

  final bool selected;
  final BuildContext host;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    return _CardFrame(
      key: const ValueKey(RuntimeHubKeys.personalityNone),
      selected: selected,
      semanticLabel: l10n.runtimeHubPersonalityNone,
      onTap: selected
          ? null
          : () => _run(
              host,
              action: 'clear_default',
              run: () => ref
                  .read(systemPromptNotifierProvider.notifier)
                  .clearDefault(),
              done: l10n.runtimeHubPersonalityNoneChosen,
            ),
      icon: Icon(
        AppIcons.doNotDisturb,
        size: 15,
        color: context.chroma.accentInk,
      ),
      title: l10n.runtimeHubPersonalityNone,
      body: l10n.runtimeHubPersonalityNoneBody,
    );
  }
}

class _PersonalityCard extends ConsumerWidget {
  const _PersonalityCard({required this.prompt, required this.host});

  final SystemPrompt prompt;
  final BuildContext host;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    final modelKey = prompt.defaultModelKey;
    String? modelName;
    if (modelKey != null) {
      final match = ref
          .watch(modelsProvider)
          .where((model) => model.uniqueKey == modelKey)
          .firstOrNull;
      modelName = match?.name ?? modelKey;
    }
    final canReset = prompt.builtInKey != null;
    final canDelete = !prompt.isBuiltIn;
    return _CardFrame(
      key: ValueKey(RuntimeHubKeys.personality(prompt.id)),
      selected: prompt.isDefault,
      semanticLabel: prompt.isDefault
          ? l10n.runtimeHubPersonalityDefaultSemantic(prompt.name)
          : prompt.name,
      onTap: prompt.isDefault
          ? null
          : () => _run(
              host,
              action: 'set_default',
              run: () => ref
                  .read(systemPromptNotifierProvider.notifier)
                  .setDefaultPrompt(prompt.id),
              done: l10n.runtimeHubPersonalityChosen(prompt.name),
            ),
      icon: systemPromptIconWidget(
        prompt.icon,
        builtInKey: prompt.builtInKey,
        size: 15,
        color: c.accentInk,
      ),
      title: prompt.name,
      body: prompt.content,
      trailing: Builder(
        builder: (anchor) => RuntimeHubIconButton(
          key: ValueKey(RuntimeHubKeys.personalityMenu(prompt.id)),
          icon: AppIcons.moreVert,
          label: l10n.runtimeHubMoreActions(prompt.name),
          onPressed: () => _openMenu(
            anchor,
            ref,
            canEdit: true,
            canReset: canReset,
            canDelete: canDelete,
          ),
        ),
      ),
      footer: [
        if (prompt.isDefault)
          RuntimeHubTag(
            label: l10n.runtimeHubTagDefault,
            tone: RuntimeHubTagTone.accent,
          ),
        if (modelName != null)
          Semantics(
            label: l10n.runtimeHubPersonalityModelSemantic(modelName),
            excludeSemantics: true,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(AppIcons.cpu, size: 12, color: c.textTertiary),
                const SizedBox(width: AppSpacing.xs),
                Flexible(
                  child: Text(
                    modelName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.metaMono.copyWith(
                      fontSize: 10.5,
                      color: c.textTertiary,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Future<void> _openMenu(
    BuildContext anchor,
    WidgetRef ref, {
    required bool canEdit,
    required bool canReset,
    required bool canDelete,
  }) async {
    final l10n = AppLocalizations.of(anchor)!;
    final choice = await showRuntimeHubMenu<String>(anchor, [
      if (canEdit)
        RuntimeHubMenuItem(
          value: 'edit',
          icon: AppIcons.editOutlined,
          label: l10n.edit,
        ),
      if (canReset)
        RuntimeHubMenuItem(
          value: 'reset',
          icon: AppIcons.restoreOutlined,
          label: l10n.runtimeHubPersonalityReset,
        ),
      if (canDelete)
        RuntimeHubMenuItem(
          value: 'delete',
          icon: AppIcons.deleteOutline,
          label: l10n.delete,
          danger: true,
        ),
    ]);
    if (!host.mounted) return;
    final notifier = ref.read(systemPromptNotifierProvider.notifier);
    switch (choice) {
      case 'edit':
        await _edit(host, notifier);
      case 'reset':
        await _reset(host, notifier);
      case 'delete':
        await _delete(host, notifier);
    }
  }

  Future<void> _edit(
    BuildContext context,
    SystemPromptNotifier notifier,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final result = await showSystemPromptEditor(
      context,
      prompt: prompt,
      navigator: Navigator.maybeOf(context),
    );
    if (result == null || !context.mounted) return;
    final model = result['defaultModelKey'] ?? '';
    await _run(
      context,
      action: 'edit',
      run: () async {
        final updated = await notifier.updatePrompt(
          id: prompt.id,
          name: result['name'],
          content: result['content'],
          icon: result['icon'],
          defaultModelKey: model.isEmpty ? null : model,
          clearDefaultModelKey: model.isEmpty,
        );
        if (updated == null) throw StateError('personality_update_refused');
      },
      done: l10n.runtimeHubPersonalitySaved,
    );
  }

  Future<void> _reset(
    BuildContext context,
    SystemPromptNotifier notifier,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await _confirm(
      context,
      title: l10n.runtimeHubPersonalityResetTitle(prompt.name),
      body: l10n.runtimeHubPersonalityResetBody,
      confirm: l10n.runtimeHubPersonalityReset,
    );
    if (!confirmed || !context.mounted) return;
    await _run(
      context,
      action: 'reset',
      run: () async {
        final reset = await notifier.resetBuiltInPrompt(prompt.id);
        if (reset == null) throw StateError('personality_reset_refused');
      },
      done: l10n.runtimeHubPersonalityResetDone,
    );
  }

  Future<void> _delete(
    BuildContext context,
    SystemPromptNotifier notifier,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await _confirm(
      context,
      title: l10n.runtimeHubPersonalityDeleteTitle(prompt.name),
      body: l10n.runtimeHubPersonalityDeleteBody,
      confirm: l10n.delete,
      destructive: true,
    );
    if (!confirmed || !context.mounted) return;
    await _run(
      context,
      action: 'delete',
      run: () async {
        final deleted = await notifier.deletePrompt(prompt.id);
        if (!deleted) throw StateError('personality_delete_refused');
      },
      done: l10n.runtimeHubPersonalityDeleted,
    );
  }
}

Future<void> _run(
  BuildContext context, {
  required String action,
  required Future<void> Function() run,
  required String done,
}) async {
  final ok = await runGuardedAction<bool>(
    context,
    event: LogEvents.agentRuntimeHubPersonalityFailed,
    fields: {'action': LogValue.token(action)},
    failureMessage: (l10n) => l10n.runtimeHubActionFailed,
    action: () async {
      await run();
      return true;
    },
  );
  if (ok == true && context.mounted) AppFeedback.success(context, done);
}

Future<bool> _confirm(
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

class _CardFrame extends StatelessWidget {
  const _CardFrame({
    super.key,
    required this.selected,
    required this.semanticLabel,
    required this.onTap,
    required this.icon,
    required this.title,
    required this.body,
    this.trailing,
    this.footer = const [],
  });

  final bool selected;
  final String semanticLabel;
  final VoidCallback? onTap;
  final Widget icon;
  final String title;
  final String body;
  final Widget? trailing;
  final List<Widget> footer;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final content = Interactive(
      style: InteractiveStyle.plan,
      active: selected,
      onTap: onTap,
      semanticLabel: semanticLabel,
      semanticSelected: selected,
      padding: const EdgeInsetsDirectional.fromSTEB(12, 12, 12, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: selected ? c.surface : c.surfaceRaised,
              borderRadius: BorderRadius.circular(AppRadius.s),
            ),
            alignment: Alignment.center,
            child: icon,
          ),
          const SizedBox(height: AppSpacing.s),
          Padding(
            padding: EdgeInsetsDirectional.only(end: trailing == null ? 0 : 28),
            child: Text(
              title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.rowTitle.copyWith(
                fontSize: 13.5,
                color: c.textPrimary,
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          ExcludeSemantics(
            child: Text(
              body,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.note.copyWith(
                fontSize: 11.5,
                height: 1.4,
                color: c.textTertiary,
              ),
            ),
          ),
          if (footer.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.s),
            Wrap(
              spacing: AppSpacing.s,
              runSpacing: AppSpacing.xs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: footer,
            ),
          ],
        ],
      ),
    );
    if (trailing == null) return content;
    return Stack(
      fit: StackFit.passthrough,
      children: [
        content,
        PositionedDirectional(top: 0, end: 0, child: trailing!),
      ],
    );
  }
}

class _RetiredNote extends StatelessWidget {
  const _RetiredNote({required this.onOpenSkills});

  final VoidCallback onOpenSkills;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    return Padding(
      key: const ValueKey(RuntimeHubKeys.retiredNote),
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.l,
        AppSpacing.l,
        AppSpacing.s,
        0,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(AppIcons.wandSparkles, size: 15, color: c.textTertiary),
          ),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.runtimeHubRetiredPersonas,
                  style: AppTypography.note.copyWith(color: c.textTertiary),
                ),
                RuntimeHubLink(
                  key: const ValueKey(RuntimeHubKeys.retiredOpenSkills),
                  label: l10n.runtimeHubOpenSkills,
                  onTap: onOpenSkills,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Discloses the fixed safety instruction the store build adds to chats.
///
/// The text itself is not editable. The card says what is added, points to the
/// version without it, and opens the exact text that is sent.
class _SafetyInstructionCard extends StatelessWidget {
  const _SafetyInstructionCard();

  /// The website host, or null when this build has no usable website address.
  static String? _websiteHost() {
    final url = AppConfig.websiteUrl;
    return url == null ? null : Uri.parse(url).host;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    final websiteHost = _websiteHost();
    final noteStyle = AppTypography.note.copyWith(
      height: 1.4,
      color: c.textTertiary,
    );
    return Semantics(
      container: true,
      child: RuntimeHubCard(
        color: c.surface,
        margin: const EdgeInsetsDirectional.fromSTEB(
          AppSpacing.m,
          AppSpacing.s,
          AppSpacing.m,
          0,
        ),
        padding: const EdgeInsetsDirectional.fromSTEB(14, 12, 12, 0),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: ExcludeSemantics(
                child: Icon(
                  AppIcons.shieldOutlined,
                  size: 16,
                  color: c.accentInk,
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Semantics(
                    container: true,
                    header: true,
                    child: Text(
                      l10n.aiSafetyNoteTitle,
                      style: AppTypography.settingsTitle.copyWith(
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                  // One plain-text block read in order: statement, website
                  // sentence, address. None of it is a link or a button.
                  Semantics(
                    container: true,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(l10n.aiSafetyNoteBody, style: noteStyle),
                        ),
                        if (websiteHost != null) ...[
                          const SizedBox(height: AppSpacing.xs),
                          Text(l10n.aiSafetyNoteWebsite, style: noteStyle),
                          Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Text(
                              websiteHost,
                              style: AppTypography.note.copyWith(
                                height: 1.4,
                                fontWeight: FontWeight.w600,
                                color: c.textSecondary,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  Semantics(
                    container: true,
                    child: RuntimeHubLink(
                      key: const ValueKey(RuntimeHubKeys.safetyInstruction),
                      label: l10n.aiSafetyNoteReadFullText,
                      onTap: () => _show(context),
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

  Future<void> _show(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return showAppDialog<void>(
      context: context,
      builder: (dialogContext) => AppDialog(
        icon: AppIcons.shieldOutlined,
        title: l10n.aiSafetyNoteTitle,
        maxWidth: 600,
        body: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(dialogContext).height * 0.6,
          ),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  l10n.aiSafetyNoteSentAsShown,
                  style: AppTypography.note.copyWith(
                    fontSize: 13.5,
                    color: dialogContext.chroma.textSecondary,
                  ),
                ),
                const SizedBox(height: AppSpacing.l),
                Container(
                  padding: const EdgeInsets.all(AppSpacing.m),
                  decoration: BoxDecoration(
                    color: dialogContext.chroma.surfaceRaised,
                    borderRadius: AppRadius.rS,
                    border: Border.all(
                      color: dialogContext.chroma.borderSubtle,
                    ),
                  ),
                  child: SelectableText(
                    aiSafetySystemPrompt.trim(),
                    style: AppTypography.codeMono.copyWith(
                      fontSize: 12,
                      color: dialogContext.chroma.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          AppDialogButton(
            label: l10n.close,
            onPressed: () => Navigator.of(dialogContext).pop(),
          ),
        ],
      ),
    );
  }
}
