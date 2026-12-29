// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../config/app_chroma.dart';
import '../config/elevation.dart';
import '../config/motion.dart';
import '../config/open_rail_tokens.dart';
import '../config/platform_ui.dart';
import '../config/spacing.dart';
import '../../shared/widgets/open_rail/rail_indicator.dart';

/// Visual style preset for [Interactive].
///
/// Each style resolves resting, hover, pressed, active, and focused visuals
/// from the semantic surface and motion tokens.
enum InteractiveStyle {
  /// 40×40 icon button. Secondary → primary text on hover; scales on press.
  icon,

  /// Transparent ghost icon button. Secondary text → accent on hover.
  iconGhost,

  /// 36×36 composer tool button. Secondary text → accent with a small lift.
  tool,

  /// 36×36 accent-gradient send button with a restrained glow.
  primary,

  /// Filter chip. Surface + subtle border → accent border on hover.
  pill,

  /// Equal-width choice in a segmented group.
  segmented,

  /// Conversation row. Transparent → surface + 3px accent rail on hover.
  row,

  /// Drawer folder item. Padding shifts 12 → 16 with an accent rail.
  @Deprecated('Use InteractiveStyle.filter')
  folder,

  /// Alias for the folder filter style.
  filter,

  /// Settings list row with a rail on hover.
  settingsRow,

  /// Compact overlay menu action.
  menuItem,

  /// Keypad key.
  pinKey,

  /// Quiet secondary call to action.
  ctaSecondary,

  /// Primary dialog action.
  dialogPrimary,

  /// Ghost dialog action.
  dialogGhost,

  /// Destructive dialog action.
  dialogDanger,

  /// Empty-state suggestion card. translateY(-2) + radial bloom + glow.
  suggestion,

  /// Subscription plan card. Small lift + accent border on hover.
  plan,

  /// Selected subscription plan with a full accent ring and glow.
  selectedPlan,

  /// Full-width accent-gradient call to action.
  cta,

  /// "+ New chat" accent-container pill. Icon rotates on hover.
  newChat,

  /// Small action link. Tertiary text → accent on hover.
  action,

  /// Citation chip. Surface + subtle border → accent border + lift.
  citation,

  /// Model picker row. Same shape as conversation row.
  modelRow,

  /// Search field. Accent border on hover and a 4px focus ring.
  search,
}

/// Live state of an [Interactive], exposed to optional builders so children
/// can react (e.g., rotate an icon on hover, scale a leading tile).
@immutable
class InteractiveState {
  final bool hovered;
  final bool pressed;
  final bool active;
  final bool focused;

  /// Whether an async tap handler is currently in flight.
  ///
  /// Busy is deliberately separate from [isEngaged]: engagement drives
  /// hover/press styling, while busy renders as non-interactive.
  final bool busy;

  const InteractiveState({
    required this.hovered,
    required this.pressed,
    required this.active,
    required this.focused,
    required this.busy,
  });

  /// Whether hover, press, active, or focus styling is engaged.
  ///
  /// [busy] is intentionally excluded because it is a separate interaction
  /// axis and must not activate hover/press styling.
  bool get isEngaged => hovered || pressed || active || focused;
}

/// Builder signature for children that need to react to [InteractiveState].
typedef InteractiveBuilder =
    Widget Function(
      BuildContext context,
      InteractiveState state,
      Widget? child,
    );

/// Reusable hover-press wrapper for the interaction system.
///
/// One widget, many styles. Replaces ad-hoc `MouseRegion` + `GestureDetector`
/// + `AnimatedContainer` glue across the codebase.
///
/// **Behavior**:
/// - Suppresses the default Material ripple (intentional, for the editorial
///   look).
/// - Animates background, border, shadow, scale, translateY and brightness
///   per the [InteractiveStyle] spec.
/// - Hover applies on desktop only (gated via [PlatformUI.isDesktop]).
/// - Mobile press is driven by `onTapDown` / `onTapUp`.
/// - Respects [AppMotion.reduce] — drops transforms and shadows when the user
///   requests reduced motion.
class Interactive extends StatefulWidget {
  /// Static child. Mutually exclusive with [builder] in practice (one of the
  /// two must be non-null).
  final Widget? child;

  /// State-aware builder. Use when the child needs to react to hover/press
  /// (e.g., the new-chat `+` rotation, suggestion icon scale-and-rotate).
  final InteractiveBuilder? builder;

