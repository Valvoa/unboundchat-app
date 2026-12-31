// SPDX-License-Identifier: MIT
// P117 split: Composer pill widgets extracted from chat_input.dart.
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/motion.dart';
import '../../../../../core/config/elevation.dart';
import '../../../../../core/config/platform_ui.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/scenario_keys.dart';
import '../../../../../shared/widgets/open_rail/ambient_motion.dart';
import '../../../../../shared/widgets/pro_badge.dart';

/// Animated group that fades out and collapses when [visible] is false.
class AnimatedButtonGroup extends StatelessWidget {
  final bool visible;
  final List<Widget> children;

  const AnimatedButtonGroup({
    super.key,
    required this.visible,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    final content = visible
        ? Row(mainAxisSize: MainAxisSize.min, children: children)
        : const SizedBox.shrink();
    if (AppMotion.reduce(context)) return content;
    return AnimatedSize(
      duration: AppMotion.med,
      curve: AppMotion.easeInOut,
      alignment: Alignment.centerLeft,
      child: AnimatedOpacity(
        duration: AppMotion.med,
        curve: AppMotion.easeInOut,
        opacity: visible ? 1.0 : 0.0,
        child: content,
      ),
    );
  }
}

/// Icon button styled to fit inside the floating pill
class PillIconButton extends StatefulWidget {
  final IconData icon;
  final Color? iconColor;
  final VoidCallback? onPressed;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final void Function(LongPressStartDetails)? onLongPressStart;
  final void Function(LongPressMoveUpdateDetails)? onLongPressMoveUpdate;
  final VoidCallback? onLongPressEnd;
  final VoidCallback? onLongPressCancel;
  final String? tooltip;
  final String? semanticLabel;
  final String? semanticHint;
  final Key? semanticKey;
  final String? badge;
  final bool showProBadge;

  /// Rotate icon slightly on press (e.g. attachment button)
  final bool rotateOnPress;

  /// When true, paints a violet-soft background + ring to indicate the
  /// button is in an "on" state (e.g. Web search toggled on).
  final bool active;
  final bool isToggle;

  const PillIconButton({
    super.key,
    required this.icon,
    this.onPressed,
    this.onTap,
    this.iconColor,
    this.onLongPress,
    this.onLongPressStart,
    this.onLongPressMoveUpdate,
    this.onLongPressEnd,
    this.onLongPressCancel,
    this.tooltip,
    this.semanticLabel,
    this.semanticHint,
    this.semanticKey,
    this.badge,
    this.showProBadge = false,
    this.rotateOnPress = false,
    this.active = false,
    this.isToggle = false,
  });

  @override
  State<PillIconButton> createState() => _PillIconButtonState();
}

class _PillIconButtonState extends State<PillIconButton> {
  bool _isHovered = false;
  bool _isPressed = false;
  bool _focusHighlight = false;
  LogicalKeyboardKey? _heldKeyboardKey;
  VoidCallback? _keyboardEnd;
  VoidCallback? _keyboardCancel;

  void _cancelKeyboardHold() {
    final cancel = _keyboardCancel;
    _heldKeyboardKey = null;
    _keyboardEnd = null;
    _keyboardCancel = null;
    cancel?.call();
  }

  KeyEventResult _onKeyboardEvent(FocusNode node, KeyEvent event) {
    final held = _heldKeyboardKey;
    if (held != null) {
      if (event is KeyUpEvent && event.logicalKey == held) {
        final end = _keyboardEnd;
        _heldKeyboardKey = null;
        _keyboardEnd = null;
        _keyboardCancel = null;
        end?.call();
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.escape &&
          event is KeyDownEvent) {
        _cancelKeyboardHold();
        return KeyEventResult.handled;
      }
      if (event.logicalKey == held) return KeyEventResult.handled;
    }
    final start = widget.onLongPressStart;
    if (event is! KeyDownEvent ||
        start == null ||
        widget.onLongPressEnd == null ||
        (event.logicalKey != LogicalKeyboardKey.enter &&
            event.logicalKey != LogicalKeyboardKey.numpadEnter &&
            event.logicalKey != LogicalKeyboardKey.space)) {
      return KeyEventResult.ignored;
    }
    _heldKeyboardKey = event.logicalKey;
    _keyboardEnd = widget.onLongPressEnd;
    _keyboardCancel = widget.onLongPressCancel;
    // Holding a key follows the same recorder state machine as holding the
    // pointer; release during permission/start is already joined there.
    start(const LongPressStartDetails());
    return KeyEventResult.handled;
  }

