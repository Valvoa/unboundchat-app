// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../../../core/config/spacing.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/open_rail_tokens.dart';
import '../../../../core/config/typography.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Standard dialog body shared by sync/backup/recovery dialogs.
///
/// Pairs with `showAppDialog`: the dialog helper
/// supplies the semantic surface and border, this widget supplies
/// the contents — optional accent icon header, title, body, action row.
class AppDialog extends StatelessWidget {
  final IconData? icon;
  final Color? iconColor;
  final String title;
  final TextAlign titleAlign;
  final Widget body;
  final List<Widget> actions;
  final MainAxisAlignment actionsAlignment;
  final double maxWidth;

  const AppDialog({
    super.key,
    this.icon,
    this.iconColor,
    required this.title,
    this.titleAlign = TextAlign.start,
    required this.body,
    required this.actions,
    this.actionsAlignment = MainAxisAlignment.end,
    this.maxWidth = 420,
  });

  /// Whether [body] already scrolls on its own (the established pattern for
  /// long dialog copy). Such a body keeps the fixed header above it and
  /// receives the bounded height it needs to scroll; nesting it inside another
  /// scroll view would leave it unbounded and inert.
  bool get _bodyScrollsItself =>
      body is ScrollView || body is SingleChildScrollView;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    // The on-screen keyboard steals the bottom of the window, so the dialog
    // may only use what is left; without this it lays out against the full
    // window height and spills under the keyboard. Paired with the scrolling
    // content region below, the actions stay pinned and nothing overflows at
    // large text scales. Zero inset leaves layout untouched.
    final visibleHeight = media.size.height - media.viewInsets.bottom;
    final compactHeight = visibleHeight <= 400;
    final header = <Widget>[
      if (icon != null) ...[
        _AppDialogIcon(icon: icon!, iconColor: iconColor),
        const SizedBox(height: AppSpacing.m),
      ],
      Text(
        title,
        textAlign: titleAlign,
        style: AppTypography.sheetTitle.copyWith(
          color: context.chroma.textPrimary,
        ),
      ),
      const SizedBox(height: AppSpacing.m),
    ];
    final actionRow = Wrap(
      alignment: _wrapAlignmentFor(actionsAlignment),
      runAlignment: _wrapAlignmentFor(actionsAlignment),
      spacing: AppSpacing.s,
      runSpacing: AppSpacing.s,
      children: actions,
    );
    final styledBody = DefaultTextStyle.merge(
      style: AppTypography.chatBody.copyWith(
        color: context.chroma.textSecondary,
      ),
      child: body,
    );
    final contents = <Widget>[
      if (_bodyScrollsItself) ...[
        ...header,
        Flexible(child: styledBody),
      ] else
        // A fixed-height body (a text field, a short message) cannot
        // shrink, so at large text scales header + body + wrapped
        // actions overflowed. Scrolling them together — as Material's
        // `AlertDialog(scrollable: true)` does — keeps the actions
        // pinned and reachable.
        Flexible(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [...header, styledBody],
            ),
          ),
        ),
      SizedBox(height: compactHeight ? AppSpacing.s : AppSpacing.l),
    ];
    Widget layout(Widget actions) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [...contents, actions],
    );

    return ConstrainedBox(
      constraints: BoxConstraints(
        maxWidth: maxWidth,
        maxHeight: visibleHeight > 0 ? visibleHeight : double.infinity,
      ),
      child: Padding(
        padding: EdgeInsetsDirectional.fromSTEB(
          20,
          compactHeight ? 10 : 20,
          20,
          compactHeight ? 10 : 20,
        ),
        child: _FitDialogActions(
          tryWrap:
              _enlargesDialogLabel(media.textScaler) &&
              actions.whereType<AppDialogButton>().any(
                (button) =>
                    button.variant == AppDialogButtonVariant.destructive,
              ),
          builder: (_, canWrap) =>
              layout(_DialogActionWrap(canWrap: canWrap, child: actionRow)),
        ),
      ),
    );
  }
}

const _dialogLabelSize = 14.0;

