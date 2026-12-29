// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/motion.dart';
import '../../../../../core/config/platform_ui.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../agent/data/providers/agent_chat_settings_provider.dart';
import '../../../../agent/domain/agent_chat_settings.dart';
import '../../../../agent/presentation/widgets/agent_autonomy_selector.dart';
import '../../../../agent/presentation/widgets/agent_autonomy_sheet.dart';
import '../../providers/chat_providers.dart';

/// Composer pill showing the agent's autonomy mode for this chat.
///
/// Visible for v2 agent turns. It works before the chat has a conversation
/// record: the choice is held as pending composer state and stored as the
/// chat's override on the first agent send.
class AgentAutonomyChip extends ConsumerWidget {
  /// Creates the chip for [conversationId], or for a new chat when null.
  const AgentAutonomyChip({super.key, required this.conversationId});

  /// The chat's conversation id, or null before the chat is created.
  final int? conversationId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final defaults = ref.watch(agentChatSettingsProvider);
    final id = conversationId;
    final mode = id == null
        ? ref.watch(pendingAgentAutonomyProvider) ?? defaults.autonomy
        : AgentChatSettingsOverride.decode(
                ref.watch(conversationProvider(id)).value?.agentSettings,
              ).autonomy ??
              defaults.autonomy;
    final semanticLabel =
        '${l10n.agentAutonomyPermissionsTitle}: ${agentAutonomyLabel(l10n, mode)}';
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: AppMotion.reduce(context) ? 1 : 0, end: 1),
      duration: AppMotion.accessible(context, AppMotion.med),
      curve: AppMotion.easeSpring,
      builder: (context, value, child) => Opacity(
        opacity: value.clamp(0, 1),
        child: Transform.scale(scale: .8 + .2 * value, child: child),
      ),
      child: _ComposerModePill(
        key: const ValueKey('agent.autonomy.chip'),
        icon: agentAutonomyIcon(mode),
        label: agentAutonomyShortLabel(l10n, mode),
        semanticLabel: semanticLabel,
        onTap: () => showAgentAutonomySheet(context, conversationId: id),
      ),
    );
  }
}

/// Autonomy choice beside the composer tools.
class _ComposerModePill extends StatefulWidget {
  const _ComposerModePill({
    super.key,
    required this.icon,
    required this.label,
    required this.semanticLabel,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final String semanticLabel;
  final VoidCallback onTap;

  @override
  State<_ComposerModePill> createState() => _ComposerModePillState();
}

class _ComposerModePillState extends State<_ComposerModePill> {
  bool _hovered = false;
  bool _pressed = false;
  bool _focused = false;

  static final _labelStyle = AppTypography.compactLabel.copyWith(
    fontSize: 12,
    fontWeight: FontWeight.w500,
  );

  /// Whether icon, label and chevron fit in [maxWidth] at the current text
  /// scale. When they do not, the pill keeps its icon and chevron and drops
  /// the label rather than showing a meaningless fragment of it.
  bool _labelFits(BuildContext context, double maxWidth) {
    final painter = TextPainter(
      text: TextSpan(text: widget.label, style: _labelStyle),
      maxLines: 1,
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final width = painter.width;
    painter.dispose();
    const chrome = AppSpacing.m + 13 + 6 + 12 + 6 + 4;
    return width + chrome <= maxWidth;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) => _buildPill(
        context,
        showLabel: _labelFits(context, constraints.maxWidth),
      ),
    );
  }

  Widget _buildPill(BuildContext context, {required bool showLabel}) {
    final chroma = context.chroma;
    final engaged = _hovered || _pressed;
    final foreground = chroma.accentInk;
    Widget pill = FocusableActionDetector(
      mouseCursor: SystemMouseCursors.click,
      onShowHoverHighlight: (value) => setState(() => _hovered = value),
      onShowFocusHighlight: (value) => setState(() => _focused = value),
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            widget.onTap();
            return null;
          },
        ),
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        onTap: widget.onTap,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44, minWidth: 44),
          child: Center(
            widthFactor: 1,
            child: AnimatedScale(
              duration: AppMotion.accessible(context, AppMotion.fast),
              scale: _pressed ? 0.97 : 1,
              child: AnimatedContainer(
                duration: AppMotion.accessible(context, AppMotion.fast),
                curve: AppMotion.easeOut,
                height: 28,
                padding: const EdgeInsetsDirectional.only(start: 10, end: 10),
                decoration: BoxDecoration(
                  color: engaged
                      ? Color.alphaBlend(
                          chroma.accentContainer,
                          chroma.surfaceRaised,
                        )
                      : chroma.accentContainer,
                  borderRadius: AppRadius.rPill,
                  border: _focused
                      ? Border.all(color: chroma.accent, width: 2)
                      : null,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(widget.icon, size: 13, color: foreground),
                    if (showLabel) ...[
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          widget.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: _labelStyle.copyWith(color: foreground),
                        ),
                      ),
                    ],
                    const SizedBox(width: 6),
                    Icon(AppIcons.expandMore, size: 12, color: foreground),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    pill = Semantics(
      button: true,
      label: widget.semanticLabel,
      onTap: widget.onTap,
      child: pill,
    );
    if (PlatformUI.isDesktop) {
      pill = Tooltip(message: widget.semanticLabel, child: pill);
    }
    return pill;
  }
}