  @override
  void didUpdateWidget(PillIconButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.onLongPressStart == null) _cancelKeyboardHold();
  }

  @override
  void dispose() {
    _cancelKeyboardHold();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isEnabled =
        widget.onPressed != null ||
        widget.onTap != null ||
        widget.onLongPressStart != null;
    // Tool button with a 44-pixel touch target and raised hover accent ink.
    // Tested visually: matches the 'tool' Interactive style. Custom widget
    // here only because we need long-press wiring for the mic button —
    // Interactive has no long-press hook.
    final Color resolvedIconColor;
    if (widget.iconColor != null) {
      resolvedIconColor = widget.iconColor!;
    } else if (!isEnabled) {
      resolvedIconColor = context.chroma.textDisabled;
    } else if (widget.active || _isHovered || _focusHighlight) {
      resolvedIconColor = context.chroma.accentInk;
    } else {
      resolvedIconColor = context.chroma.textSecondary;
    }

    Widget button = MouseRegion(
      onEnter: (_) => setState(() => _isHovered = true),
      onExit: (_) => setState(() => _isHovered = false),
      cursor: isEnabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap ?? widget.onPressed,
        onLongPress: widget.onLongPress,
        onLongPressStart: widget.onLongPressStart,
        onLongPressMoveUpdate: widget.onLongPressMoveUpdate,
        onLongPressEnd: widget.onLongPressEnd != null
            ? (_) => widget.onLongPressEnd!()
            : null,
        onLongPressCancel: widget.onLongPressCancel,
        onTapDown: isEnabled ? (_) => setState(() => _isPressed = true) : null,
        onTapUp: isEnabled ? (_) => setState(() => _isPressed = false) : null,
        onTapCancel: isEnabled
            ? () => setState(() => _isPressed = false)
            : null,
        child: Center(
          child: AnimatedContainer(
            duration: AppMotion.accessible(context, AppMotion.fast),
            curve: AppMotion.easeOut,
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: widget.active
                  ? context.chroma.accentContainer
                  : (_isHovered
                        ? context.chroma.surfaceRaised
                        : Colors.transparent),
              borderRadius: AppRadius.rM,
              border: widget.active || _focusHighlight
                  ? Border.all(
                      color: context.chroma.accentBorder,
                      width: _focusHighlight ? 2 : 1,
                    )
                  : null,
            ),
            child: Stack(
              alignment: Alignment.center,
              children: [
                TweenAnimationBuilder<double>(
                  key: ValueKey(widget.active),
                  tween: Tween(begin: widget.active ? 1.25 : 1, end: 1),
                  duration: AppMotion.accessible(context, AppMotion.slow),
                  curve: AppMotion.easeSpring,
                  builder: (context, value, child) => Transform.scale(
                    scale: _isPressed ? 0.92 : value,
                    child: Transform.rotate(
                      angle: widget.active ? -(value - 1) * .56 : 0,
                      child: child,
                    ),
                  ),
                  child: AnimatedRotation(
                    turns: widget.rotateOnPress && _isPressed ? 0.05 : 0.0,
                    duration: AppMotion.accessible(context, AppMotion.fast),
                    curve: AppMotion.easeOut,
                    child: Icon(
                      widget.icon,
                      color: resolvedIconColor,
                      size: 18,
                    ),
                  ),
                ),
                if (widget.badge != null)
                  PositionedDirectional(
                    top: 0,
                    end: 0,
                    child: Container(
                      padding: const EdgeInsets.all(3),
                      constraints: const BoxConstraints(
                        minWidth: 16,
                        minHeight: 16,
                      ),
                      decoration: BoxDecoration(
                        color: context.chroma.accent,
                        shape: BoxShape.circle,
                      ),
                      child: Text(
                        widget.badge!,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 9,
                          fontWeight: FontWeight.bold,
                          color: context.chroma.onAccent,
                        ),
                      ),
                    ),
                  ),
                if (widget.showProBadge)
                  const PositionedDirectional(
                    end: 2,
                    bottom: 2,
                    child: ProLockIcon(size: 12),
                  ),
              ],
            ),
          ),
        ),
      ),
    );

    button = Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _onKeyboardEvent,
      child: FocusableActionDetector(
        enabled: isEnabled,
        onFocusChange: (focused) {
          if (!focused) _cancelKeyboardHold();
        },
        onShowFocusHighlight: (highlight) {
          if (mounted && highlight != _focusHighlight) {
            setState(() => _focusHighlight = highlight);
          }
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              (widget.onTap ?? widget.onPressed)?.call();
              return null;
            },
          ),
        },
        child: button,
      ),
    );

    button = Semantics(
      key: widget.semanticKey,
      button: true,
      enabled: isEnabled,
      toggled: widget.isToggle ? widget.active : null,
      label: widget.semanticLabel ?? widget.tooltip,
      hint: widget.semanticHint,
      child: button,
    );

    if (widget.tooltip != null && PlatformUI.isDesktop) {
      button = Tooltip(message: widget.tooltip!, child: button);
    }

    return SizedBox.square(
      dimension: PlatformUI.isDesktop ? 40 : 44,
      child: button,
    );
  }
}