bool _enlargesDialogLabel(TextScaler scaler) =>
    scaler.scale(_dialogLabelSize) > _dialogLabelSize;

class _DialogActionWrap extends InheritedWidget {
  const _DialogActionWrap({required this.canWrap, required super.child});

  final bool canWrap;

  @override
  bool updateShouldNotify(_DialogActionWrap oldWidget) =>
      canWrap != oldWidget.canWrap;
}

// Try the wrapped actions with the real body and viewport. Text measurement
// alone cannot account for callouts, fields or custom scrollable bodies.
class _FitDialogActions extends AbstractLayoutBuilder<bool> {
  const _FitDialogActions({required this.tryWrap, required this.builder});

  final bool tryWrap;

  @override
  final Widget Function(BuildContext, bool) builder;

  @override
  _RenderFitDialogActions createRenderObject(BuildContext context) =>
      _RenderFitDialogActions(context, tryWrap);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderFitDialogActions renderObject,
  ) {
    renderObject.tryWrap = tryWrap;
  }
}

class _RenderFitDialogActions extends RenderProxyBox
    with
        RenderObjectWithLayoutCallbackMixin,
        RenderAbstractLayoutBuilderMixin<bool, RenderBox> {
  _RenderFitDialogActions(this._context, this.tryWrap);

  final BuildContext _context;
  bool tryWrap;
  bool _canWrap = false;

  @override
  bool get layoutInfo => _canWrap;

  @override
  void performLayout() {
    // Let descendant size changes propagate back through the fit check even
    // when the host supplies tight height constraints.
    final contentConstraints = tryWrap
        ? constraints.copyWith(minHeight: 0)
        : constraints;
    _canWrap = tryWrap;
    runLayoutCallback();
    child!.layout(contentConstraints, parentUsesSize: true);

    if (tryWrap && !_bodyFits()) {
      // Retain the original layout whenever wrapping leaves any of the
      // warning/body below the fold. This retry runs before paint.
      _canWrap = false;
      runLayoutCallback();
      child!.layout(contentConstraints, parentUsesSize: true);
    }
    size = constraints.constrain(child!.size);
  }

  bool _bodyFits() {
    final position = _firstScrollPosition(_context);
    return position != null &&
        position.hasContentDimensions &&
        position.hasViewportDimension &&
        position.viewportDimension > 0 &&
        position.maxScrollExtent == position.minScrollExtent;
  }
}

// AppDialog always builds the content scrollable before the actions. This
// also covers a caller-supplied ScrollView without replacing its controller.
ScrollPosition? _firstScrollPosition(BuildContext context) {
  ScrollPosition? position;
  void visit(Element element) {
    if (position != null) return;
    if (element is StatefulElement && element.state is ScrollableState) {
      position = (element.state as ScrollableState).position;
      return;
    }
    element.visitChildren(visit);
  }

  context.visitChildElements(visit);
  return position;
}

class _AppDialogIcon extends StatelessWidget {
  const _AppDialogIcon({required this.icon, required this.iconColor});

  final IconData icon;
  final Color? iconColor;

  @override
  Widget build(BuildContext context) {
    final resolvedIconColor = iconColor ?? context.chroma.accent;
    final isRose = resolvedIconColor == context.chroma.danger;
    return Center(
      child: TweenAnimationBuilder<double>(
        tween: Tween(begin: .7, end: 1),
        duration: AppMotion.accessible(context, AppMotionFx.dialogIconPop),
        curve: AppMotion.easeSpring,
        builder: (context, scale, child) =>
            Transform.scale(scale: scale, child: child),
        child: Container(
          width: 56,
          height: 56,
          decoration: BoxDecoration(
            color: isRose
                ? context.chroma.danger.withValues(alpha: 0.14)
                : context.chroma.accentContainer,
            shape: BoxShape.circle,
            border: Border.all(
              color: isRose
                  ? context.chroma.danger.withValues(alpha: 0.45)
                  : context.chroma.accentBorder,
            ),
          ),
          child: Icon(icon, size: 26, color: resolvedIconColor),
        ),
      ),
    );
  }
}

