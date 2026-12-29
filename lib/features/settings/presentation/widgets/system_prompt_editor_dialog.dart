// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/widgets/app_canvas.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/provider_chip.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../chat/presentation/widgets/conversation_icon.dart';
import '../../../models/data/repositories/model_repository.dart';
import 'settings_scaffold.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Shows the system prompt editor as a full-screen page.
/// Returns `{name, content, icon}` or null if cancelled.
Future<Map<String, String>?> showSystemPromptEditor(
  BuildContext context, {
  SystemPrompt? prompt,
  NavigatorState? navigator,
}) {
  final mode = prompt == null ? 'create' : 'edit';
  final resolvedNavigator = navigator ?? Navigator.maybeOf(context);
  if (resolvedNavigator == null || !resolvedNavigator.mounted) {
    AppLogger.instance.event(
      LogEvents.uiSystemPromptEditorLaunchDegraded,
      fields: {
        'mode': LogValue.token(mode),
        'prompt': LogValue.ref(LogRef.rowId(prompt?.id)),
        'desktop': LogValue.flag(PlatformUI.isDesktop),
      },
    );
    _showEditorLaunchFailure(context);
    return Future.value(null);
  }

  AppLogger.instance.event(
    LogEvents.uiSystemPromptEditorRouteStarted,
    fields: {
      'mode': LogValue.token(mode),
      'prompt': LogValue.ref(LogRef.rowId(prompt?.id)),
      'desktop': LogValue.flag(PlatformUI.isDesktop),
    },
  );

  try {
    return resolvedNavigator.push<Map<String, String>>(
      platformPageRoute(
        fullscreenDialog: true,
        builder: (context) => _SystemPromptEditorPage(prompt: prompt),
      ),
    );
  } catch (e, st) {
    AppLogger.instance.event(
      LogEvents.uiSystemPromptEditorLaunchFailed,
      fields: {
        'mode': LogValue.token(mode),
        'prompt': LogValue.ref(LogRef.rowId(prompt?.id)),
        'desktop': LogValue.flag(PlatformUI.isDesktop),
      },
      error: e,
      stackTrace: st,
      localErrorDetail: true,
    );
    _showEditorLaunchFailure(context);
    return Future.value(null);
  }
}

void _showEditorLaunchFailure(BuildContext context) {
  if (!context.mounted) return;
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  final l10n = AppLocalizations.of(context);
  messenger.showSnackBar(
    SnackBar(content: Text(l10n?.error('System prompt editor') ?? 'Error')),
  );
}

class _SystemPromptEditorPage extends ConsumerStatefulWidget {
  final SystemPrompt? prompt;

  const _SystemPromptEditorPage({this.prompt});

  @override
  ConsumerState<_SystemPromptEditorPage> createState() =>
      _SystemPromptEditorPageState();
}