/// Text field styled to fit inside the floating pill (no background)
class PillTextField extends StatefulWidget {
  final TextEditingController controller;
  final FocusNode focusNode;
  final bool enabled;
  final bool modelSelected;
  final bool isFocused;
  final String hintText;
  final void Function(String)? onSubmitted;
  final ValueChanged<String>? onChanged;
  final Key? textFieldKey;
  final TapRegionCallback? onTapOutside;
  final List<TextInputFormatter>? inputFormatters;

  const PillTextField({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.enabled,
    required this.modelSelected,
    required this.isFocused,
    required this.hintText,
    this.onSubmitted,
    this.onChanged,
    this.textFieldKey,
    this.onTapOutside,
    this.inputFormatters,
  });

  @override
  State<PillTextField> createState() => _PillTextFieldState();
}

class _PillTextFieldState extends State<PillTextField> {
  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 200),
      child: Semantics(
        textField: true,
        label: widget.hintText,
        child: TextField(
          key: widget.textFieldKey ?? const ValueKey(ScenarioKeys.chatInput),
          controller: widget.controller,
          focusNode: widget.focusNode,
          enabled: widget.enabled,
          maxLines: null,
          inputFormatters: widget.inputFormatters,
          textCapitalization: TextCapitalization.sentences,
          cursorColor: context.chroma.accent,
          cursorWidth: 2,
          style: AppTypography.composerInput.copyWith(
            color: context.chroma.textPrimary,
          ),
          decoration: InputDecoration(
            hintText: widget.hintText,
            hintStyle: TextStyle(
              color: context.chroma.textDisabled,
              fontSize: 16,
            ),
            border: InputBorder.none,
            errorBorder: InputBorder.none,
            focusedErrorBorder: InputBorder.none,
            enabledBorder: InputBorder.none,
            focusedBorder: InputBorder.none,
            filled: false,
            contentPadding: const EdgeInsetsDirectional.fromSTEB(14, 12, 14, 4),
          ),
          onSubmitted: widget.onSubmitted,
          onChanged: (value) {
            AmbientMotion.wake(context);
            widget.onChanged?.call(value);
          },
          onTapOutside: widget.onTapOutside,
        ),
      ),
    );
  }
}