WrapAlignment _wrapAlignmentFor(MainAxisAlignment alignment) {
  return switch (alignment) {
    MainAxisAlignment.start => WrapAlignment.start,
    MainAxisAlignment.end => WrapAlignment.end,
    MainAxisAlignment.center => WrapAlignment.center,
    MainAxisAlignment.spaceBetween => WrapAlignment.spaceBetween,
    MainAxisAlignment.spaceAround => WrapAlignment.spaceAround,
    MainAxisAlignment.spaceEvenly => WrapAlignment.spaceEvenly,
  };
}

/// Variants for [AppDialogButton]:
/// - `ghost`: text only, raised-surface hover (used for cancel/secondary)
/// - `primary`: accent gradient with contrast-safe ink (default confirm)
/// - `destructive`: rose-tinted filled (used for delete/wipe)
enum AppDialogButtonVariant { ghost, primary, destructive }

class AppDialogButton extends StatefulWidget {
  final String label;
  final IconData? icon;
  final VoidCallback? onPressed;
  final AppDialogButtonVariant variant;
  final bool autofocus;

  const AppDialogButton({
    super.key,
    required this.label,
    this.icon,
    required this.onPressed,
    this.variant = AppDialogButtonVariant.primary,
    this.autofocus = false,
  });

  @override
  State<AppDialogButton> createState() => _AppDialogButtonState();
}

class _AppDialogButtonState extends State<AppDialogButton> {
  bool _hovered = false;
  bool _pressed = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final disabled = widget.onPressed == null;
    final variant = widget.variant;

    final fg = switch (variant) {
      AppDialogButtonVariant.ghost =>
        disabled
            ? context.chroma.textDisabled
            : _hovered
            ? context.chroma.textPrimary
            : context.chroma.textSecondary,
      AppDialogButtonVariant.primary => context.chroma.onAccent,
      AppDialogButtonVariant.destructive => context.chroma.canvas,
    };

    final bg = switch (variant) {
      AppDialogButtonVariant.ghost =>
        _hovered && !disabled
            ? context.chroma.surfaceRaised
            : Colors.transparent,
      _ => null,
    };

    final gradient = switch (variant) {
      AppDialogButtonVariant.primary => context.chroma.accentGradient,
      AppDialogButtonVariant.destructive => context.chroma.dangerGradient,
      _ => null,
    };