  /// Tap handler. If null, the widget renders as non-interactive (no hover
  /// cursor, no press feedback) but still respects [active] / [focused]
  /// styling — useful for "container" styles like [InteractiveStyle.search].
  final VoidCallback? onTap;

  /// Async tap handler. While the returned future is pending the widget is
  /// non-interactive, renders with the same reduced opacity as a disabled
  /// control, and reports [InteractiveState.busy] to [builder].
  ///
  /// Errors are NOT caught here - they propagate. Swallowing an error inside a
  /// shared interaction primitive would manufacture exactly the silent failure
  /// this work exists to remove.
  ///
  /// Note where they propagate TO: the widget starts the future but does not
  /// await it, so there is no caller to receive the error. It surfaces as an
  /// unhandled async error in the ambient [Zone] and reaches the app's error
  /// reporter — which means it is recorded, but the user sees only the busy
  /// state end. **Prefer wrapping the body in `runGuardedAction`**
  /// (`lib/shared/utils/guarded_action.dart`), which bounds the call, shows a
  /// visible failure, and emits one structured log line. Use a bare
  /// [onTapAsync] only when the callee already handles its own failure.
  final Future<void> Function()? onTapAsync;

  /// The visual preset.
  final InteractiveStyle style;

  /// Active/selected state — drives a different resting visual on supported
  /// styles (`pill`, `tool`, `plan`, `folder`).
  final bool active;

  /// Focused state — only meaningful for [InteractiveStyle.search]; the
  /// caller wires this from a `FocusNode.hasFocus` listenable.
  final bool focused;

  /// Disabled — drops opacity to 0.5 and ignores hover/press.
  final bool enabled;

  /// Override the spec's borderRadius (rare).
  final BorderRadius? borderRadius;

  /// Override the spec's padding (rare).
  final EdgeInsetsGeometry? padding;

  /// Optional override of the spec's intrinsic size.
  final Size? size;

  /// Semantics label.
  final String? semanticLabel;

  /// Optional expansion state announced by assistive technologies.
  final bool? semanticExpanded;

  /// Focus supplied by a parent that swaps equivalent controls.
  final FocusNode? focusNode;

  /// Optional selected state announced by assistive technologies.
  final bool? semanticSelected;

  /// Keeps a row's selected tint visible through hover and press fills.
  final bool rowSelected;

  const Interactive({
    super.key,
    this.child,
    this.builder,
    this.onTap,
    this.onTapAsync,
    this.style = InteractiveStyle.icon,
    this.active = false,
    this.focused = false,
    this.enabled = true,
    this.borderRadius,
    this.padding,
    this.size,
    this.semanticLabel,
    this.semanticSelected,
    this.semanticExpanded,
    this.focusNode,
    this.rowSelected = false,
  }) : assert(
         onTap == null || onTapAsync == null,
         '`onTap` and `onTapAsync` are mutually exclusive',
       ),
       assert(
         child != null || builder != null,
         'Interactive requires either `child` or `builder`',
       );

  @override
  State<Interactive> createState() => _InteractiveState();
}

class _InteractiveState extends State<Interactive> {
  bool _hovered = false;
  bool _pressed = false;
  bool _busy = false;
  bool _focusHighlight = false;

  void _setHover(bool v) {
    if (!widget.enabled || _busy) return;
    if (_hovered != v) setState(() => _hovered = v);
  }

  void _setPress(bool v) {
    if (!widget.enabled || _busy) return;
    if (_pressed != v) setState(() => _pressed = v);
  }

