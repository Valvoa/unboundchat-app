// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/config/app_chroma.dart';
import '../../core/config/motion.dart';
import '../../core/config/platform_ui.dart';
import '../../core/config/spacing.dart';
import '../../core/config/elevation.dart';
import '../widgets/open_rail/open_corner.dart';
import '../widgets/app_surface.dart';

/// Shows an opaque semantic dialog with the shared depth treatment.
Future<T?> showAppDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  double maxWidth = AppLayout.dialogWidth,
  String? barrierLabel,
  RouteSettings? routeSettings,
  void Function(Route<dynamic> route)? onRouteCreated,
  void Function(Route<dynamic> route, Route<dynamic>? next)? onRouteNextChanged,
  void Function(Route<dynamic> route)? onRouteRetired,
}) {
  final navigator = Navigator.of(context, rootNavigator: true);
  final capturedThemes = InheritedTheme.capture(
    from: context,
    to: navigator.context,
  );
  final route = _OpenRailDialogRoute<T>(
    onNextChanged: onRouteNextChanged,
    onRetired: onRouteRetired,
    barrierDismissible: barrierDismissible,
    barrierLabel:
        barrierLabel ??
        MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: context.chroma.scrim,
    transitionDuration: AppMotion.accessible(context, AppMotion.med),
    reverseDuration: AppMotion.accessible(context, AppMotion.fast),
    settings: routeSettings,
    pageBuilder: (context, animation, secondaryAnimation) {
      final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
      final availableHeight =
          (MediaQuery.sizeOf(context).height - keyboardInset).clamp(
            0.0,
            double.infinity,
          );
      final verticalInset = keyboardInset > 0
          ? 0.0
          : AppLayout.dialogHeightInset / 2;
      final dialogMaxHeight = (availableHeight - verticalInset * 2).clamp(
        0.0,
        double.infinity,
      );
      return SafeArea(
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            AppLayout.dialogHeightInset / 2,
            verticalInset,
            AppLayout.dialogHeightInset / 2,
            verticalInset + keyboardInset,
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: maxWidth,
                maxHeight: dialogMaxHeight,
              ),
              child: capturedThemes.wrap(
                LayoutBuilder(
                  builder: (capturedContext, frameConstraints) {
                    final theme = Theme.of(capturedContext);
                    final chroma = capturedContext.chroma;
                    return OpenCornerBox(
                      background: chroma.surface,
                      shadow: AppElevation.floatingShadow(chroma),
                      child: Theme(
                        data: theme.copyWith(
                          dialogTheme: theme.dialogTheme.copyWith(
                            backgroundColor: Colors.transparent,
                            surfaceTintColor: Colors.transparent,
                            elevation: 0,
                            insetPadding: EdgeInsets.zero,
                            shape: const RoundedRectangleBorder(),
                            constraints: BoxConstraints(
                              minWidth: 280,
                              maxWidth: maxWidth,
                              maxHeight: frameConstraints.maxHeight,
                            ),
                          ),
                        ),
                        child: Builder(
                          builder: (dialogContext) => MediaQuery(
                            data: MediaQuery.of(dialogContext).copyWith(
                              size: Size(
                                MediaQuery.sizeOf(dialogContext).width,
                                frameConstraints.maxHeight,
                              ),
                              viewInsets: EdgeInsets.zero,
                            ),
                            // Custom viewports need the height left after safe
                            // areas and frame margins, with the keyboard removed
                            // exactly once. Keep the unbounded layout below so
                            // Material Dialog's Align still hugs short content.
                            child: UnconstrainedBox(
                              constrainedAxis: Axis.horizontal,
                              clipBehavior: Clip.hardEdge,
                              child: Material(
                                type: MaterialType.transparency,
                                child: Builder(builder: builder),
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      );
    },
    transitionBuilder: (context, animation, secondaryAnimation, child) {
      return _DialogTransition(animation: animation, child: child);
    },
  );
  onRouteCreated?.call(route);
  return navigator.push(route);
}

class _DialogTransition extends StatefulWidget {
  const _DialogTransition({required this.animation, required this.child});

  final Animation<double> animation;
  final Widget child;

  @override
  State<_DialogTransition> createState() => _DialogTransitionState();
}

class _DialogTransitionState extends State<_DialogTransition> {
  late CurvedAnimation _curved = _createCurve();

  CurvedAnimation _createCurve() => CurvedAnimation(
    parent: widget.animation,
    curve: AppMotion.easeOut,
    reverseCurve: AppMotion.easeInOut,
  );

  @override
  void didUpdateWidget(_DialogTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation) {
      _curved.dispose();
      _curved = _createCurve();
    }
  }

  @override
  void dispose() {
    _curved.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: _curved,
    child: ScaleTransition(
      scale: Tween<double>(
        begin: widget.animation.status == AnimationStatus.reverse ? .97 : .96,
        end: 1,
      ).animate(_curved),
      child: widget.child,
    ),
  );
}

class _OpenRailDialogRoute<T> extends RawDialogRoute<T> {
  _OpenRailDialogRoute({
    required super.pageBuilder,
    required super.barrierDismissible,
    required super.barrierColor,
    required super.barrierLabel,
    required super.transitionDuration,
    required super.transitionBuilder,
    required super.settings,
    required this.reverseDuration,
    this.onNextChanged,
    this.onRetired,
  });

  final Duration reverseDuration;
  final void Function(Route<dynamic>, Route<dynamic>?)? onNextChanged;
  final void Function(Route<dynamic>)? onRetired;
  bool _retirementReported = false;

  void _reportRetirement() {
    if (_retirementReported) return;
    _retirementReported = true;
    onRetired?.call(this);
  }

  @override
  void didChangeNext(Route<dynamic>? nextRoute) {
    super.didChangeNext(nextRoute);
    onNextChanged?.call(this, nextRoute);
  }

  @override
  bool didPop(T? result) {
    final popped = super.didPop(result);
    if (popped) _reportRetirement();
    return popped;
  }

  @override
  void dispose() {
    _reportRetirement();
    super.dispose();
  }

  @override
  Duration get reverseTransitionDuration => reverseDuration;
}

/// Shows a modal sheet on mobile and a constrained dialog on desktop.
Future<T?> showAppSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool isScrollControlled = false,
  bool isDismissible = true,
  bool enableDrag = true,
  bool useSafeArea = false,
  bool showGrabHandle = true,
  RouteSettings? routeSettings,
  BoxConstraints? constraints,
}) {
  if (PlatformUI.isDesktop) {
    final size = MediaQuery.sizeOf(context);
    final defaultConstraints = isScrollControlled
        ? BoxConstraints(
            maxWidth: AppLayout.dialogWideWidth,
            maxHeight: size.height - AppLayout.dialogHeightInset,
          )
        : BoxConstraints(
            maxWidth: AppLayout.dialogWidth,
            maxHeight: size.height - AppLayout.dialogHeightInset,
          );
    return showAppDialog<T>(
      context: context,
      barrierDismissible: isDismissible,
      maxWidth: isScrollControlled
          ? AppLayout.dialogWideWidth
          : AppLayout.dialogWidth,
      routeSettings: routeSettings,
      builder: (dialogContext) {
        final frameMedia = MediaQuery.of(dialogContext);
        final windowMedia = MediaQuery.of(Navigator.of(dialogContext).context);
        final availableHeight =
            (windowMedia.size.height - windowMedia.viewInsets.bottom).clamp(
              0.0,
              double.infinity,
            );
        // Sheets size themselves as a fraction of the available window, as on
        // mobile. Keep that reference size while bounding their actual layout
        // by the dialog frame (which also excludes safe areas and margins).
        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: frameMedia.size.height),
          child: ConstrainedBox(
            constraints: constraints ?? defaultConstraints,
            child: MediaQuery(
              data: frameMedia.copyWith(
                size: Size(frameMedia.size.width, availableHeight),
              ),
              child: Builder(builder: builder),
            ),
          ),
        );
      },
    );
  }

  // Defensive: clamp width on tablet/desktop so bottom sheets don't span the
  // full width and trigger unbounded-height layout errors when paired with
  // DraggableScrollableSheet in landscape. Phones (< 600pt) are unaffected.
  BoxConstraints? effectiveConstraints = constraints;
  if (effectiveConstraints == null) {
    final size = MediaQuery.sizeOf(context);
    if (size.width >= AppLayout.sheetMaxWidth) {
      effectiveConstraints = BoxConstraints(
        maxWidth: AppLayout.sheetMaxWidth,
        maxHeight: size.height - AppLayout.sheetHeightInset,
      );
    }
  }

  return showModalBottomSheet<T>(
    context: context,
    backgroundColor: context.chroma.surface,
    elevation: 0,
    barrierColor: context.chroma.scrim,
    shape: RoundedRectangleBorder(
      borderRadius: const BorderRadius.vertical(
        top: Radius.circular(AppRadius.xl),
      ),
      side: BorderSide(color: context.chroma.borderStrong),
    ),
    isScrollControlled: isScrollControlled,
    isDismissible: isDismissible,
    enableDrag: enableDrag,
    useSafeArea: useSafeArea,
    routeSettings: routeSettings,
    constraints: effectiveConstraints,
    sheetAnimationStyle: AnimationStyle(
      duration: AppMotion.accessible(context, AppMotion.slow),
      reverseDuration: AppMotion.accessible(context, AppMotion.med),
    ),
    // `useSafeArea` on showModalBottomSheet never insets the bottom edge, so
    // sheet content would sit under the Android navigation bar with enforced
    // edge-to-edge. Nested SafeAreas are idempotent, so sheets that already
    // wrap themselves stay correct; the inset area keeps the sheet surface.
    builder: (sheetContext) => SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showGrabHandle)
            SizedBox(
              height: 24,
              child: Center(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: sheetContext.chroma.borderStrong,
                    borderRadius: BorderRadius.circular(2),
                  ),
                  child: const SizedBox(width: 36, height: 4),
                ),
              ),
            ),
          Flexible(child: builder(sheetContext)),
        ],
      ),
    ),
  );
}