    return Semantics(
      button: true,
      enabled: !disabled,
      child: FocusableActionDetector(
        autofocus: widget.autofocus,
        enabled: !disabled,
        onShowFocusHighlight: (focused) => setState(() => _focused = focused),
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
          SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              widget.onPressed?.call();
              return null;
            },
          ),
        },
        child: MouseRegion(
          onEnter: (_) {
            if (!disabled) setState(() => _hovered = true);
          },
          onExit: (_) => setState(() => _hovered = false),
          cursor: disabled
              ? SystemMouseCursors.basic
              : SystemMouseCursors.click,
          child: GestureDetector(
            onTap: widget.onPressed,
            onTapDown: disabled ? null : (_) => setState(() => _pressed = true),
            onTapUp: disabled ? null : (_) => setState(() => _pressed = false),
            onTapCancel: disabled
                ? null
                : () => setState(() => _pressed = false),
            behavior: HitTestBehavior.opaque,
            child: Opacity(
              opacity: disabled ? 0.5 : 1.0,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                child: AnimatedScale(
                  scale: _pressed ? AppPressScale.dialogButton : 1,
                  duration: AppMotion.accessible(context, AppMotion.med),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.l,
                      vertical: AppSpacing.s + 2,
                    ),
                    decoration: BoxDecoration(
                      gradient: gradient,
                      color: bg,
                      borderRadius: BorderRadius.circular(AppRadius.s),
                      border: _focused
                          ? Border.all(
                              color: context.chroma.accentBorder,
                              width: 2,
                            )
                          : null,
                    ),
                    alignment: Alignment.center,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (widget.icon != null) ...[
                          Icon(widget.icon, size: 16, color: fg),
                          const SizedBox(width: 6),
                        ],
                        Flexible(child: _buildLabel(context, fg)),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLabel(BuildContext context, Color foreground) {
    final wrapLabel =
        widget.variant == AppDialogButtonVariant.destructive &&
        _enlargesDialogLabel(MediaQuery.textScalerOf(context)) &&
        (context
                .dependOnInheritedWidgetOfExactType<_DialogActionWrap>()
                ?.canWrap ??
            true);
    return Text(
      widget.label,
      overflow: TextOverflow.ellipsis,
      maxLines: wrapLabel ? 2 : null,
      softWrap: wrapLabel ? true : null,
      textAlign: wrapLabel ? TextAlign.center : null,
      style: TextStyle(
        fontFamily: AppTypography.fontFamily,
        fontSize: _dialogLabelSize,
        fontWeight: FontWeight.w600,
        color: foreground,
      ),
    );
  }
}

/// Severity styles for [AppCallout].
enum CalloutTone { info, warning, error, success }

class AppCallout extends StatelessWidget {
  final CalloutTone tone;
  final IconData icon;
  final String? title;
  final String message;

  const AppCallout({
    super.key,
    required this.tone,
    required this.icon,
    this.title,
    required this.message,
  });

  @override
  Widget build(BuildContext context) {
    final (bg, border, fg) = switch (tone) {
      CalloutTone.info => (
        context.chroma.surfaceRaised,
        context.chroma.borderSubtle,
        context.chroma.textSecondary,
      ),
      CalloutTone.warning => (
        context.chroma.warningContainer,
        context.chroma.warning.withValues(alpha: 0.45),
        context.chroma.warning,
      ),
      CalloutTone.error => (
        context.chroma.danger.withValues(alpha: 0.14),
        context.chroma.danger.withValues(alpha: 0.45),
        context.chroma.danger,
      ),
      CalloutTone.success => (
        context.chroma.successContainer,
        context.chroma.success.withValues(alpha: 0.45),
        context.chroma.success,
      ),
    };

    return Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(AppRadius.s),
        border: Border.all(color: border),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: fg),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (title != null) ...[
                  Text(
                    title!,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: fg,
                    ),
                  ),
                  const SizedBox(height: 2),
                ],
                Text(
                  message,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12.5,
                    color: tone == CalloutTone.info
                        ? context.chroma.textSecondary
                        : fg,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Standard text field decoration for dialogs.
InputDecoration appDialogInputDecoration(
  BuildContext context, {
  required String hint,
  String? label,
  Widget? prefixIcon,
  Widget? suffixIcon,
}) {
  final chroma = context.chroma;
  return InputDecoration(
    labelText: label,
    labelStyle: TextStyle(
      fontFamily: AppTypography.fontFamily,
      fontSize: 13,
      color: chroma.textTertiary,
    ),
    floatingLabelStyle: TextStyle(
      fontFamily: AppTypography.fontFamily,
      fontSize: 13,
      color: chroma.accent,
    ),
    hintText: hint,
    hintStyle: TextStyle(
      fontFamily: AppTypography.fontFamily,
      fontSize: 14,
      color: chroma.textDisabled,
    ),
    prefixIcon: prefixIcon,
    suffixIcon: suffixIcon,
    filled: true,
    fillColor: chroma.surfaceRaised,
    contentPadding: const EdgeInsets.symmetric(
      horizontal: AppSpacing.m,
      vertical: AppSpacing.m,
    ),
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(AppRadius.s),
      borderSide: BorderSide(color: chroma.borderSubtle),
    ),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(AppRadius.s),
      borderSide: BorderSide(color: chroma.borderSubtle),
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(AppRadius.s),
      borderSide: BorderSide(color: chroma.accent),
    ),
    errorBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(AppRadius.s),
      borderSide: BorderSide(color: chroma.danger),
    ),
    focusedErrorBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(AppRadius.s),
      borderSide: BorderSide(color: chroma.danger),
    ),
    errorStyle: TextStyle(color: chroma.danger),
  );
}
