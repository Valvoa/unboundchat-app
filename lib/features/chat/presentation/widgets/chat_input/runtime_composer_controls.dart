// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/motion.dart';
import '../../../../../core/config/platform_ui.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../shared/widgets/open_rail/pixel_fx.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import '../../../../agent/domain/agent_chat_settings.dart';
import '../../providers/chat_providers.dart';
import 'runtime_composer_intent.dart';

/// Whether the chat (or the new chat being composed) is a Private chat.
final runtimePrivateChatProvider = Provider.family<bool, int?>((ref, id) {
  if (id == null) return ref.watch(runtimePendingPrivateChatProvider);
  final raw = ref.watch(conversationProvider(id)).value?.agentSettings;
  return AgentChatSettingsOverride.decode(raw).privateChat == true;
});

/// Stores Private chat on the conversation's synced override, or as pending
/// composer state before the conversation exists.
Future<void> setRuntimePrivateChat(
  WidgetRef ref, {
  required int? conversationId,
  required bool enabled,
}) async {
  if (conversationId == null) {
    ref.read(runtimePendingPrivateChatProvider.notifier).state = enabled;
    return;
  }
  // The sheet that owns [ref] can close during the write.
  final container = ProviderScope.containerOf(ref.context, listen: false);
  final repository = ref.read(conversationRepositoryProvider);
  final conversation = await repository.getConversation(conversationId);
  final current = AgentChatSettingsOverride.decode(conversation?.agentSettings);
  final next = enabled
      ? current.copyWith(privateChat: true)
      : current.copyWith(clearPrivateChat: true);
  await repository.updateAgentSettings(
    conversationId,
    next.isEmpty ? null : jsonEncode(next.toJson()),
  );
  container.invalidate(conversationProvider(conversationId));
}

/// A 36 px composer tool face inside a 44 px target, matching the pill row.
///
/// Used for the plain-path web toggle ([toggled] non-null) and the Private
/// chat indicator ([toggled] null: it opens where the setting lives rather
/// than flipping it, so screen readers do not announce a switch).
class RuntimeComposerToolButton extends StatefulWidget {
  /// Creates a tool button.
  const RuntimeComposerToolButton({
    super.key,
    required this.icon,
    required this.label,
    required this.active,
    required this.onPressed,
    this.toggled,
  });

  /// The glyph shown in the face.
  final IconData icon;

  /// Accessible label and desktop tooltip.
  final String label;

  /// Whether the face shows its accent "on" state.
  final bool active;

  /// Called on tap, Enter or Space; null disables the button.
  final VoidCallback? onPressed;

  /// Toggle state for screen readers, when the button is a toggle.
  final bool? toggled;

  @override
  State<RuntimeComposerToolButton> createState() =>
      _RuntimeComposerToolButtonState();
}

class _RuntimeComposerToolButtonState extends State<RuntimeComposerToolButton> {
  bool _hovered = false;
  bool _focused = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final enabled = widget.onPressed != null;
    final foreground = !enabled
        ? chroma.textDisabled
        : widget.active || _hovered
        ? chroma.accentInk
        : chroma.textSecondary;
    Widget button = FocusableActionDetector(
      enabled: enabled,
      mouseCursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
      onShowHoverHighlight: (value) => setState(() => _hovered = value),
      onShowFocusHighlight: (value) => setState(() => _focused = value),
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            widget.onPressed?.call();
            return null;
          },
        ),
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        onTap: widget.onPressed,
        onTapDown: enabled ? (_) => setState(() => _pressed = true) : null,
        onTapUp: enabled ? (_) => setState(() => _pressed = false) : null,
        onTapCancel: enabled ? () => setState(() => _pressed = false) : null,
        child: SizedBox.square(
          dimension: PlatformUI.isDesktop ? 40 : 44,
          child: Center(
            child: AnimatedContainer(
              duration: AppMotion.accessible(context, AppMotion.fast),
              curve: AppMotion.easeOut,
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: widget.active
                    ? chroma.accentContainer
                    : _hovered && enabled
                    ? chroma.surfaceRaised
                    : Colors.transparent,
                borderRadius: AppRadius.rM,
                border: _focused
                    ? Border.all(color: chroma.accent, width: 2)
                    : widget.active
                    ? Border.all(color: chroma.accentBorder)
                    : null,
              ),
              child: TweenAnimationBuilder<double>(
                key: ValueKey(widget.active),
                tween: Tween(begin: widget.active ? 1.25 : 1, end: 1),
                duration: AppMotion.accessible(context, AppMotion.slow),
                curve: AppMotion.easeSpring,
                builder: (context, value, child) => Transform.scale(
                  scale: _pressed ? .92 : value,
                  child: Transform.rotate(
                    angle: widget.active ? -(value - 1) * .56 : 0,
                    child: child,
                  ),
                ),
                child: Icon(widget.icon, size: 18, color: foreground),
              ),
            ),
          ),
        ),
      ),
    );
    button = Semantics(
      container: true,
      button: true,
      enabled: enabled,
      toggled: widget.toggled,
      label: widget.label,
      onTap: widget.onPressed,
      child: button,
    );
    if (PlatformUI.isDesktop) {
      button = Tooltip(message: widget.label, child: button);
    }
    return button;
  }
}