/// Shows a menu anchored at [position]'s left/top point. Pass a trigger's
/// physical end x as `position.left` to align the menu with its end edge.
Future<T?> showAppMenu<T>({
  required BuildContext context,
  required RelativeRect position,
  required List<PopupMenuEntry<T>> items,
  T? initialValue,
}) {
  final navigator = Navigator.of(context);
  return navigator.push(
    _AppMenuRoute<T>(
      position: position,
      items: items,
      initialValue: initialValue,
      capturedThemes: InheritedTheme.capture(
        from: context,
        to: navigator.context,
      ),
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
      transitionDuration: AppMotion.accessible(context, AppMotion.med),
      textDirection: Directionality.of(context),
    ),
  );
}

class _AppMenuRoute<T> extends PopupRoute<T> {
  _AppMenuRoute({
    required this.position,
    required this.items,
    this.initialValue,
    required this.capturedThemes,
    required String barrierLabel,
    required this.transitionDuration,
    required this.textDirection,
  }) : _barrierLabel = barrierLabel;

  final RelativeRect position;
  final List<PopupMenuEntry<T>> items;
  final T? initialValue;
  final CapturedThemes capturedThemes;
  final String _barrierLabel;
  final TextDirection textDirection;

  @override
  final Duration transitionDuration;