  void _invokeAsyncTap(Future<void> Function() handler) {
    if (!widget.enabled || _busy) return;

    setState(() => _busy = true);
    Future<void>.sync(handler).whenComplete(() {
      if (mounted) setState(() => _busy = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = AppMotion.reduce(context);
    final chroma = context.chroma;
    final state = InteractiveState(
      hovered: _hovered && widget.enabled && !_busy,
      pressed: _pressed && widget.enabled && !_busy,
      active: widget.active,
      focused: widget.focused || _focusHighlight,
      busy: _busy,
    );

    final spec = _SpecResolver.resolve(
      widget.style,
      state,
      chroma,
      rowSelected: widget.rowSelected,
    );
    final padding = widget.padding ?? spec.padding;
    final radius = widget.borderRadius ?? spec.borderRadius;
    final size = widget.size ?? spec.size;

    Widget inner = widget.builder != null
        ? widget.builder!(context, state, widget.child)
        : widget.child!;

    // Lerp child foreground color smoothly.
    inner = TweenAnimationBuilder<Color?>(
      duration: reduceMotion ? Duration.zero : AppMotion.fast,
      curve: AppMotion.easeOut,
      tween: ColorTween(end: spec.foreground),
      builder: (_, color, child) {
        final fg = color ?? spec.foreground;
        return IconTheme.merge(
          data: IconThemeData(color: fg),
          child: DefaultTextStyle.merge(
            style: TextStyle(color: fg),
            child: child!,
          ),
        );
      },
      child: inner,
    );

    // Padded inner.
    final padded = Padding(padding: padding, child: inner);

    // Animated background container — color, border, gradient, shadows.
    Widget container = AnimatedContainer(
      duration: reduceMotion ? Duration.zero : AppMotion.med,
      curve: AppMotion.easeOut,
      width: size?.width,
      height: size?.height,
      decoration: _withRadius(spec.decoration, radius).copyWith(
        boxShadow: _focusHighlight
            ? [
                ...?spec.decoration.boxShadow,
                BoxShadow(color: chroma.accentBorder, spreadRadius: 3),
                BoxShadow(color: chroma.canvas, spreadRadius: 1),
              ]
            : spec.decoration.boxShadow,
      ),
      alignment: spec.alignment,
      child: padded,
    );

    // Stack overlays for the logical start rail and radial bloom.
    if (spec.hasRadialBloom || spec.hasLeftRail) {
      container = Stack(
        clipBehavior: Clip.hardEdge,
        children: [
          container,
          if (spec.hasRadialBloom)
            Positioned.fill(
              child: IgnorePointer(
                child: AnimatedOpacity(
                  duration: reduceMotion ? Duration.zero : AppMotion.med,
                  opacity: state.hovered ? 1.0 : 0.0,
                  child: ClipRRect(
                    borderRadius: radius,
                    child: _RadialBloom(chroma: chroma),
                  ),
                ),
              ),
            ),
          if (spec.hasLeftRail)
            RailIndicator(
              active: state.hovered || state.active,
              start: spec.leftRailOffset,
              inset: spec.leftRailInset,
              spark:
                  state.active &&
                  (widget.style == InteractiveStyle.row ||
                      widget.style == InteractiveStyle.modelRow),
            ),
        ],
      );

      if (size != null) {
        container = SizedBox.fromSize(size: size, child: container);
      }
    }

    // Translate + scale transforms.
    final targetScale = state.pressed
        ? spec.pressedScale
        : (state.hovered ? spec.hoverScale : 1.0);
    final targetTy = state.pressed
        ? spec.pressedTranslateY
        : (state.hovered ? spec.hoverTranslateY : 0.0);

    final transformDuration = reduceMotion ? Duration.zero : AppMotion.med;

    Widget transformed = TweenAnimationBuilder<double>(
      duration: transformDuration,
      curve: state.hovered ? AppMotion.easeSpring : AppMotion.easeOut,
      tween: Tween<double>(begin: 1.0, end: targetScale),
      builder: (_, scale, child) {
        return TweenAnimationBuilder<double>(
          duration: transformDuration,
          curve: AppMotion.easeOut,
          tween: Tween<double>(begin: 0.0, end: targetTy),
          builder: (_, ty, gchild) {
            return Transform.translate(
              offset: Offset(0, ty),
              child: Transform.scale(scale: scale, child: gchild),
            );
          },
          child: child,
        );
      },
      child: container,
    );

    // Brightness filter (for primary / cta / send press feedback).
    if (spec.allowBrightnessFilter && !reduceMotion) {
      final brightness = state.pressed ? 0.92 : (state.hovered ? 1.06 : 1.0);
      if (brightness != 1.0) {
        transformed = ColorFiltered(
          colorFilter: _brightnessMatrix(brightness),
          child: transformed,
        );
      }
    }

    // Gestures.
    final handler = widget.onTap ?? widget.onTapAsync;
    final tappable = widget.enabled && !_busy && handler != null;
    Widget result = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: tappable ? (_) => _setPress(true) : null,
      onTapUp: !tappable
          ? null
          : widget.onTap != null
          ? (_) {
              _setPress(false);
              widget.onTap!.call();
            }
          : (_) {
              _setPress(false);
              _invokeAsyncTap(widget.onTapAsync!);
            },
      onTapCancel: tappable ? () => _setPress(false) : null,
      child: transformed,
    );

    // Mouse hover (desktop only).
    if (PlatformUI.isDesktop) {
      result = MouseRegion(
        cursor: tappable ? SystemMouseCursors.click : MouseCursor.defer,
        onEnter: (_) => _setHover(true),
        onExit: (_) => _setHover(false),
        child: result,
      );
    }

    if (!widget.enabled || _busy) {
      result = Opacity(opacity: 0.5, child: result);
    }

    // Focus sits inside the labelled semantics so screen readers still see
    // one button node carrying the label, the tap action and focusability.
    result = FocusableActionDetector(
      focusNode: widget.focusNode,
      enabled: tappable,
      onShowFocusHighlight: (value) {
        if (_focusHighlight != value) {
          setState(() => _focusHighlight = value);
        }
      },
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            if (widget.onTap != null) {
              widget.onTap!.call();
            } else if (widget.onTapAsync != null) {
              _invokeAsyncTap(widget.onTapAsync!);
            }
            return null;
          },
        ),
      },
      child: result,
    );