/// The plain-path web toggle, shown only for models without tool calling.
/// Tool-calling models search through their server tool with no toggle.
class RuntimePlainWebToggle extends ConsumerWidget {
  /// Creates the toggle.
  const RuntimePlainWebToggle({super.key, required this.enabled});

  /// Whether the composer accepts input right now.
  final bool enabled;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final active = ref.watch(runtimePlainWebSearchProvider);
    return RuntimeComposerToolButton(
      key: const ValueKey('runtime-composer-web-toggle'),
      icon: AppIcons.travelExplore,
      label: l10n.webSearch,
      active: active,
      toggled: active,
      onPressed: enabled
          ? () {
              ref.read(runtimePlainWebSearchProvider.notifier).state = !active;
              if (!active) {
                PixelFx.burstAt(
                  context,
                  target: context,
                  spec: PixelBurst.toolOn,
                );
              }
            }
          : null,
    );
  }
}

/// A quiet lock shown only while the chat is private, so the state is never
/// hidden. It opens the "+" sheet, where the switch and its explanation live.
class RuntimePrivateChatIndicator extends ConsumerWidget {
  /// Creates the indicator for [conversationId] (null for a new chat).
  const RuntimePrivateChatIndicator({
    super.key,
    required this.conversationId,
    required this.onOpenSettings,
  });

  /// The chat, or null before it exists.
  final int? conversationId;

  /// Opens the sheet that holds the Private chat switch.
  final VoidCallback? onOpenSettings;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(runtimePrivateChatProvider(conversationId))) {
      return const SizedBox.shrink();
    }
    final l10n = AppLocalizations.of(context)!;
    return RuntimeComposerToolButton(
      key: const ValueKey('runtime-composer-private-indicator'),
      icon: AppIcons.lockOutline,
      label:
          '${l10n.runtimeComposerPrivateChat}: '
          '${l10n.runtimeComposerPrivateChatDescription}',
      active: true,
      onPressed: onOpenSettings,
    );
  }
}

/// The removable chip for a Deep research or skill pick, with Deep research's
/// expectation line beneath it.
class RuntimeComposerIntentChip extends ConsumerWidget {
  /// Creates the chip.
  const RuntimeComposerIntentChip({super.key, required this.enabled});

