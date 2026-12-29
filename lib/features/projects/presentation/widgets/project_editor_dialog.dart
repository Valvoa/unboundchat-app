// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/widgets/app_canvas.dart';
import '../../../chat/presentation/widgets/conversation_icon.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';

/// When supplied, [onSubmit] owns guarded persistence and feedback; returning
/// false leaves the entered values in the editor for retry.
Future<Map<String, String>?> showProjectEditor(
  BuildContext context, {
  Project? project,
  Future<bool> Function(BuildContext, Map<String, String>)? onSubmit,
}) {
  return Navigator.of(context).push<Map<String, String>>(
    platformPageRoute(
      fullscreenDialog: true,
      builder: (context) =>
          _ProjectEditorPage(project: project, onSubmit: onSubmit),
    ),
  );
}

class _ProjectEditorPage extends StatefulWidget {
  const _ProjectEditorPage({this.project, this.onSubmit});

  final Project? project;
  final Future<bool> Function(BuildContext, Map<String, String>)? onSubmit;

  @override
  State<_ProjectEditorPage> createState() => _ProjectEditorPageState();
}

class _ProjectEditorPageState extends State<_ProjectEditorPage> {
  late final TextEditingController _nameController;
  late String _selectedIcon;
  final _formKey = GlobalKey<FormState>();

  bool _submitting = false;

  bool get isEditing => widget.project != null;

  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController(text: widget.project?.name ?? '');
    _selectedIcon = widget.project?.icon ?? 'folder';
  }

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final title = isEditing ? l10n.editProject : l10n.createProject;
    final actions = [
      Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.s,
          vertical: AppSpacing.s,
        ),
        child: _SaveButton(
          label: isEditing ? l10n.save : l10n.create,
          onTap: _submitting ? null : _save,
        ),
      ),
    ];

    final body = SingleChildScrollView(
      padding: const EdgeInsets.all(AppSpacing.l),
      child: Form(
        key: _formKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 48,
                  height: 48,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: context.chroma.accentContainer,
                    borderRadius: BorderRadius.circular(AppRadius.m),
                    border: Border.all(color: context.chroma.accentBorder),
                  ),
                  child: folderIconWidget(
                    _selectedIcon,
                    size: 24,
                    color: context.chroma.accentInk,
                  ),
                ),
                const SizedBox(width: AppSpacing.m),
                Expanded(child: _nameField(context, l10n)),
              ],
            ),
            const SizedBox(height: AppSpacing.xl),
            _FieldLabel(label: l10n.icon),
            const SizedBox(height: AppSpacing.s),
            Wrap(
              spacing: 4,
              runSpacing: 4,
              children: [
                if (folderIconByName(_selectedIcon) == null &&
                    _selectedIcon.isNotEmpty)
                  _IconTile(
                    iconName: _selectedIcon,
                    selected: true,
                    onTap: () {},
                  ),
                for (final name in folderPickerIconNames().take(8))
                  _IconTile(
                    iconName: name,
                    selected: name == _selectedIcon,
                    onTap: () => setState(() => _selectedIcon = name),
                  ),
              ],
            ),
            const SizedBox(height: AppSpacing.xl),
            SizedBox(
              height: MediaQuery.of(context).viewInsets.bottom > 0 ? 200 : 24,
            ),
          ],
        ),
      ),
    );

    if (PlatformUI.isDesktop) {
      return SettingsScaffold(
        title: title,
        actions: actions,
        child: Align(alignment: AlignmentDirectional.topCenter, child: body),
      );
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

  Widget _nameField(BuildContext context, AppLocalizations l10n) =>
      TextFormField(
        controller: _nameController,
        cursorColor: context.chroma.accent,
        style: AppTypography.controlLabel.copyWith(
          color: context.chroma.textPrimary,
        ),
        decoration: InputDecoration(
          hintText: l10n.projectNameHint,
          hintStyle: AppTypography.controlValue.copyWith(
            color: context.chroma.textDisabled,
          ),
          filled: true,
          fillColor: context.chroma.surface,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.m,
            vertical: AppSpacing.m,
          ),
          border: _border(context, context.chroma.borderSubtle),
          enabledBorder: _border(context, context.chroma.borderSubtle),
          focusedBorder: _border(context, context.chroma.accent),
          errorBorder: _border(context, context.chroma.danger),
          focusedErrorBorder: _border(context, context.chroma.danger),
          errorStyle: AppTypography.supporting.copyWith(
            color: context.chroma.danger,
          ),
        ),
        validator: (value) {
          if (value == null || value.trim().isEmpty) {
            return l10n.pleaseEnterName;
          }
          if (value.length > 100) return l10n.nameTooLong;
          return null;
        },
        textCapitalization: TextCapitalization.words,
        textInputAction: TextInputAction.done,
        onFieldSubmitted: (_) => _save(),
      );

  OutlineInputBorder _border(BuildContext context, Color color) {
    return OutlineInputBorder(
      borderRadius: BorderRadius.circular(AppRadius.m),
      borderSide: BorderSide(color: color),
    );
  }

  Future<void> _save() async {
    if (_submitting || !(_formKey.currentState?.validate() ?? false)) return;
    final values = {'name': _nameController.text.trim(), 'icon': _selectedIcon};
    final submit = widget.onSubmit;
    if (submit != null) {
      setState(() => _submitting = true);
      try {
        if (!await submit(context, values)) return;
      } finally {
        if (mounted) setState(() => _submitting = false);
      }
    }
    if (mounted) Navigator.pop(context, values);
  }
}

class _FieldLabel extends StatelessWidget {
  const _FieldLabel({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Text(
      label,
      style: AppTypography.compactLabel.copyWith(
        color: context.chroma.textTertiary,
      ),
    );
  }
}

class _IconTile extends StatefulWidget {
  const _IconTile({
    required this.iconName,
    required this.selected,
    required this.onTap,
  });

  final String iconName;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_IconTile> createState() => _IconTileState();
}

class _IconTileState extends State<_IconTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    final bg = selected
        ? context.chroma.accentContainer
        : (_hovered ? context.chroma.surfaceRaised : context.chroma.surface);
    final border = selected
        ? context.chroma.accentBorder
        : (_hovered
              ? context.chroma.borderStrong
              : context.chroma.borderSubtle);
    final fg = selected ? context.chroma.accent : context.chroma.textPrimary;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: widget.onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(AppRadius.m),
            border: Border.all(color: border, width: selected ? 1.5 : 1),
          ),
          child: Center(
            child: folderIconWidget(widget.iconName, size: 22, color: fg),
          ),
        ),
      ),
    );
  }
}

class _SaveButton extends StatelessWidget {
  const _SaveButton({required this.label, required this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    assert(
      label.trim().isNotEmpty,
      'Save button label must not be empty — check the ARB value',
    );
    return Interactive(
      style: InteractiveStyle.cta,
      onTap: onTap,
      semanticLabel: label,
      borderRadius: BorderRadius.circular(AppRadius.s),
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.m,
        vertical: 8,
      ),
      child: Text(
        label,
        style: AppTypography.controlLabel.copyWith(
          color: context.chroma.onAccent,
        ),
      ),
    );
  }
}
