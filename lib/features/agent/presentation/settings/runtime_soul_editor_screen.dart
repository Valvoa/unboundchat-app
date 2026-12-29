// SPDX-License-Identifier: MIT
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
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../../../workspace/domain/workspace_file_store.dart';
import 'runtime_soul_store.dart';

/// Full-screen editor for the agent identity (`/home/SOUL.md`).
///
/// Saving is explicit (a long document is edited in several passes); leaving
/// with unsaved edits asks first. A blank document means the built-in
/// identity, matching how the runtime reads the file.
class RuntimeSoulEditorScreen extends ConsumerStatefulWidget {
  /// Creates the editor.
  const RuntimeSoulEditorScreen({super.key});

  /// Key of the identity text field.
  static const fieldKey = ValueKey('runtimeSettings.soul.field');

  /// Key of the app-bar Save action.
  static const saveKey = ValueKey('runtimeSettings.soul.save');

  /// Key of the "Use built-in identity" action.
  static const useBuiltInKey = ValueKey('runtimeSettings.soul.useBuiltIn');

  @override
  ConsumerState<RuntimeSoulEditorScreen> createState() =>
      _RuntimeSoulEditorScreenState();
}

class _RuntimeSoulEditorScreenState
    extends ConsumerState<RuntimeSoulEditorScreen> {
  final _controller = TextEditingController();
  final _focusNode = FocusNode();
  RuntimeSoulDocument? _document;
  bool _loadFailed = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onTextChanged);
    _load();
  }

  @override
  void dispose() {
    _controller.removeListener(_onTextChanged);
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  bool get _dirty => _document != null && _controller.text != _document!.text;

  void _onTextChanged() {
    // Rebuild only to refresh Save and the leave guard.
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    setState(() {
      _loadFailed = false;
      _document = null;
    });
    try {
      final document = await bounded(
        ref.read(runtimeSoulStoreProvider).read(),
        within: InteractionBudgets.storage,
        onTimeout: LogEvents.agentRuntimeSettingsSoulLoadDegraded,
      );
      if (!mounted) return;
      _controller.text = document.text;
      setState(() => _document = document);
      // log-hygiene: ignore bounded logged it; the screen shows Retry inline.
    } catch (error) {
      if (mounted) setState(() => _loadFailed = true);
    }
  }

  Future<void> _save() => _persist(_controller.text);

  Future<void> _persist(String text) async {
    final document = _document;
    if (_saving || document == null) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() => _saving = true);
    final timer = Stopwatch()..start();
    final operationId = DateTime.now().microsecondsSinceEpoch;
    AppLogger.instance.event(
      LogEvents.agentRuntimeSettingsSoulSaveStarted,
      fields: {'operationId': LogValue.count(operationId)},
    );
    try {
      final saved = await bounded(
        Future.sync(() {
          validateRuntimeSoulText(text);
          return ref
              .read(runtimeSoulStoreProvider)
              .save(
                text,
                expectedRevision: document.revision,
                expectedFileUuid: document.fileUuid,
              );
        }),
        within: InteractionBudgets.storage,
        onTimeout: LogEvents.agentRuntimeSettingsSoulSaveFailed,
        fields: {'operationId': LogValue.count(operationId)},
      );
      AppLogger.instance.event(
        LogEvents.agentRuntimeSettingsSoulSaveOk,
        fields: {
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(timer.elapsed),
          'custom': LogValue.flag(saved.isCustom),
        },
      );
      ref.invalidate(runtimeSoulDocumentProvider);
      if (!mounted) return;
      if (!saved.isCustom) _controller.text = '';
      setState(() => _document = saved);
      AppFeedback.success(context, l10n.runtimeSettingsIdentitySaved);
    } on WorkspaceException catch (error) {
      if (!mounted) return;
      AppFeedback.error(
        context,
        error.errorCode == AppErrorCode.workspaceRevisionConflict
            ? l10n.runtimeSettingsIdentityConflict
            : l10n.runtimeSettingsIdentitySaveFailed,
      );
    } catch (error) {
      // `bounded` already logged the failure under the save event.
      if (mounted) {
        AppFeedback.error(context, l10n.runtimeSettingsIdentitySaveFailed);
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _useBuiltIn() async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => AppDialog(
        title: l10n.runtimeSettingsIdentityUseBuiltInTitle,
        body: Text(
          l10n.runtimeSettingsIdentityUseBuiltInBody,
          style: AppTypography.supporting.copyWith(
            color: dialogContext.chroma.textSecondary,
          ),
        ),
        actions: [
          AppDialogButton(
            label: l10n.cancel,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => Navigator.pop(dialogContext, false),
          ),
          AppDialogButton(
            label: l10n.runtimeSettingsIdentityUseBuiltInConfirm,
            variant: AppDialogButtonVariant.destructive,
            onPressed: () => Navigator.pop(dialogContext, true),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _persist('');
  }

  Future<void> _confirmLeave() async {
    final l10n = AppLocalizations.of(context)!;
    final discard = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => AppDialog(
        title: l10n.runtimeSettingsDiscardTitle,
        body: Text(
          l10n.runtimeSettingsDiscardBody,
          style: AppTypography.supporting.copyWith(
            color: dialogContext.chroma.textSecondary,
          ),
        ),
        actions: [
          AppDialogButton(
            label: l10n.runtimeSettingsKeepEditing,
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => Navigator.pop(dialogContext, false),
          ),
          AppDialogButton(
            label: l10n.runtimeSettingsDiscardConfirm,
            variant: AppDialogButtonVariant.destructive,
            onPressed: () => Navigator.pop(dialogContext, true),
          ),
        ],
      ),
    );
    if (discard == true && mounted) {
      // Drop the edits first so the pop below is no longer guarded.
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
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _confirmLeave();
      },
      child: SettingsScaffold(
        title: l10n.runtimeSettingsIdentityTitle,
        actions: [
          Padding(
            padding: const EdgeInsetsDirectional.only(end: AppSpacing.s),
            child: TextButton(
              key: RuntimeSoulEditorScreen.saveKey,
              onPressed: _dirty && !_saving ? _save : null,
              style: TextButton.styleFrom(
                foregroundColor: chroma.accent,
                minimumSize: const Size(44, 44),
                visualDensity: VisualDensity.standard,
                textStyle: AppTypography.controlValue.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              child: Text(l10n.save),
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
                  AppSpacing.xl + MediaQuery.of(context).padding.bottom,
                ),
                children: [
                  AppCallout(
                    tone: CalloutTone.info,
                    icon: AppIcons.infoOutline,
                    message: l10n.runtimeSettingsIdentityIntro,
                  ),
                  const SizedBox(height: AppSpacing.l),
                  _SoulField(
                    controller: _controller,
                    focusNode: _focusNode,
                    enabled: !_saving,
                  ),
                  if (document.isCustom) ...[
                    const SizedBox(height: AppSpacing.s),
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: TextButton.icon(
                        key: RuntimeSoulEditorScreen.useBuiltInKey,
                        onPressed: _saving ? null : _useBuiltIn,
                        icon: const Icon(AppIcons.restore, size: 16),
                        label: Text(l10n.runtimeSettingsIdentityUseBuiltIn),
                        style: TextButton.styleFrom(
                          foregroundColor: chroma.textSecondary,
                          minimumSize: const Size(44, 44),
                          visualDensity: VisualDensity.standard,
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.s,
                          ),
                          textStyle: AppTypography.controlValue.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
      ),
    );
  }
}

class _SoulField extends StatefulWidget {
  const _SoulField({
    required this.controller,
    required this.focusNode,
    required this.enabled,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool enabled;

  @override
  State<_SoulField> createState() => _SoulFieldState();
}

class _SoulFieldState extends State<_SoulField> {
  @override
  void initState() {
    super.initState();
    widget.focusNode.addListener(_onFocus);
  }

  @override
  void dispose() {
    widget.focusNode.removeListener(_onFocus);
    super.dispose();
  }

  void _onFocus() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final focused = widget.focusNode.hasFocus;
    return AnimatedContainer(
      duration: AppMotion.accessible(context, AppMotion.fast),
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.m,
        vertical: AppSpacing.m,
      ),
      decoration: BoxDecoration(
        color: chroma.surface,
        borderRadius: AppRadius.rS,
        border: Border.all(
          color: focused ? chroma.accent : chroma.borderSubtle,
        ),
      ),
      child: Semantics(
        textField: true,
        multiline: true,
        label: l10n.runtimeSettingsIdentityTitle,
        child: TextField(
          key: RuntimeSoulEditorScreen.fieldKey,
          controller: widget.controller,
          focusNode: widget.focusNode,
          enabled: widget.enabled,
          minLines: 12,
          maxLines: null,
          keyboardType: TextInputType.multiline,
          textInputAction: TextInputAction.newline,
          cursorColor: chroma.accent,
          style: AppTypography.controlValue.copyWith(
            color: chroma.textPrimary,
            height: 1.45,
          ),
          decoration: InputDecoration(
            isCollapsed: true,
            contentPadding: EdgeInsets.zero,
            border: InputBorder.none,
            enabledBorder: InputBorder.none,
            focusedBorder: InputBorder.none,
            disabledBorder: InputBorder.none,
            filled: false,
            hintText: l10n.runtimeSettingsIdentityHint,
            hintMaxLines: 4,
            hintStyle: AppTypography.controlValue.copyWith(
              color: chroma.textDisabled,
              height: 1.45,
            ),
          ),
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
    final chroma = context.chroma;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              l10n.runtimeSettingsIdentityLoadFailed,
              textAlign: TextAlign.center,
              style: AppTypography.supporting.copyWith(
                color: chroma.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.m),
            TextButton(
              onPressed: onRetry,
              style: TextButton.styleFrom(
                minimumSize: const Size(44, 44),
                visualDensity: VisualDensity.standard,
              ),
              child: Text(l10n.retry),
            ),
          ],
        ),
      ),
    );
  }
}