  /// Whether the chip can be removed right now.
  final bool enabled;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final intent = ref.watch(runtimeComposerIntentProvider);
    final l10n = AppLocalizations.of(context)!;
    final Widget content;
    switch (intent) {
      case null:
        content = const SizedBox.shrink(key: ValueKey('runtime-intent-none'));
      case RuntimeDeepResearchIntent():
        content = _IntentChipBody(
          key: const ValueKey('runtime-intent-deep-research'),
          icon: AppIcons.deepResearch,
          label: l10n.runtimeComposerDeepResearch,
          semanticLabel: l10n.runtimeComposerDeepResearch,
          expectation: l10n.runtimeComposerDeepResearchExpectation,
          enabled: enabled,
        );
      case RuntimeSkillIntent(:final skillName):
        content = _IntentChipBody(
          key: ValueKey('runtime-intent-skill-$skillName'),
          icon: AppIcons.autoAwesome,
          label: skillName,
          semanticLabel: l10n.runtimeComposerSkillLabel(skillName),
          enabled: enabled,
        );
    }
    // Reduced motion shows the chip at once. A zero-length AnimatedSize is
    // not equivalent: a width change while it lays out (a desktop route that
    // hides the sidebar, a window resize) throws in RenderAnimatedSize.
    if (AppMotion.reduce(context)) return content;
    return AnimatedSize(
      duration: AppMotion.fast,
      curve: AppMotion.easeOut,
      alignment: AlignmentDirectional.topStart,
      child: content,
    );
  }
}

class _IntentChipBody extends ConsumerWidget {
  const _IntentChipBody({
    super.key,
    required this.icon,
    required this.label,
    required this.semanticLabel,
    required this.enabled,
    this.expectation,
  });