class _SystemPromptEditorPageState
    extends ConsumerState<_SystemPromptEditorPage> {
  late final TextEditingController _nameController;
  late final TextEditingController _contentController;
  late String _selectedIcon;
  String? _defaultModelKey;
  final _formKey = GlobalKey<FormState>();
  final _contentFocusNode = FocusNode();

  bool get isEditing => widget.prompt != null;

  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController(text: widget.prompt?.name ?? '');
    _contentController = TextEditingController(
      text: widget.prompt?.content ?? '',
    );
    _selectedIcon = systemPromptIconName(
      widget.prompt?.icon,
      builtInKey: widget.prompt?.builtInKey,
    );
    _defaultModelKey = widget.prompt?.defaultModelKey;
  }

  Future<void> _pickDefaultModel() async {
    final result = await context.pushRoute<UnifiedModel>(
      ModelSelectionRoute(selectedModelKey: _defaultModelKey),
    );
    if (result != null && mounted) {
      setState(() => _defaultModelKey = result.uniqueKey);
    }
  }

  String _defaultModelLabel(AppLocalizations l10n) {
    final key = _defaultModelKey;
    if (key == null) return l10n.none;
    final models = ref.watch(modelsProvider);
    final match = models.where((m) => m.uniqueKey == key).firstOrNull;
    return match?.name ?? key;
  }

  UnifiedModel? _selectedModel() {
    final key = _defaultModelKey;
    if (key == null) return null;
    return ref
        .watch(modelsProvider)
        .where((model) => model.uniqueKey == key)
        .firstOrNull;
  }

  Future<void> _chooseIcon() async {
    final l10n = AppLocalizations.of(context)!;
    await showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheetContext) => SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(sheetContext).height * .72,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.all(AppSpacing.l),
                child: Text(
                  l10n.icon,
                  style: AppTypography.sheetTitle.copyWith(
                    color: sheetContext.chroma.textPrimary,
                  ),
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsetsDirectional.fromSTEB(
                    AppSpacing.l,
                    0,
                    AppSpacing.l,
                    AppSpacing.l,
                  ),
                  child: Wrap(
                    spacing: AppSpacing.s,
                    runSpacing: AppSpacing.s,
                    children: [
                      for (final name in systemPromptPickerIconNames())
                        _SystemPromptIconTile(
                          iconName: name,
                          selected: name == _selectedIcon,
                          onTap: () {
                            setState(() => _selectedIcon = name);
                            Navigator.pop(sheetContext);
                          },
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _nameController.dispose();
    _contentController.dispose();
    _contentFocusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final title = isEditing ? l10n.editPrompt : l10n.createPromptTitle;
    final actions = [
      Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.s,
          vertical: AppSpacing.s,
        ),
        child: _SaveButton(
          label: isEditing ? l10n.save : l10n.create,
          onTap: _save,
        ),
      ),
    ];

    final body = SingleChildScrollView(
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.l,
        AppSpacing.l,
        AppSpacing.l,
        0,
      ),
      child: Form(
        key: _formKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(
              button: true,
              label: l10n.icon,
              child: Tooltip(
                message: l10n.icon,
                child: InkWell(
                  onTap: _chooseIcon,
                  borderRadius: AppRadius.rM,
                  child: Container(
                    width: 56,
                    height: 56,
                    decoration: BoxDecoration(
                      color: context.chroma.accentContainer,
                      borderRadius: AppRadius.rM,
                      border: Border.all(color: context.chroma.accentBorder),
                    ),
                    child: Center(
                      child: systemPromptIconWidget(
                        _selectedIcon,
                        size: 28,
                        color: context.chroma.accentInk,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.xl),
            _SectionLabel(label: l10n.name),
            const SizedBox(height: AppSpacing.s),
            TextFormField(
              controller: _nameController,
              cursorColor: context.chroma.accent,
              style: AppTypography.controlLabel.copyWith(
                color: context.chroma.textPrimary,
              ),
              decoration: _inputDecoration(l10n.nameHint),
              validator: (value) {
                if (value == null || value.trim().isEmpty) {
                  return l10n.pleaseEnterName;
                }
                if (value.length > 100) {
                  return l10n.nameTooLong;
                }
                return null;
              },
              textCapitalization: TextCapitalization.words,
              textInputAction: TextInputAction.next,
              onFieldSubmitted: (_) => _contentFocusNode.requestFocus(),
            ),
            const SizedBox(height: AppSpacing.l),
            _SectionLabel(label: l10n.systemPromptLabel),
            const SizedBox(height: AppSpacing.s),
            TextFormField(
              controller: _contentController,
              focusNode: _contentFocusNode,
              cursorColor: context.chroma.accent,
              style: AppTypography.chatBody.copyWith(
                color: context.chroma.textPrimary,
              ),
              decoration: _inputDecoration(
                l10n.systemPromptHint,
              ).copyWith(alignLabelWithHint: true),
              minLines: 6,
              maxLines: 12,
              keyboardType: TextInputType.multiline,
              textAlignVertical: TextAlignVertical.top,
              validator: (value) {
                if (value == null || value.trim().isEmpty) {
                  return l10n.pleaseEnterSystemPrompt;
                }
                return null;
              },
            ),
            const SizedBox(height: AppSpacing.l),
            // Persona default model (P113): optional model this persona
            // prefers; new chats using the persona start on it.
            _SectionLabel(label: l10n.model),
            const SizedBox(height: AppSpacing.s),
            Row(
              children: [
                Expanded(
                  child: Semantics(
                    button: true,
                    label: l10n.model,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(AppRadius.m),
                      onTap: _pickDefaultModel,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.m,
                          vertical: AppSpacing.m,
                        ),
                        decoration: BoxDecoration(
                          color: context.chroma.surface,
                          borderRadius: BorderRadius.circular(AppRadius.m),
                          border: Border.all(
                            color: context.chroma.borderSubtle,
                          ),
                        ),
                        child: Row(
                          children: [
                            if (_selectedModel() case final model?) ...[
                              ProviderChip(
                                model: model,
                                mode: ProviderChipMode.tint,
                              ),
                              const SizedBox(width: AppSpacing.s),
                            ],
                            Expanded(
                              child: Text(
                                _defaultModelLabel(l10n),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppTypography.controlValue.copyWith(
                                  color: _defaultModelKey == null
                                      ? context.chroma.textDisabled
                                      : context.chroma.textPrimary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                if (_defaultModelKey != null) ...[
                  const SizedBox(width: AppSpacing.s),
                  Interactive(
                    style: InteractiveStyle.iconGhost,
                    onTap: () => setState(() => _defaultModelKey = null),
                    semanticLabel: l10n.none,
                    child: SizedBox(
                      width: 36,
                      height: 36,
                      child: Icon(
                        AppIcons.close,
                        size: 16,
                        color: context.chroma.textTertiary,
                      ),
                    ),
                  ),
                ],
              ],
            ),
            SizedBox(
              height: MediaQuery.of(context).viewInsets.bottom > 0
                  ? 200
                  : AppSpacing.xxl,
            ),
          ],
        ),
      ),
    );

    if (PlatformUI.isDesktop) {
      return SettingsScaffold(title: title, actions: actions, child: body);
    }

    return AppCanvas(
      tone: AppCanvasTone.atmospheric,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          backgroundColor: context.chroma.chrome,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          scrolledUnderElevation: 0,
          iconTheme: IconThemeData(color: context.chroma.textPrimary),
          leading: IconButton(
            icon: Icon(AppIcons.close, color: context.chroma.textSecondary),
            onPressed: () => Navigator.pop(context),
          ),
          title: Text(
            title,
            style: AppTypography.sectionTitle.copyWith(
              color: context.chroma.textPrimary,
            ),
          ),
          actions: actions,
        ),
        body: SafeArea(top: false, child: body),
      ),
    );
  }

  InputDecoration _inputDecoration(String hint) {
    return InputDecoration(
      hintText: hint,
      hintStyle: AppTypography.controlValue.copyWith(
        color: context.chroma.textDisabled,
      ),
      filled: true,
      fillColor: context.chroma.surface,
      contentPadding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.m,
        vertical: AppSpacing.m,
      ),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.m),
        borderSide: BorderSide(color: context.chroma.borderSubtle),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.m),
        borderSide: BorderSide(color: context.chroma.borderSubtle),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.m),
        borderSide: BorderSide(color: context.chroma.accent),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.m),
        borderSide: BorderSide(color: context.chroma.danger),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.m),
        borderSide: BorderSide(color: context.chroma.danger),
      ),
      errorStyle: AppTypography.supporting.copyWith(
        color: context.chroma.danger,
      ),
    );
  }

  void _save() {
    if (_formKey.currentState?.validate() ?? false) {
      Navigator.pop(context, {
        'name': _nameController.text.trim(),
        'content': _contentController.text.trim(),
        'icon': _selectedIcon,
        // Empty string = explicit "no model preference" (clears on update).
        'defaultModelKey': _defaultModelKey ?? '',
      });
    }
  }
}