    if (widget.semanticLabel != null) {
      result = Semantics(
        label: widget.semanticLabel,
        button: handler != null,
        enabled: widget.enabled && !_busy,
        selected: widget.semanticSelected,
        expanded: widget.semanticExpanded,
        child: result,
      );
    }

    return result;
  }
}

ColorFilter _brightnessMatrix(double b) {
  return ColorFilter.matrix(<double>[
    b, 0, 0, 0, 0, //
    0, b, 0, 0, 0, //
    0, 0, b, 0, 0, //
    0, 0, 0, 1, 0, //
  ]);
}

/// Radial accent-soft bloom from the top-left corner — used inside the
/// suggestion card hover state.
class _RadialBloom extends StatelessWidget {
  final AppChroma chroma;

  const _RadialBloom({required this.chroma});

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: RadialGradient(
          center: const Alignment(-1, -1),
          radius: 1.2,
          colors: [chroma.accentContainer, chroma.accent.withValues(alpha: 0)],
          stops: const [0.0, 0.6],
        ),
      ),
    );
  }
}

/// Per-state visual spec returned by [_SpecResolver].
@immutable
class _Spec {
  final EdgeInsetsGeometry padding;
  final BorderRadius borderRadius;
  final BoxDecoration decoration;
  final Color foreground;
  final Size? size;
  final AlignmentGeometry? alignment;
  final double hoverScale;
  final double hoverTranslateY;
  final double pressedScale;
  final double pressedTranslateY;
  final bool allowBrightnessFilter;
  final bool hasLeftRail;
  final double leftRailOffset;
  final double leftRailInset;
  final bool hasRadialBloom;

  const _Spec({
    required this.padding,
    required this.borderRadius,
    required this.decoration,
    required this.foreground,
    this.size,
    this.alignment,
    this.hoverScale = 1.0,
    this.hoverTranslateY = 0.0,
    this.pressedScale = 1.0,
    this.pressedTranslateY = 0.0,
    this.allowBrightnessFilter = false,
    this.hasLeftRail = false,
    this.leftRailOffset = 0,
    this.leftRailInset = 8,
    this.hasRadialBloom = false,
  });
}

/// Resolves [InteractiveStyle] + [InteractiveState] into a concrete [_Spec].
abstract final class _SpecResolver {
  _SpecResolver._();