  final IconData icon;
  final String label;
  final String semanticLabel;
  final String? expectation;
  final bool enabled;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final removeLabel = l10n.runtimeComposerRemoveIntent(label);
    final VoidCallback? onRemove = enabled
        ? () => ref.read(runtimeComposerIntentProvider.notifier).state = null
        : null;
    Widget remove = Semantics(
      container: true,
      button: true,
      enabled: enabled,
      label: removeLabel,
      onTap: onRemove,
      child: ExcludeSemantics(
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            key: const ValueKey('runtime-intent-remove'),
            borderRadius: AppRadius.rM,
            onTap: onRemove,
            child: SizedBox.square(
              dimension: 44,
              child: Icon(AppIcons.close, size: 16, color: chroma.accentInk),
            ),
          ),
        ),
      ),
    );
    if (PlatformUI.isDesktop) {
      remove = Tooltip(message: removeLabel, child: remove);
    }
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.m,
        0,
        AppSpacing.m,
        AppSpacing.xs,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            height: 44,
            child: Stack(
              alignment: AlignmentDirectional.centerStart,
              children: [
                // The 36 px face; its trailing padding leaves room for the
                // 44 px remove target laid over its end.
                Container(
                  height: 36,
                  padding: const EdgeInsetsDirectional.only(
                    start: AppSpacing.m,
                    end: 40,
                  ),
                  decoration: BoxDecoration(
                    color: chroma.accentContainer,
                    borderRadius: AppRadius.rM,
                    border: Border.all(color: chroma.accentBorder),
                  ),
                  child: Semantics(
                    label: semanticLabel,
                    child: ExcludeSemantics(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(icon, size: 16, color: chroma.accentInk),
                          const SizedBox(width: AppSpacing.s),
                          Flexible(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 240),
                              child: Text(
                                label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppTypography.compactLabel.copyWith(
                                  fontWeight: FontWeight.w600,
                                  color: chroma.accentInk,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                PositionedDirectional(
                  end: 0,
                  top: 0,
                  bottom: 0,
                  width: 44,
                  child: remove,
                ),
              ],
            ),
          ),
          if (expectation != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(
                start: AppSpacing.xs,
                bottom: AppSpacing.xs,
              ),
              child: Text(
                expectation!,
                style: AppTypography.supporting.copyWith(
                  color: chroma.textSecondary,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// "+" sheet row that sends the next message as Deep research.
class RuntimeDeepResearchAction extends StatelessWidget {
  /// Creates the row; [onSelected] runs after the sheet closes.
  const RuntimeDeepResearchAction({super.key, required this.onSelected});

  /// Arms Deep research for the next send.
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return _SheetRow(
      key: const ValueKey('runtime-sheet-deep-research'),
      icon: AppIcons.deepResearch,
      title: l10n.runtimeComposerDeepResearch,
      subtitle: l10n.runtimeComposerDeepResearchExpectation,
      onTap: () {
        Navigator.pop(context);
        onSelected();
      },
    );
  }
}

/// "+" sheet switch for Private chat: no memory is used or saved.
class RuntimePrivateChatSwitchRow extends ConsumerStatefulWidget {
  /// Creates the switch for [conversationId] (null for a new chat).
  const RuntimePrivateChatSwitchRow({
    super.key,
    required this.conversationId,
    this.shownUntilRead = false,
  });

  /// The chat, or null before it exists.
  final int? conversationId;

  /// What the disabled switch shows until the chat's stored value is read.
  final bool shownUntilRead;

  @override
  ConsumerState<RuntimePrivateChatSwitchRow> createState() =>
      _RuntimePrivateChatSwitchRowState();
}

class _RuntimePrivateChatSwitchRowState
    extends ConsumerState<RuntimePrivateChatSwitchRow> {
  bool _saving = false;

  /// What the row showed when the current touch began: a tap reverses that.
  ({int pointer, bool shown})? _touch;

  // The tap callback runs later in the dispatch of this same event.
  void _endTouch(PointerEvent event) => Future.microtask(() {
    if (mounted && _touch?.pointer == event.pointer) {
      setState(() => _touch = null); // The row may have to lock now.
    }
  });

  Future<void> _toggle(bool current) {
    final shown = _touch?.shown ?? current;
    _touch = null; // One touch decides once.
    return _set(!shown);
  }

  Future<void> _set(bool enabled) async {
    if (_saving) return;
    final l10n = AppLocalizations.of(context)!;
    setState(() => _saving = true);
    try {
      await setRuntimePrivateChat(
        ref,
        conversationId: widget.conversationId,
        enabled: enabled,
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeComposerPrivateChatFailed,
        fields: {'errorRuntimeType': LogValue.errorType(error)},
        error: error,
        stackTrace: stackTrace,
      );
      if (mounted) {
        AppFeedback.error(context, l10n.failedToSave(l10n.unknownError));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final private = ref.watch(
      runtimePrivateChatProvider(widget.conversationId),
    );
    final id = widget.conversationId;
    final chat = id == null ? null : ref.watch(conversationProvider(id));
    final unread = chat != null && !chat.hasValue && !chat.hasError;
    // A touch that began on the available row may still finish.
    final locked = unread && _touch == null;
    // Apple's adaptive switch dims itself.
    const apple = {TargetPlatform.iOS, TargetPlatform.macOS};
    final dim = locked && !apple.contains(Theme.of(context).platform);
    final row = MergeSemantics(
      child: _SheetRow(
        key: const ValueKey('runtime-sheet-private-chat'),
        icon: AppIcons.lockOutline,
        title: l10n.runtimeComposerPrivateChat,
        subtitle: l10n.runtimeComposerPrivateChatDescription,
        onTap: _saving || locked ? null : () => _toggle(private),
        trailing: Opacity(
          opacity: dim ? .5 : 1,
          child: Switch.adaptive(
            key: ValueKey(locked), // Drops a drag begun while disabled.
            value: unread ? widget.shownUntilRead : private,
            onChanged: _saving || locked ? null : (_) => _toggle(private),
          ),
        ),
      ),
    );
    return Listener(
      onPointerDown: (e) {
        if (_saving || unread || e.buttons != kPrimaryButton) return;
        _touch ??= (pointer: e.pointer, shown: private);
      },
      onPointerUp: _endTouch,
      onPointerCancel: _endTouch,
      child: row,
    );
  }
}

/// A full-width sheet row: icon, title, supporting line, optional trailing.
class _SheetRow extends StatelessWidget {
  const _SheetRow({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.trailing,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback? onTap;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        borderRadius: AppRadius.rM,
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.xs,
              vertical: AppSpacing.s,
            ),
            child: Row(
              children: [
                Icon(icon, size: 22, color: chroma.textPrimary),
                const SizedBox(width: AppSpacing.m),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        style: AppTypography.controlLabel.copyWith(
                          color: chroma.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: AppTypography.supporting.copyWith(
                          color: chroma.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                if (trailing != null) ...[
                  const SizedBox(width: AppSpacing.s),
                  trailing!,
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