  @override
  bool get barrierDismissible => true;

  @override
  Color? get barrierColor => null;

  @override
  String get barrierLabel => _barrierLabel;

  @override
  Animation<double> createAnimation() {
    return CurvedAnimation(
      parent: super.createAnimation(),
      curve: AppMotion.easeOut,
      reverseCurve: AppMotion.easeInOut,
    );
  }

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    return capturedThemes.wrap(_AppMenuBody<T>(route: this));
  }
}

class _AppMenuBody<T> extends StatelessWidget {
  const _AppMenuBody({required this.route});

  final _AppMenuRoute<T> route;

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).maybePop(),
      },
      child: Focus(
        autofocus: true,
        child: CustomSingleChildLayout(
          delegate: _PopupMenuRouteLayout(
            route.position,
            // Padding excludes areas already covered by viewInsets (keyboard).
            // Use route metrics so an opener inside SafeArea cannot erase them.
            MediaQuery.paddingOf(context) + MediaQuery.viewInsetsOf(context),
            route.textDirection,
          ),
          child: AnimatedBuilder(
            animation: route.animation!,
            builder: (context, child) => Opacity(
              opacity: route.animation!.value,
              child: Transform.translate(
                offset: Offset(0, -6 * (1 - route.animation!.value)),
                child: Transform.scale(
                  alignment:
                      (route.position.top +
                              route.items.fold<double>(
                                12,
                                (height, item) => height + item.height,
                              ) >
                          MediaQuery.sizeOf(context).height -
                              MediaQuery.paddingOf(context).bottom -
                              MediaQuery.viewInsetsOf(context).bottom)
                      ? AlignmentDirectional.bottomStart.resolve(
                          route.textDirection,
                        )
                      : AlignmentDirectional.topStart.resolve(
                          route.textDirection,
                        ),
                  scale: .94 + .06 * route.animation!.value,
                  child: child,
                ),
              ),
            ),
            child: AppSurface(
              level: AppSurfaceLevel.overlay,
              borderRadius: AppRadius.rM,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minWidth: PlatformUI.isDesktop
                      ? AppLayout.menuWidthDesktop
                      : AppLayout.menuWidth,
                  // Long Hermes actions need room beyond the standard menu width.
                  maxWidth: AppLayout.menuMaxWidth,
                ),
                child: IntrinsicWidth(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var index = 0; index < route.items.length; index++)
                          _staggeredItem(context, route.items[index], index),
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

  Widget _buildMenuItem(BuildContext context, PopupMenuEntry<T> item) {
    if (item is PopupMenuDivider) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Divider(height: 1, color: context.chroma.borderSubtle),
      );
    }
    if (item is PopupMenuItem<T>) {
      return Material(
        type: MaterialType.transparency,
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          hoverColor: context.chroma.surfaceRaised,
          highlightColor: context.chroma.surfaceInteractive,
          onTap: item.enabled
              ? () {
                  Navigator.of(context).pop(item.value);
                  item.onTap?.call();
                }
              : null,
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: 16,
              vertical: PlatformUI.isDesktop ? 11 : 12,
            ),
            child: DefaultTextStyle(
              style: Theme.of(context).textTheme.bodyLarge!.copyWith(
                color: context.chroma.textPrimary,
              ),
              child: IconTheme(
                data: IconThemeData(
                  size: 20,
                  color: context.chroma.textSecondary,
                ),
                child: item.child ?? const SizedBox.shrink(),
              ),
            ),
          ),
        ),
      );
    }
    return item;
  }

  Widget _staggeredItem(
    BuildContext context,
    PopupMenuEntry<T> item,
    int index,
  ) {
    return AnimatedBuilder(
      animation: route.animation!,
      child: _buildMenuItem(context, item),
      builder: (context, child) {
        final total = AppMotion.med.inMilliseconds;
        // Keep a nonzero fade window even for entries beyond the nominal
        // stagger duration, so scrolling never exposes invisible tap targets.
        final delay = (index * AppMotionFx.menuItemStagger.inMilliseconds)
            .clamp(0, total - AppMotionFx.menuItemStagger.inMilliseconds);
        final opacity =
            ((route.animation!.value * total - delay) /
                    (total - delay).clamp(1, total))
                .clamp(0.0, 1.0);
        return Opacity(opacity: opacity, child: child);
      },
    );
  }
}