/// Send/Stop button styled for inside the floating pill
class PillSendButton extends StatefulWidget {
  final bool isLoading;
  final bool canSend;
  final VoidCallback onSend;
  final VoidCallback? onStop;

  const PillSendButton({
    super.key,
    required this.isLoading,
    required this.canSend,
    required this.onSend,
    this.onStop,
  });

  @override
  State<PillSendButton> createState() => _PillSendButtonState();
}

class _PillSendButtonState extends State<PillSendButton>
    with TickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<double> _scaleAnimation;
  late AnimationController _sendBounceController;
  late final AnimationController _stopRingController;
  late Animation<double> _sendBounceAnimation;
  bool _isHovered = false;
  bool _isPressed = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: AppMotion.med);

    _scaleAnimation = TweenSequence<double>([
      TweenSequenceItem(tween: Tween(begin: 1.0, end: 0.85), weight: 50),
      TweenSequenceItem(tween: Tween(begin: 0.85, end: 1.0), weight: 50),
    ]).animate(CurvedAnimation(parent: _controller, curve: AppMotion.easeOut));

    // Send bounce: 1.0 → 1.15 → 1.0
    _sendBounceController = AnimationController(
      vsync: this,
      duration: AppMotion.med,
    );
    _stopRingController = AnimationController(
      vsync: this,
      duration: AppMotionFx.stopRing,
    );
    _sendBounceAnimation =
        TweenSequence<double>([
          TweenSequenceItem(tween: Tween(begin: 1.0, end: 1.15), weight: 40),
          TweenSequenceItem(tween: Tween(begin: 1.15, end: 1.0), weight: 60),
        ]).animate(
          CurvedAnimation(
            parent: _sendBounceController,
            curve: AppMotion.easeOut,
          ),
        );

    if (widget.isLoading) {
      _controller.value = 1.0;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppMotion.syncToggle(context, _controller, active: widget.isLoading);
    AppMotion.syncRepeating(
      context,
      _stopRingController,
      active: widget.isLoading,
      restingValue: 0,
    );
    if (AppMotion.reduce(context)) {
      _sendBounceController.stop();
      _sendBounceController.value = 0;
    }
  }

  @override
  void didUpdateWidget(PillSendButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isLoading != oldWidget.isLoading) {
      AppMotion.syncToggle(context, _controller, active: widget.isLoading);
      AppMotion.syncRepeating(
        context,
        _stopRingController,
        active: widget.isLoading,
        restingValue: 0,
      );
    }
  }

  void _triggerSendBounce() {
    if (AppMotion.reduce(context)) return;
    _sendBounceController.forward(from: 0.0);
  }

  @override
  void dispose() {
    _controller.dispose();
    _sendBounceController.dispose();
    _stopRingController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final isActive = widget.isLoading || widget.canSend;

    return AnimatedBuilder(
      animation: Listenable.merge([
        _controller,
        _sendBounceController,
        _stopRingController,
      ]),
      builder: (context, child) {
        return MouseRegion(
          onEnter: (_) => setState(() => _isHovered = true),
          onExit: (_) => setState(() => _isHovered = false),
          cursor: isActive
              ? SystemMouseCursors.click
              : SystemMouseCursors.basic,
          child: GestureDetector(
            onTap: isActive
                ? (widget.isLoading
                      ? widget.onStop
                      : () {
                          _triggerSendBounce();
                          widget.onSend();
                        })
                : null,
            onTapDown: isActive
                ? (_) => setState(() => _isPressed = true)
                : null,
            onTapUp: isActive
                ? (_) => setState(() => _isPressed = false)
                : null,
            onTapCancel: isActive
                ? () => setState(() => _isPressed = false)
                : null,
            child: Semantics(
              key: const ValueKey(ScenarioKeys.chatSendButton),
              button: true,
              label: widget.isLoading ? l10n.stopGenerating : l10n.sendMessage,
              child: Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.center,
                children: [
                  Transform.translate(
                    offset: Offset(0, _isHovered && isActive ? -1 : 0),
                    child: AnimatedContainer(
                      duration: AppMotion.accessible(context, AppMotion.fast),
                      width: 36,
                      height: 36,
                      margin: const EdgeInsets.all(2),
                      decoration: BoxDecoration(
                        gradient: isActive && !widget.isLoading
                            ? context.chroma.accentGradient
                            : null,
                        color: widget.isLoading
                            ? context.chroma.surfaceRaised
                            : isActive
                            ? null
                            : context.chroma.surfaceRaised,
                        borderRadius: AppRadius.rM,
                        boxShadow: isActive && !widget.isLoading
                            ? AppElevation.sendRing(context.chroma)
                            : null,
                      ),
                      child: Transform.scale(
                        scale:
                            (_isPressed
                                ? 0.95
                                : _isHovered && isActive
                                ? 1.03
                                : _scaleAnimation.value) *
                            _sendBounceAnimation.value,
                        child: AnimatedSwitcher(
                          duration: AppMotion.accessible(
                            context,
                            AppMotion.med,
                          ),
                          switchInCurve: AppMotion.easeSpring,
                          transitionBuilder: (child, animation) =>
                              FadeTransition(
                                opacity: animation,
                                child: ScaleTransition(
                                  scale: Tween<double>(
                                    begin: .5,
                                    end: 1,
                                  ).animate(animation),
                                  child: RotationTransition(
                                    turns: Tween<double>(
                                      begin: -1 / 9,
                                      end: 0,
                                    ).animate(animation),
                                    child: child,
                                  ),
                                ),
                              ),
                          child: widget.isLoading
                              ? SizedBox.square(
                                  key: const ValueKey(true),
                                  dimension: 14,
                                  child: Center(
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        color: context.chroma.textPrimary,
                                        borderRadius: BorderRadius.circular(2),
                                      ),
                                      child: const SizedBox.square(
                                        dimension: 11,
                                      ),
                                    ),
                                  ),
                                )
                              : Icon(
                                  AppIcons.arrowUpward,
                                  key: const ValueKey(false),
                                  color: isActive
                                      ? context.chroma.onAccent
                                      : context.chroma.textDisabled,
                                  size: 18,
                                ),
                        ),
                      ),
                    ),
                  ),
                  if (widget.isLoading)
                    IgnorePointer(
                      child: SizedBox.square(
                        dimension: 44,
                        child: CustomPaint(
                          painter: _StopRingPainter(
                            track: context.chroma.accentContainer,
                            accent: context.chroma.accent,
                            turn: _stopRingController.value,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _StopRingPainter extends CustomPainter {
  const _StopRingPainter({
    required this.track,
    required this.accent,
    required this.turn,
  });

  final Color track;
  final Color accent;
  final double turn;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromCircle(
      center: size.center(Offset.zero),
      radius: size.shortestSide / 2 - 2,
    );
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    canvas.drawArc(rect, 0, 2 * math.pi, false, stroke..color = track);
    canvas.drawArc(
      rect,
      -math.pi / 2 + turn * 2 * math.pi,
      math.pi / 2,
      false,
      stroke..color = accent,
    );
  }

  @override
  bool shouldRepaint(_StopRingPainter oldDelegate) =>
      oldDelegate.turn != turn ||
      oldDelegate.track != track ||
      oldDelegate.accent != accent;
}

/// Inline Web search toggle in the composer's tool row. Tapping flips
/// `webSearchEnabledProvider`. Free-tier users see the upgrade sheet
/// instead — same gating as the AddToChatSheet path.
