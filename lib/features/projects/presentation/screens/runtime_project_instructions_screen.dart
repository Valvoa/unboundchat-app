// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../../../workspace/domain/workspace_file_store.dart';
import '../providers/runtime_project_providers.dart';
import '../widgets/instructions_size_meter.dart';

/// Full-screen editor for a project's instructions (`/project/AGENTS.md`).
///
/// "Project instructions: the agent reads these in every chat in this
/// project." Saving is explicit; leaving with unsaved edits asks first; a
/// blank document removes the file. A live meter shows the 20,000-character
/// budget the runtime reads in full.
class RuntimeProjectInstructionsScreen extends ConsumerStatefulWidget {
  /// Creates the editor.
  const RuntimeProjectInstructionsScreen({
    super.key,
    required this.projectId,
    required this.projectName,
  });

  /// The project whose instructions are edited.
  final int projectId;

  /// Its name, for the header.
  final String projectName;

  /// Key of the text field.
  static const fieldKey = ValueKey('runtimeProjects.instructions.field');

  /// Key of the Save action.
  static const saveKey = ValueKey('runtimeProjects.instructions.save');

  @override
  ConsumerState<RuntimeProjectInstructionsScreen> createState() =>
      _RuntimeProjectInstructionsScreenState();
}

class _RuntimeProjectInstructionsScreenState
    extends ConsumerState<RuntimeProjectInstructionsScreen> {
  final _controller = TextEditingController();
  final _focusNode = FocusNode();
  ProjectInstructionsDocument? _document;
  bool _loadFailed = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onChanged);
    _focusNode.addListener(_onChanged);
    _load();
  }

  @override
  void dispose() {
    _controller.removeListener(_onChanged);
    _focusNode.removeListener(_onChanged);
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  bool get _dirty => _document != null && _controller.text != _document!.text;

  void _onChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    setState(() {
      _loadFailed = false;
      _document = null;
    });
    try {
      final document = await bounded(
        ref.read(projectInstructionsStoreProvider).read(widget.projectId),
        within: InteractionBudgets.storage,
        onTimeout: LogEvents.agentRuntimeProjectInstructionsLoadDegraded,
      );
      if (!mounted) return;
      _controller.text = document.text;
      setState(() => _document = document);
      // log-hygiene: ignore bounded logged it; the screen shows Retry inline.
    } catch (error) {
      if (mounted) setState(() => _loadFailed = true);
    }
  }

  Future<void> _save() async {
    final document = _document;
    if (_saving || document == null) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() => _saving = true);
    var awaitingSettlement = false;
    try {
      final pending = ref
          .read(projectInstructionsStoreProvider)
          .save(
            widget.projectId,
            _controller.text,
            expectedRevision: document.revision,
            expectedFileUuid: document.fileUuid,
          );
      ProjectInstructionsDocument saved;
      try {
        saved = await bounded(
          pending,
          within: InteractionBudgets.storage,
          onTimeout: LogEvents.agentRuntimeProjectInstructionsSaveFailed,
        );
        // log-hygiene: ignore bounded logged the deadline; outer catches report settlement errors.
      } on TimeoutException {
        // A deadline cannot cancel a storage commit. Retain the draft and CAS
        // owner until the original write supplies its actual outcome.
        awaitingSettlement = true;
        saved = await pending;
      }
      if (!mounted) return;
      if (!saved.exists) _controller.text = '';
      setState(() => _document = saved);
      AppFeedback.success(context, l10n.runtimeProjectsInstructionsSaved);
    } on WorkspaceException catch (error, stack) {
      if (awaitingSettlement) _reportLateSaveFailure(error, stack);
      // The wait or settlement owner logged it; conflicts get their own message.
      if (!mounted) return;
      AppFeedback.error(
        context,
        error.errorCode == AppErrorCode.workspaceRevisionConflict
            ? l10n.runtimeProjectsInstructionsConflict
            : l10n.runtimeProjectsInstructionsSaveFailed,
      );
    } catch (error, stack) {
      if (awaitingSettlement) _reportLateSaveFailure(error, stack);
      // `bounded` or the settlement owner logged the failure.
      if (mounted) {
        AppFeedback.error(context, l10n.runtimeProjectsInstructionsSaveFailed);
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _reportLateSaveFailure(Object error, StackTrace stack) {
    AppLogger.instance.event(
      LogEvents.agentRuntimeProjectInstructionsSaveFailed,
      fields: failureReasonFields(
        error,
        fallbackCode: AppErrorCode.boundedOperationFailed,
      ),
      error: error,
      stackTrace: stack,
    );
  }

  Future<void> _confirmLeave() async {
    if (_saving) return;
    final l10n = AppLocalizations.of(context)!;
    final discard = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => AppDialog(
        title: l10n.runtimeProjectsDiscardTitle,
        body: Text(
          l10n.runtimeProjectsDiscardBody,
          style: AppTypography.supporting.copyWith(
            color: dialogContext.chroma.textSecondary,
            fontSize: 14,
          ),
        ),
        actions: [
          AppDialogButton(
            label: l10n.runtimeProjectsKeepEditing,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => Navigator.pop(dialogContext, false),
          ),
          AppDialogButton(
            label: l10n.runtimeProjectsDiscard,
            variant: AppDialogButtonVariant.destructive,
            onPressed: () => Navigator.pop(dialogContext, true),
          ),
        ],
      ),
    );
    if (discard == true && mounted) {
      _controller.text = _document?.text ?? '';
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final document = _document;
    return PopScope(
      canPop: !_saving && !_dirty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _confirmLeave();
      },
      child: SettingsScaffold(
        title: l10n.runtimeProjectsInstructionsTitle,
        actions: [
          Padding(
            padding: const EdgeInsetsDirectional.only(end: AppSpacing.m),
            child: Center(
              // A dialog button fills whatever it is given; the bar would
              // stretch it to its full height.
              child: SizedBox(
                height: AppLayout.hitTarget,
                child: IntrinsicWidth(
                  child: AppDialogButton(
                    key: RuntimeProjectInstructionsScreen.saveKey,
                    label: l10n.save,
                    onPressed: _dirty && !_saving ? _save : null,
                  ),
                ),
              ),
            ),
          ),
        ],
        child: _loadFailed
            ? _LoadFailed(onRetry: _load)
            : document == null
            ? Center(child: CircularProgressIndicator(color: chroma.accent))
            : ListView(
                padding: EdgeInsets.fromLTRB(
                  AppSpacing.l,
                  AppSpacing.l,
                  AppSpacing.l,
                  AppSpacing.xl + MediaQuery.paddingOf(context).bottom,
                ),
                children: [
                  Text(
                    widget.projectName,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.rowTitle.copyWith(
                      color: chroma.textPrimary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    l10n.runtimeProjectsInstructionsIntro,
                    style: AppTypography.note.copyWith(
                      color: chroma.textTertiary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.m),
                  AnimatedContainer(
                    duration: AppMotion.accessible(context, AppMotion.fast),
                    padding: const EdgeInsets.all(AppSpacing.m),
                    decoration: BoxDecoration(
                      color: chroma.surface,
                      borderRadius: AppRadius.rS,
                      border: Border.all(
                        color: _focusNode.hasFocus
                            ? chroma.accent
                            : chroma.borderSubtle,
                      ),
                    ),
                    child: Semantics(
                      textField: true,
                      multiline: true,
                      label: l10n.runtimeProjectsInstructionsTitle,
                      child: TextField(
                        key: RuntimeProjectInstructionsScreen.fieldKey,
                        controller: _controller,
                        focusNode: _focusNode,
                        enabled: !_saving,
                        minLines: 14,
                        maxLines: null,
                        keyboardType: TextInputType.multiline,
                        textInputAction: TextInputAction.newline,
                        cursorColor: chroma.accent,
                        style: AppTypography.codeMono.copyWith(
                          color: chroma.textPrimary,
                          fontSize: 13,
                        ),
                        decoration: InputDecoration(
                          isCollapsed: true,
                          contentPadding: EdgeInsets.zero,
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          disabledBorder: InputBorder.none,
                          filled: false,
                          hintText: l10n.runtimeProjectsInstructionsHint,
                          hintMaxLines: 6,
                          hintStyle: AppTypography.codeMono.copyWith(
                            color: chroma.textDisabled,
                            fontSize: 13,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: AppSpacing.m),
                  InstructionsSizeMeter(characters: _controller.text.length),
                ],
              ),
      ),
    );
  }
}

class _LoadFailed extends StatelessWidget {
  const _LoadFailed({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              l10n.runtimeProjectsInstructionsLoadFailed,
              textAlign: TextAlign.center,
              style: AppTypography.supporting.copyWith(
                color: context.chroma.textSecondary,
                fontSize: 14,
              ),
            ),
            const SizedBox(height: AppSpacing.m),
            IntrinsicWidth(
              child: AppDialogButton(
                label: l10n.retry,
                icon: AppIcons.refresh,
                variant: AppDialogButtonVariant.ghost,
                onPressed: onRetry,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