  static _Spec resolve(
    InteractiveStyle style,
    InteractiveState s,
    AppChroma c, {
    bool rowSelected = false,
  }) {
    switch (style) {
      case InteractiveStyle.icon:
        return _icon(s, c);
      case InteractiveStyle.iconGhost:
        return _iconGhost(s, c);
      case InteractiveStyle.tool:
        return _tool(s, c);
      case InteractiveStyle.primary:
        return _primary(s, c);
      case InteractiveStyle.pill:
        return _pill(s, c);
      case InteractiveStyle.segmented:
        return _segmented(s, c);
      case InteractiveStyle.row:
        return _row(s, c, selected: rowSelected);
      case InteractiveStyle.folder:
      case InteractiveStyle.filter:
        return _folder(s, c);
      case InteractiveStyle.settingsRow:
        return _settingsRow(s, c);
      case InteractiveStyle.menuItem:
        return _menuItem(s, c);
      case InteractiveStyle.pinKey:
        return _pinKey(s, c);
      case InteractiveStyle.ctaSecondary:
        return _ctaSecondary(s, c);
      case InteractiveStyle.dialogPrimary:
        return _dialogButton(s, c, danger: false);
      case InteractiveStyle.dialogGhost:
        return _dialogGhost(s, c);
      case InteractiveStyle.dialogDanger:
        return _dialogButton(s, c, danger: true);
      case InteractiveStyle.suggestion:
        return _suggestion(s, c);
      case InteractiveStyle.plan:
        return _plan(s, c);
      case InteractiveStyle.selectedPlan:
        return _selectedPlan(s, c);
      case InteractiveStyle.cta:
        return _cta(s, c);
      case InteractiveStyle.newChat:
        return _newChat(s, c);
      case InteractiveStyle.action:
        return _action(s, c);
      case InteractiveStyle.citation:
        return _citation(s, c);
      case InteractiveStyle.modelRow:
        return _modelRow(s, c);
      case InteractiveStyle.search:
        return _search(s, c);
    }
  }

  // ============ Icon button (40 desktop, 44 touch) ============

