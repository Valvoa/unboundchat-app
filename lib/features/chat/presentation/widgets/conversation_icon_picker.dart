// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/database/database.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/widgets/open_rail/kit/option_card.dart';
import '../../../../shared/widgets/open_rail/kit/sheet_header.dart';
import '../../domain/conversation_icon_choice.dart';
import '../providers/chat_providers.dart';
import 'conversation_icon.dart';

/// Shared phone sheet / desktop dialog body for the AI's exact icon registry.
///
/// The save callback returns true only after storage confirms the write.
/// Failed saves leave the picker open so the user can try again.
class ConversationIconPicker extends ConsumerStatefulWidget {
  const ConversationIconPicker({
    required this.conversation,
    required this.onSelected,
    super.key,
  });

  final Conversation conversation;
  final Future<bool> Function(String? icon) onSelected;

  @override
  ConsumerState<ConversationIconPicker> createState() =>
      _ConversationIconPickerState();
}

class _ConversationIconPickerState
    extends ConsumerState<ConversationIconPicker> {
  bool _saving = false;

  Future<void> _select(String? icon) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final saved = await widget.onSelected(icon);
      if (saved && mounted) Navigator.of(context).pop();
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final live = ref.watch(liveConversationProvider(widget.conversation.id));
    final conversation = live.asData?.value ?? widget.conversation;
    final raw = conversation.emoji;
    final spec = ConversationIconSpec.fromRaw(raw);
    final manual = ConversationIconChoice.isManual(raw);
    final canSelect = !_saving && !conversation.isDeleted;
    // The picker keeps its established window-relative height. The dialog
    // frame is a separate upper bound, including safe areas and the keyboard.
    final window = MediaQuery.of(
      PlatformUI.isDesktop ? Navigator.of(context).context : context,
    );
    final visibleHeight =
        window.size.height -
        (PlatformUI.isDesktop ? window.viewInsets.bottom : 0);
    final frameHeight = PlatformUI.isDesktop
        ? Theme.of(context).dialogTheme.constraints?.maxHeight
        : null;
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: (visibleHeight * .75).clamp(
          0.0,
          frameHeight ?? double.infinity,
        ),
        maxWidth: AppLayout.sheetMaxWidth,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          OpenRailSheetHeader(
            title: l10n.conversationChangeIcon,
            subtitle: conversation.title,
            action: Interactive(
              style: InteractiveStyle.iconGhost,
              size: const Size.square(AppLayout.hitTarget),
              semanticLabel: l10n.cancel,
              onTap: () => Navigator.of(context).pop(),
              child: const Icon(AppIcons.close, size: 20),
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(AppSpacing.l),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  OptionCard(
                    icon: AppIcons.autoAwesome,
                    title: l10n.conversationIconAutomatic,
                    description: l10n.conversationIconAutomaticDescription,
                    selected: !manual,
                    onTap: canSelect ? () => _select(null) : null,
                  ),
                  const SizedBox(height: AppSpacing.l),
                  LayoutBuilder(
                    builder: (context, constraints) => GridView.count(
                      shrinkWrap: true,
                      primary: false,
                      padding: EdgeInsets.zero,
                      physics: const NeverScrollableScrollPhysics(),
                      crossAxisCount:
                          ((constraints.maxWidth + AppSpacing.s) /
                                  (48 + AppSpacing.s))
                              .floor()
                              .clamp(1, phosphorIconNames().length),
                      mainAxisSpacing: AppSpacing.s,
                      crossAxisSpacing: AppSpacing.s,
                      children: [
                        for (final name in phosphorIconNames())
                          _iconTile(
                            name,
                            spec,
                            selected:
                                manual && spec.icon == phosphorIconByName(name),
                            enabled: canSelect,
                            label: l10n.conversationIconName(
                              name.replaceAll('-', '_'),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _iconTile(
    String name,
    ConversationIconSpec spec, {
    required bool selected,
    required bool enabled,
    required String label,
  }) {
    final raw = ConversationIconSpec.encode(name, spec.hue);
    final colors = hueColorsFor(spec.hue);
    return Tooltip(
      message: label,
      excludeFromSemantics: true,
      child: Interactive(
        key: ValueKey('conversation-icon-$name'),
        style: InteractiveStyle.iconGhost,
        borderRadius: AppRadius.rM,
        semanticSelected: selected,
        semanticLabel: label,
        padding: EdgeInsets.zero,
        size: const Size.square(48),
        enabled: enabled,
        onTapAsync: () => _select(raw),
        child: ExcludeSemantics(
          child: Container(
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: colors.background,
              borderRadius: AppRadius.rM,
              border: Border.all(
                color: selected ? context.chroma.accent : colors.border,
                width: selected ? 2 : 1,
              ),
            ),
            child: PhosphorIcon(
              phosphorIconByName(name)!,
              size: 26,
              color: colors.foreground,
              duotoneSecondaryOpacity: .35,
              duotoneSecondaryColor: colors.foreground,
            ),
          ),
        ),
      ),
    );
  }
}