class _SectionLabel extends StatelessWidget {
  final String label;
  const _SectionLabel({required this.label});

  @override
  Widget build(BuildContext context) {
    return Text(
      label.toUpperCase(),
      style: AppTypography.kicker.copyWith(color: context.chroma.textTertiary),
    );
  }
}

class _SystemPromptIconTile extends StatefulWidget {
  final String iconName;
  final bool selected;
  final VoidCallback onTap;

  const _SystemPromptIconTile({
    required this.iconName,
    required this.selected,
    required this.onTap,
  });

  @override
  State<_SystemPromptIconTile> createState() => _SystemPromptIconTileState();
}

class _SystemPromptIconTileState extends State<_SystemPromptIconTile> {
  bool _hovered = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    final bg = selected
        ? context.chroma.accentContainer
        : (_hovered ? context.chroma.surfaceRaised : context.chroma.surface);
    final border = selected
        ? context.chroma.accentBorder
        : (_focused
              ? context.chroma.accentBorder
              : _hovered
              ? context.chroma.borderStrong
              : context.chroma.borderSubtle);
    final fg = selected ? context.chroma.accent : context.chroma.textPrimary;

    return Semantics(
      button: true,
      selected: selected,
      label: AppLocalizations.of(
        context,
      )!.conversationIconName(widget.iconName.replaceAll('-', '_')),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        cursor: SystemMouseCursors.click,
        child: InkWell(
          onTap: widget.onTap,
          onFocusChange: (focused) => setState(() => _focused = focused),
          borderRadius: AppRadius.rM,
          child: Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(AppRadius.m),
              border: Border.all(color: border, width: selected ? 1.5 : 1),
            ),
            child: Center(
              child: ExcludeSemantics(
                child: systemPromptIconWidget(
                  widget.iconName,
                  size: 22,
                  color: fg,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SaveButton extends StatelessWidget {
  final String label;
  final VoidCallback onTap;

  const _SaveButton({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: label,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 64, minHeight: 32),
        child: Interactive(
          style: InteractiveStyle.cta,
          onTap: onTap,
          semanticLabel: label,
          borderRadius: BorderRadius.circular(AppRadius.s),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.clip,
            textAlign: TextAlign.center,
            style: AppTypography.controlLabel.copyWith(
              color: context.chroma.onAccent,
            ),
          ),
        ),
      ),
    );
  }
}