class _PopupMenuRouteLayout extends SingleChildLayoutDelegate {
  _PopupMenuRouteLayout(this.position, this.avoidInsets, this.textDirection);

  final RelativeRect position;
  final EdgeInsets avoidInsets;
  final TextDirection textDirection;

  EdgeInsets get _padding =>
      avoidInsets + const EdgeInsets.all(_kMenuScreenPadding);

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    return BoxConstraints.loose(constraints.biggest).deflate(_padding);
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    double x = textDirection == TextDirection.rtl
        ? position.left - childSize.width
        : position.left;
    double y = position.top;

    if (x + childSize.width > size.width - _padding.right) {
      x = size.width - childSize.width - _padding.right;
    }
    if (x < _padding.left) {
      x = _padding.left;
    }
    if (y + childSize.height > size.height - _padding.bottom) {
      // Open above the anchor when there is room there; otherwise clamp.
      y = position.top - childSize.height >= _padding.top
          ? position.top - childSize.height
          : size.height - childSize.height - _padding.bottom;
    }
    if (y + childSize.height > size.height - _padding.bottom) {
      y = size.height - childSize.height - _padding.bottom;
    }
    if (y < _padding.top) {
      y = _padding.top;
    }

    return Offset(x, y);
  }

  @override
  bool shouldRelayout(_PopupMenuRouteLayout oldDelegate) {
    return position != oldDelegate.position ||
        avoidInsets != oldDelegate.avoidInsets ||
        textDirection != oldDelegate.textDirection;
  }
}

const double _kMenuScreenPadding = 8.0;
