// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import 'app_chroma.dart';
import 'motion.dart';
import 'platform_ui.dart';

/// Platform-aware Open Rail transitions for desktop and mobile routes.

/// Custom page transitions builder that uses the canonical motion system.
class AppPageTransitionsBuilder extends PageTransitionsBuilder {
  const AppPageTransitionsBuilder();

  @override
  Duration get transitionDuration =>
      PlatformUI.isDesktop ? AppMotion.fast : AppMotion.slow;

  @override
  Duration get reverseTransitionDuration =>
      PlatformUI.isDesktop ? AppMotion.fast : AppMotion.med;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    // Keep the full route canvas outside every fade and transform. Fading an
    // opaque color still exposes the previous page; skipping it for reduced
    // motion exposes transparent Scaffolds until the old route goes offstage.
    if (AppMotion.reduce(context)) {
      // Once the old route is offstage, retain the page's existing backing.
      // A permanent canvas here would change the scrim behind sheets/dialogs.
      if (animation.isCompleted && secondaryAnimation.value == 0) return child;
      return ColoredBox(color: context.chroma.canvas, child: child);
    }

    return ColoredBox(
      color: context.chroma.canvas,
      child: PlatformUI.isDesktop
          ? _DesktopPageTransition(
              animation: animation,
              secondaryAnimation: secondaryAnimation,
              child: child,
            )
          : _MobilePageTransition(
              animation: animation,
              secondaryAnimation: secondaryAnimation,
              child: child,
            ),
    );
  }
}

/// Desktop page transition: a short fade keeps route changes legible.
class _DesktopPageTransition extends StatelessWidget {
  final Animation<double> animation;
  final Animation<double> secondaryAnimation;
  final Widget child;

  const _DesktopPageTransition({
    required this.animation,
    required this.secondaryAnimation,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return FadeTransition(opacity: animation, child: child);
  }
}

/// Mobile page transition: Smooth fade-through with slide.
class _MobilePageTransition extends StatelessWidget {
  final Animation<double> animation;
  final Animation<double> secondaryAnimation;
  final Widget child;

  const _MobilePageTransition({
    required this.animation,
    required this.secondaryAnimation,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final direction = rtl ? -1.0 : 1.0;
    return AnimatedBuilder(
      animation: Listenable.merge([animation, secondaryAnimation]),
      child: child,
      builder: (context, child) {
        final enter = AppMotion.easeOut.transform(animation.value);
        final reveal = AppMotion.easeOut.transform(secondaryAnimation.value);
        return Opacity(
          opacity: enter,
          child: Transform.translate(
            offset: Offset(direction * (28 * (1 - enter) - 18 * reveal), 0),
            child: Transform.scale(scale: .99 + .01 * enter, child: child),
          ),
        );
      },
    );
  }
}

/// Modal bottom sheet transition with spring physics.
///
/// Use this for bottom sheets that need a more playful feel.
class SpringModalTransition extends StatelessWidget {
  final Animation<double> animation;
  final Widget child;

  const SpringModalTransition({
    super.key,
    required this.animation,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    if (AppMotion.reduce(context)) return child;

    final slideAnimation = Tween<Offset>(
      begin: const Offset(0, 1),
      end: Offset.zero,
    ).animate(CurvedAnimation(parent: animation, curve: AppMotion.easeSpring));

    final fadeAnimation = CurvedAnimation(
      parent: animation,
      curve: const Interval(0.0, 0.5, curve: AppMotion.easeOut),
    );

    return FadeTransition(
      opacity: fadeAnimation,
      child: SlideTransition(position: slideAnimation, child: child),
    );
  }
}

/// Hero-style shared element transition wrapper.
///
/// Wrap elements that should animate between screens with this widget
/// and use matching tags.
class SharedElementTransition extends StatelessWidget {
  final String tag;
  final Widget child;

  const SharedElementTransition({
    super.key,
    required this.tag,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    if (AppMotion.reduce(context)) return child;

    return Hero(
      tag: tag,
      flightShuttleBuilder:
          (
            BuildContext flightContext,
            Animation<double> animation,
            HeroFlightDirection direction,
            BuildContext fromContext,
            BuildContext toContext,
          ) {
            // Use a smooth curve for the flight
            final curvedAnimation = CurvedAnimation(
              parent: animation,
              curve: AppMotion.easeOut,
            );

            return AnimatedBuilder(
              animation: curvedAnimation,
              builder: (context, child) {
                return Material(
                  type: MaterialType.transparency,
                  child: this.child,
                );
              },
            );
          },
      child: child,
    );
  }
}

/// Extension to create a custom page route with our transitions.
extension PageRouteExtension on Widget {
  /// Create a MaterialPageRoute with custom transitions.
  PageRoute<T> toRoute<T>({
    RouteSettings? settings,
    bool maintainState = true,
    bool fullscreenDialog = false,
  }) {
    return PageRouteBuilder<T>(
      settings: settings,
      maintainState: maintainState,
      fullscreenDialog: fullscreenDialog,
      pageBuilder: (context, animation, secondaryAnimation) => this,
      transitionDuration: PlatformUI.isDesktop
          ? AppMotion.fast
          : AppMotion.slow,
      reverseTransitionDuration: PlatformUI.isDesktop
          ? AppMotion.fast
          : AppMotion.med,
      transitionsBuilder: (context, animation, secondaryAnimation, child) {
        return const AppPageTransitionsBuilder().buildTransitions(
          MaterialPageRoute(builder: (_) => child),
          context,
          animation,
          secondaryAnimation,
          child,
        );
      },
    );
  }
}

/// Creates a platform-aware page route with a short desktop fade.
Route<T> platformPageRoute<T>({
  required WidgetBuilder builder,
  bool fullscreenDialog = false,
  RouteSettings? settings,
}) {
  if (PlatformUI.isDesktop) {
    return InstantPageRoute<T>(
      builder: builder,
      settings: settings,
      fullscreenDialog: fullscreenDialog,
    );
  }
  return MaterialPageRoute<T>(
    builder: builder,
    fullscreenDialog: fullscreenDialog,
    settings: settings,
  );
}

/// Desktop route retaining its historic name for API compatibility.
class InstantPageRoute<T> extends PageRoute<T> {
  final WidgetBuilder builder;

  InstantPageRoute({
    required this.builder,
    super.settings,
    super.fullscreenDialog,
  });

  @override
  Color? get barrierColor => null;

  @override
  String? get barrierLabel => null;

  @override
  bool get maintainState => true;

  @override
  Duration get transitionDuration => AppMotion.fast;

  @override
  Duration get reverseTransitionDuration => AppMotion.fast;

  @override
  bool get opaque => true;

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    return builder(context);
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    return const AppPageTransitionsBuilder().buildTransitions(
      this,
      context,
      animation,
      secondaryAnimation,
      child,
    );
  }
}