  static _Spec _icon(InteractiveState s, AppChroma c) {
    final showBg = s.hovered;
    return _Spec(
      padding: EdgeInsets.zero,
      borderRadius: BorderRadius.circular(12),
      size: Size.square(PlatformUI.isDesktop ? 40 : 44),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: showBg ? c.surface : Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: showBg ? c.borderSubtle : Colors.transparent,
          width: 1,
        ),
      ),
      foreground: s.hovered ? c.textPrimary : c.textSecondary,
      pressedScale: AppPressScale.icon,
    );
  }

  static _Spec _iconGhost(InteractiveState s, AppChroma c) {
    return _Spec(
      padding: EdgeInsets.zero,
      borderRadius: BorderRadius.circular(12),
      size: Size.square(PlatformUI.isDesktop ? 40 : 44),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: s.hovered ? c.accentContainer : Colors.transparent,
        borderRadius: BorderRadius.circular(12),
      ),
      foreground: s.hovered ? c.accentInk : c.textSecondary,
      pressedScale: AppPressScale.icon,
    );
  }

  // ============ Tool button (composer, 36×36) ============

  static _Spec _tool(InteractiveState s, AppChroma c) {
    if (s.active) {
      return _Spec(
        padding: EdgeInsets.zero,
        borderRadius: BorderRadius.circular(12),
        size: const Size(36, 36),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: s.hovered ? c.accentContainerStrong : c.accentContainer,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: c.accentBorder, width: 1),
        ),
        foreground: c.accentInk,
        pressedScale: AppPressScale.tool,
      );
    }
    return _Spec(
      padding: EdgeInsets.zero,
      borderRadius: BorderRadius.circular(12),
      size: const Size(36, 36),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: s.hovered ? c.surfaceRaised : Colors.transparent,
        borderRadius: BorderRadius.circular(12),
      ),
      foreground: s.hovered ? c.accentInk : c.textSecondary,
      hoverTranslateY: -1,
      pressedScale: AppPressScale.tool,
    );
  }

  // ============ Primary send button (36×36, accent gradient) ============

  static _Spec _primary(InteractiveState s, AppChroma c) {
    return _Spec(
      padding: EdgeInsets.zero,
      borderRadius: BorderRadius.circular(12),
      size: const Size(36, 36),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        gradient: c.accentGradient,
        borderRadius: BorderRadius.circular(12),
        boxShadow: [...AppElevation.sendRing(c), ...AppElevation.accentGlow(c)],
      ),
      foreground: c.onAccent,
      hoverTranslateY: -1,
      hoverScale: 1.03,
      pressedScale: AppPressScale.send,
      allowBrightnessFilter: true,
    );
  }

  // ============ Filter pill ============

  static _Spec _pill(InteractiveState s, AppChroma c) {
    if (s.active) {
      return _Spec(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        borderRadius: AppRadius.rPill,
        decoration: BoxDecoration(
          color: c.accentContainer,
          borderRadius: AppRadius.rPill,
          border: Border.all(color: c.accentBorder, width: 1),
          boxShadow: AppElevation.pillOnGlow(c),
        ),
        foreground: c.accentInk,
        pressedScale: AppPressScale.pill,
        pressedTranslateY: 1,
        allowBrightnessFilter: true,
      );
    }
    return _Spec(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      borderRadius: AppRadius.rPill,
      decoration: BoxDecoration(
        color: s.hovered ? c.surfaceRaised : c.surface,
        borderRadius: AppRadius.rPill,
        border: Border.all(
          color: s.hovered ? c.accentBorder : c.borderSubtle,
          width: 1,
        ),
      ),
      foreground: s.hovered ? c.accentInk : c.textSecondary,
      hoverTranslateY: -1,
      pressedScale: AppPressScale.pill,
      pressedTranslateY: 1,
      allowBrightnessFilter: true,
    );
  }

  static _Spec _segmented(InteractiveState s, AppChroma c) => _Spec(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    borderRadius: AppRadius.rM,
    decoration: BoxDecoration(
      color: s.active ? c.accentContainer : c.surface,
      borderRadius: AppRadius.rM,
      border: Border.all(color: s.active ? c.accentBorder : c.borderSubtle),
    ),
    foreground: s.active ? c.accentInk : c.textSecondary,
    pressedScale: AppPressScale.segmented,
  );

  static _Spec _settingsRow(InteractiveState s, AppChroma c) => _Spec(
    padding: const EdgeInsetsDirectional.fromSTEB(16, 12, 16, 12),
    borderRadius: BorderRadius.zero,
    decoration: BoxDecoration(
      color: s.pressed
          ? c.surfaceInteractive
          : s.hovered
          ? c.surfaceRaised
          : Colors.transparent,
    ),
    foreground: c.textPrimary,
    hasLeftRail: true,
    pressedScale: AppPressScale.row,
  );

  static _Spec _menuItem(InteractiveState s, AppChroma c) => _Spec(
    padding: const EdgeInsetsDirectional.fromSTEB(16, 11, 16, 11),
    borderRadius: AppRadius.rS,
    decoration: BoxDecoration(
      color: s.pressed
          ? c.surfaceInteractive
          : s.hovered
          ? c.surfaceRaised
          : Colors.transparent,
      borderRadius: AppRadius.rS,
    ),
    foreground: c.textPrimary,
    pressedScale: AppPressScale.menuItem,
  );

  static _Spec _pinKey(InteractiveState s, AppChroma c) => _Spec(
    padding: const EdgeInsets.all(12),
    borderRadius: AppRadius.rS,
    decoration: BoxDecoration(
      color: s.hovered ? c.surfaceInteractive : c.surfaceRaised,
      borderRadius: AppRadius.rS,
      border: Border.all(color: c.borderSubtle),
    ),
    foreground: c.textPrimary,
    pressedScale: AppPressScale.pinKey,
  );

  static _Spec _ctaSecondary(InteractiveState s, AppChroma c) => _Spec(
    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
    borderRadius: AppRadius.rM,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: s.hovered ? c.surfaceInteractive : c.surfaceRaised,
      borderRadius: AppRadius.rM,
      border: Border.all(color: c.borderStrong),
    ),
    foreground: c.textPrimary,
    pressedScale: AppPressScale.cta,
  );

  static _Spec _dialogButton(
    InteractiveState s,
    AppChroma c, {
    required bool danger,
  }) => _Spec(
    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
    borderRadius: AppRadius.rS,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      gradient: danger ? c.dangerGradient : c.accentGradient,
      borderRadius: AppRadius.rS,
    ),
    foreground: danger ? c.canvas : c.onAccent,
    pressedScale: AppPressScale.dialogButton,
  );

  static _Spec _dialogGhost(InteractiveState s, AppChroma c) => _Spec(
    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
    borderRadius: AppRadius.rS,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: s.hovered ? c.surfaceRaised : Colors.transparent,
      borderRadius: AppRadius.rS,
    ),
    foreground: s.hovered ? c.textPrimary : c.textSecondary,
    pressedScale: AppPressScale.dialogButton,
  );

  // ============ Conversation row ============

  static _Spec _row(InteractiveState s, AppChroma c, {bool selected = false}) {
    // A selected row paints its tint outside Interactive; no fill covers it.
    final Color bg;
    if (selected) {
      bg = Colors.transparent;
    } else if (s.pressed) {
      bg = c.surfaceRaised;
    } else if (s.hovered || s.active) {
      bg = c.surface;
    } else {
      bg = Colors.transparent;
    }
    return _Spec(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      borderRadius: BorderRadius.zero,
      decoration: BoxDecoration(
        color: bg,
        border: Border(bottom: BorderSide(color: c.borderSubtle, width: 1)),
      ),
      foreground: s.hovered ? c.accentInk : c.textPrimary,
      hasLeftRail: true,
      leftRailOffset: 0,
      leftRailInset: 8,
      pressedScale: AppPressScale.row,
      pressedTranslateY: 1,
      allowBrightnessFilter: true,
    );
  }

  // ============ Drawer folder item ============

  static _Spec _folder(InteractiveState s, AppChroma c) {
    final paddingStart = (s.hovered || s.active) ? 16.0 : 12.0;
    return _Spec(
      padding: EdgeInsetsDirectional.fromSTEB(paddingStart, 8, 12, 8),
      size: PlatformUI.isDesktop ? null : const Size(double.infinity, 44),
      borderRadius: AppRadius.rS,
      decoration: BoxDecoration(
        color: s.active
            ? c.accentContainer
            : (s.hovered ? c.surface : Colors.transparent),
        borderRadius: AppRadius.rS,
      ),
      foreground: (s.active || s.hovered)
          ? (s.active ? c.accentInk : c.textPrimary)
          : c.textSecondary,
      hasLeftRail: true,
      leftRailOffset: 4,
      leftRailInset: 6,
      pressedScale: AppPressScale.filter,
      pressedTranslateY: 1,
      allowBrightnessFilter: true,
    );
  }

  // ============ Empty-state suggestion card ============

  static _Spec _suggestion(InteractiveState s, AppChroma c) {
    return _Spec(
      padding: const EdgeInsets.all(14),
      borderRadius: AppRadius.rM,
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: AppRadius.rM,
        border: Border.all(
          color: s.hovered ? c.accentBorder : c.borderSubtle,
          width: 1,
        ),
        boxShadow: s.hovered ? AppElevation.accentGlow(c) : const [],
      ),
      foreground: c.textPrimary,
      hoverTranslateY: -2,
      pressedScale: AppPressScale.cta,
      allowBrightnessFilter: true,
      hasRadialBloom: true,
    );
  }

  // ============ Plan card ============

  static _Spec _plan(InteractiveState s, AppChroma c) {
    if (s.active) {
      return _Spec(
        padding: const EdgeInsets.all(14),
        borderRadius: AppRadius.rM,
        decoration: BoxDecoration(
          color: Color.alphaBlend(c.accentContainer, c.surface),
          borderRadius: AppRadius.rM,
          border: Border.all(color: c.accentBorder, width: 1),
        ),
        foreground: c.textPrimary,
        pressedScale: AppPressScale.cta,
        allowBrightnessFilter: true,
      );
    }
    return _Spec(
      padding: const EdgeInsets.all(14),
      borderRadius: AppRadius.rM,
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: AppRadius.rM,
        border: Border.all(
          color: s.hovered ? c.accentBorder : c.borderSubtle,
          width: 1,
        ),
        boxShadow: s.hovered ? AppElevation.accentGlow(c) : const [],
      ),
      foreground: c.textPrimary,
      hoverTranslateY: -2,
      pressedScale: AppPressScale.cta,
      allowBrightnessFilter: true,
    );
  }

  static _Spec _selectedPlan(InteractiveState s, AppChroma c) => _Spec(
    padding: const EdgeInsets.all(14),
    borderRadius: AppRadius.rM,
    decoration: BoxDecoration(
      color: c.surface,
      borderRadius: AppRadius.rM,
      border: Border.all(color: c.accent, width: 2),
      boxShadow: AppElevation.accentGlow(c),
    ),
    foreground: c.textPrimary,
    hoverTranslateY: -2,
    pressedScale: AppPressScale.cta,
    allowBrightnessFilter: true,
  );

  // ============ CTA — full-width accent gradient ============

  static _Spec _cta(InteractiveState s, AppChroma c) {
    return _Spec(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
      borderRadius: BorderRadius.circular(14),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        gradient: c.accentGradient,
        borderRadius: BorderRadius.circular(14),
        boxShadow: [
          ...AppElevation.sendRing(c),
          ...(s.hovered
              ? AppElevation.ctaGlowHover(c)
              : AppElevation.accentGlow(c)),
        ],
      ),
      foreground: c.onAccent,
      hoverTranslateY: -2,
      pressedScale: AppPressScale.cta,
      allowBrightnessFilter: true,
    );
  }

  // ============ "+ New chat" pill ============

  static _Spec _newChat(InteractiveState s, AppChroma c) {
    return _Spec(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      borderRadius: BorderRadius.circular(12),
      size: const Size(double.infinity, 44),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: s.hovered ? c.accentContainerStrong : c.accentContainer,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.accentBorder, width: 1),
        boxShadow: const [],
      ),
      foreground: c.accentInk,
      hoverTranslateY: -1,
      pressedScale: AppPressScale.newChat,
      allowBrightnessFilter: true,
    );
  }

  // ============ Action link (Copy / Retry / Read aloud) ============

  static _Spec _action(InteractiveState s, AppChroma c) {
    return _Spec(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      borderRadius: AppRadius.rS,
      // No alignment + no size — lets AnimatedContainer shrink to the
      // child's intrinsic width so an action row inside a Wrap lays out
      // side-by-side. Setting `alignment` without a fixed size makes the
      // container expand to its parent's max width, which forces each
      // pill onto its own row.
      decoration: BoxDecoration(
        color: s.hovered ? c.surface : Colors.transparent,
        borderRadius: AppRadius.rS,
      ),
      foreground: s.hovered ? c.accentInk : c.textSecondary,
      hoverTranslateY: -1,
      pressedScale: AppPressScale.action,
      allowBrightnessFilter: true,
    );
  }

  // ============ Citation chip ============

  static _Spec _citation(InteractiveState s, AppChroma c) {
    return _Spec(
      padding: const EdgeInsets.fromLTRB(6, 6, 10, 6),
      borderRadius: AppRadius.rPill,
      decoration: BoxDecoration(
        color: s.hovered ? c.surfaceRaised : c.surface,
        borderRadius: AppRadius.rPill,
        border: Border.all(
          color: s.hovered ? c.accentBorder : c.borderSubtle,
          width: 1,
        ),
        boxShadow: s.hovered ? AppElevation.ambient(c) : const [],
      ),
      foreground: s.hovered ? c.textPrimary : c.textSecondary,
      hoverTranslateY: -1,
      pressedScale: AppPressScale.row,
      pressedTranslateY: 1,
      allowBrightnessFilter: true,
    );
  }

  // ============ Model picker row ============

  static _Spec _modelRow(InteractiveState s, AppChroma c) {
    return _Spec(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      borderRadius: BorderRadius.zero,
      decoration: BoxDecoration(
        color: s.hovered ? c.surface : Colors.transparent,
        border: Border(bottom: BorderSide(color: c.borderSubtle, width: 1)),
      ),
      foreground: c.textPrimary,
      hasLeftRail: true,
      leftRailOffset: 0,
      leftRailInset: 8,
      pressedScale: AppPressScale.row,
      pressedTranslateY: 1,
      allowBrightnessFilter: true,
    );
  }

  // ============ Search field ============

  static _Spec _search(InteractiveState s, AppChroma c) {
    final focused = s.focused;
    final hovered = s.hovered && !focused;
    return _Spec(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      borderRadius: BorderRadius.circular(12),
      size: Size(double.infinity, PlatformUI.isDesktop ? 40 : 44),
      alignment: Alignment.centerLeft,
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: focused
              ? c.accent
              : (hovered ? c.accentBorder : c.borderSubtle),
          width: 1,
        ),
      ),
      foreground: focused ? c.textPrimary : c.textTertiary,
    );
  }
}

BoxDecoration _withRadius(BoxDecoration d, BorderRadius radius) {
  if (identical(d.borderRadius, radius)) return d;
  return BoxDecoration(
    color: d.color,
    gradient: d.gradient,
    image: d.image,
    border: d.border,
    borderRadius: radius,
    boxShadow: d.boxShadow,
    backgroundBlendMode: d.backgroundBlendMode,
    shape: d.shape,
  );
}
