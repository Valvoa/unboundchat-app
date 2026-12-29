// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../core/config/app_icons.dart';
import '../../core/config/elevation.dart';
import '../../core/config/motion.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';
import '../../services/audio/audio_cue_service.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Feedback level determines the visual style and behavior of the feedback.
enum FeedbackLevel {
  /// Simple informational message (2 seconds, neutral color)
  info,

  /// Success confirmation (2 seconds, success color)
  success,

  /// Warning that needs attention (4 seconds, warning color)
  warning,

  /// Error that stays until dismissed (persistent, error color)
  error,
}

/// Vertical position for a floating toast.
enum ToastPlacement { normal, aboveComposer }

/// Centralized feedback system for consistent user notifications.
///
/// Usage:
/// ```dart
/// // Simple success message
/// AppFeedback.show(context, message: 'Saved successfully');
///
/// // Error with retry action
/// AppFeedback.show(
///   context,
///   message: 'Failed to send message',
///   level: FeedbackLevel.error,
///   actionLabel: 'Retry',
///   onAction: () => retryMessage(),
/// );
/// ```
class AppFeedback {
  AppFeedback._();

  static final _errorOwners = Expando<Object>();

  /// Shows an error with a handle that closes only this notice.
  static VoidCallback ownedError(BuildContext context, String message) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final l10n = AppLocalizations.of(context);
    if (messenger == null || l10n == null) return () {};
    messenger.clearSnackBars();
    _errorOwners[messenger] = null;
    messenger.clearMaterialBanners();
    ProviderScope.containerOf(
      context,
      listen: false,
    ).read(audioCueServiceProvider).playError();
    return _showErrorBanner(
      context,
      messenger: messenger,
      dismissLabel: l10n.dismiss,
      message: message,
    );
  }

  /// Shows feedback to the user based on the specified level.
  ///
  /// - [info]/[success]: Standard SnackBar (2 seconds)
  /// - [warning]: Longer duration SnackBar (4 seconds)
  /// - [error]: MaterialBanner that stays until dismissed
  static void show(
    BuildContext context, {
    required String message,
    FeedbackLevel level = FeedbackLevel.info,
    String? actionLabel,
    VoidCallback? onAction,
    IconData? icon,
    ToastPlacement placement = ToastPlacement.normal,
  }) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;

    late final String dismissLabel;
    if (level == FeedbackLevel.error) {
      final l10n = AppLocalizations.of(context);
      if (l10n == null) return;
      dismissLabel = l10n.dismiss;
    }

    // Clear any existing feedback first
    messenger.clearSnackBars();
    _errorOwners[messenger] = null;
    messenger.clearMaterialBanners();

    // Play audio cue based on feedback level. The static helper reads
    // the AudioCueService through the ProviderContainer attached to the
    // current widget tree — callers don't need to pass a WidgetRef.
    final audio = ProviderScope.containerOf(
      context,
      listen: false,
    ).read(audioCueServiceProvider);
    switch (level) {
      case FeedbackLevel.success:
        audio.playSuccess();
      case FeedbackLevel.error:
        audio.playError();
      case FeedbackLevel.warning:
        audio.playError();
      case FeedbackLevel.info:
        break; // No sound for info — too frequent
    }

    if (level == FeedbackLevel.error) {
      _showErrorBanner(
        context,
        messenger: messenger,
        dismissLabel: dismissLabel,
        message: message,
        actionLabel: actionLabel,
        onAction: onAction,
        icon: icon,
      );
    } else {
      _showSnackBar(
        context,
        messenger: messenger,
        message: message,
        level: level,
        actionLabel: actionLabel,
        onAction: onAction,
        icon: icon,
        placement: placement,
      );
    }
  }

  /// Shows a route-owned, four-second notice and returns its dismiss callback.
  /// Dismissal also applies while the notice is waiting behind another toast.
  static VoidCallback transient(
    BuildContext context, {
    required String message,
    String? actionLabel,
    VoidCallback? onAction,
    VoidCallback? onClosed,
  }) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return () {};
    var visible = false;
    var dismissed = false;
    late ScaffoldFeatureController<SnackBar, SnackBarClosedReason> notice;
    void dismiss() {
      if (dismissed) return;
      dismissed = true;
      // A queued snackbar cannot be closed until it reaches the front.
      if (visible) notice.close();
    }

    notice = _showSnackBar(
      context,
      messenger: messenger,
      message: message,
      level: FeedbackLevel.info,
      actionLabel: actionLabel,
      onAction: onAction,
      placement: ToastPlacement.normal,
      durationOverride: AppMotionFx.toastLong,
      persist: false,
      onVisible: () {
        visible = true;
        if (dismissed) notice.close();
      },
    );
    unawaited(
      notice.closed.then((_) {
        dismissed = true;
        onClosed?.call();
      }),
    );
    return dismiss;
  }

  /// Shows a simple info message (convenience method).
  static void info(
    BuildContext context,
    String message, {
    ToastPlacement placement = ToastPlacement.normal,
  }) {
    show(
      context,
      message: message,
      level: FeedbackLevel.info,
      placement: placement,
    );
  }

  /// Shows a success message (convenience method).
  static void success(
    BuildContext context,
    String message, {
    ToastPlacement placement = ToastPlacement.normal,
  }) {
    show(
      context,
      message: message,
      level: FeedbackLevel.success,
      icon: AppIcons.checkCircleOutline,
      placement: placement,
    );
  }

  /// Shows a warning message (convenience method).
  static void warning(
    BuildContext context,
    String message, {
    ToastPlacement placement = ToastPlacement.normal,
  }) {
    show(
      context,
      message: message,
      level: FeedbackLevel.warning,
      icon: AppIcons.warningAmberOutlined,
      placement: placement,
    );
  }

  /// Shows an error message with optional retry action (convenience method).
  static void error(
    BuildContext context,
    String message, {
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    show(
      context,
      message: message,
      level: FeedbackLevel.error,
      actionLabel: actionLabel,
      onAction: onAction,
      icon: AppIcons.errorOutline,
    );
  }

  /// Clears all active feedback (snackbars and banners).
  static void clear(BuildContext context) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.clearSnackBars();
    _errorOwners[messenger] = null;
    messenger.clearMaterialBanners();
  }

  static ScaffoldFeatureController<SnackBar, SnackBarClosedReason>
  _showSnackBar(
    BuildContext context, {
    required ScaffoldMessengerState messenger,
    required String message,
    required FeedbackLevel level,
    String? actionLabel,
    VoidCallback? onAction,
    IconData? icon,
    required ToastPlacement placement,
    Duration? durationOverride,
    bool? persist,
    VoidCallback? onVisible,
  }) {
    final (bgColor, textColor, duration) = switch (level) {
      FeedbackLevel.info => (
        context.chroma.surfaceRaised,
        context.chroma.textPrimary,
        AppMotionFx.toastShort,
      ),
      FeedbackLevel.success => (
        Color.alphaBlend(
          context.chroma.success.withValues(alpha: .14),
          context.chroma.surface,
        ),
        context.chroma.success,
        AppMotionFx.toastShort,
      ),
      FeedbackLevel.warning => (
        Color.alphaBlend(
          context.chroma.warning.withValues(alpha: .14),
          context.chroma.surface,
        ),
        context.chroma.warning,
        AppMotionFx.toastLong,
      ),
      FeedbackLevel.error => (
        context.chroma.danger.withValues(alpha: 0.14),
        context.chroma.danger,
        const Duration(seconds: 6),
      ),
    };

    // Opaque container — avoids BackdropFilter GPU cost while
    // overlaying scrolling chat content.
    final snackContent = Container(
      key: const ValueKey('app-feedback-toast'),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: AppRadius.rS,
        border: Border.all(color: textColor.withValues(alpha: 0.45)),
        boxShadow: AppElevation.floatingShadow(context.chroma),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final action = actionLabel != null && onAction != null
                ? TextButton(
                    onPressed: () {
                      messenger.removeCurrentSnackBar();
                      onAction();
                    },
                    child: Text(
                      actionLabel,
                      style: TextStyle(color: textColor),
                    ),
                  )
                : null;
            // Match SnackBar's threshold using the scaled, themed button width.
            final stackAction =
                action != null &&
                _actionWidth(context, action, actionLabel!) >
                    constraints.maxWidth * 0.25;
            final messageRow = Row(
              children: [
                if (icon != null) ...[
                  Icon(icon, color: textColor, size: 20),
                  const SizedBox(width: 10),
                ],
                Expanded(
                  child: Text(
                    message,
                    style: AppTypography.chatBody.copyWith(color: textColor),
                  ),
                ),
                if (action != null && !stackAction) ...[
                  const SizedBox(width: AppSpacing.s),
                  action,
                ],
              ],
            );
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                messageRow,
                if (stackAction)
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: action,
                  ),
              ],
            );
          },
        ),
      ),
    );
    final side = math.max(
      AppSpacing.l,
      (MediaQuery.sizeOf(context).width - AppLayout.toastMaxWidth) / 2,
    );

    final snackBar = SnackBar(
      content: snackContent,
      backgroundColor: Colors.transparent,
      elevation: 0,
      padding: EdgeInsets.zero,
      duration: durationOverride ?? duration,
      persist: persist,
      onVisible: onVisible,
      behavior: SnackBarBehavior.floating,
      margin: EdgeInsets.fromLTRB(
        side,
        0,
        side,
        placement == ToastPlacement.aboveComposer
            ? AppLayout.toastBottomChat
            : AppLayout.toastBottom,
      ),
      shape: RoundedRectangleBorder(borderRadius: AppRadius.rS),
    );

    return messenger.showSnackBar(snackBar);
  }

  static double _actionWidth(
    BuildContext context,
    TextButton action,
    String label,
  ) {
    final defaults = action.defaultStyleOf(context);
    final theme = action.themeStyleOf(context);
    T? value<T>(T? Function(ButtonStyle style) get) =>
        (action.style == null ? null : get(action.style!)) ??
        (theme == null ? null : get(theme)) ??
        get(defaults);
    T? resolve<T>(WidgetStateProperty<T>? Function(ButtonStyle style) get) =>
        value((style) => get(style)?.resolve(const <WidgetState>{}));

    final density = value((style) => style.visualDensity)!;
    final minimum = resolve((style) => style.minimumSize)!;
    final maximum = resolve((style) => style.maximumSize)!;
    final constraints = density.effectiveConstraints(
      BoxConstraints(
        minWidth: minimum.width,
        maxWidth: maximum.width,
        minHeight: minimum.height,
        maxHeight: maximum.height,
      ),
    );
    final fixed = resolve((style) => style.fixedSize);
    final padding = resolve(
      (style) => style.padding,
    )!.resolve(Directionality.of(context));
    final painter = TextPainter(
      text: TextSpan(
        text: label,
        style: resolve((style) => style.textStyle)?.copyWith(
          fontWeight: MediaQuery.boldTextOf(context) ? FontWeight.bold : null,
        ),
      ),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      locale: Localizations.maybeLocaleOf(context),
    )..layout();
    final width = constraints.constrainWidth(
      fixed != null && fixed.width.isFinite
          ? fixed.width
          : painter.width +
                padding.horizontal +
                2 * math.max(0, density.baseSizeAdjustment.dx),
    );
    painter.dispose();
    final tapWidth =
        value((style) => style.tapTargetSize) == MaterialTapTargetSize.padded
        ? kMinInteractiveDimension + density.baseSizeAdjustment.dx
        : 0.0;
    return math.max(width, tapWidth);
  }

  static VoidCallback _showErrorBanner(
    BuildContext context, {
    required ScaffoldMessengerState messenger,
    required String dismissLabel,
    required String message,
    String? actionLabel,
    VoidCallback? onAction,
    IconData? icon,
  }) {
    // Callers cleared the queue. Finish the previous banner's exit now so
    // this handle always owns the front notice, even if its route closes fast.
    messenger.removeCurrentMaterialBanner();
    final owner = Object();
    _errorOwners[messenger] = owner;
    void dismiss() {
      if (!messenger.mounted || !identical(_errorOwners[messenger], owner)) {
        return;
      }
      _errorOwners[messenger] = null;
      messenger.removeCurrentMaterialBanner();
    }

    final danger = context.chroma.danger;
    final banner = MaterialBanner(
      content: MediaQuery(
        // MaterialBanner clamps its content to 1.5x. Keep the requested scale
        // here: this surface wraps and must remain readable at 2x too.
        data: MediaQuery.of(context),
        child: Semantics(
          container: true,
          liveRegion: true,
          label: message,
          child: Container(
            key: const ValueKey('app-feedback-error-surface'),
            decoration: BoxDecoration(
              color: danger.withValues(alpha: .14),
              borderRadius: AppRadius.rS,
              border: Border.all(color: danger.withValues(alpha: .45)),
              boxShadow: AppElevation.floatingShadow(context.chroma),
            ),
            padding: const EdgeInsets.all(AppSpacing.l),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      icon ?? AppIcons.errorOutline,
                      color: danger,
                      size: 20,
                    ),
                    const SizedBox(width: AppSpacing.m),
                    Expanded(
                      child: Text(
                        message,
                        style: AppTypography.chatBody.copyWith(color: danger),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: AppSpacing.s),
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: AppSpacing.s,
                  children: [
                    if (actionLabel != null && onAction != null)
                      TextButton(
                        style: TextButton.styleFrom(
                          foregroundColor: danger,
                          minimumSize: const Size(44, 44),
                          visualDensity: VisualDensity.standard,
                        ),
                        onPressed: () {
                          dismiss();
                          onAction();
                        },
                        child: Text(actionLabel),
                      ),
                    TextButton(
                      style: TextButton.styleFrom(
                        foregroundColor: danger,
                        minimumSize: const Size(44, 44),
                        visualDensity: VisualDensity.standard,
                      ),
                      onPressed: dismiss,
                      child: Text(dismissLabel),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
      backgroundColor: Colors.transparent,
      elevation: 0,
      padding: EdgeInsets.zero,
      // MaterialBanner requires an action. The real controls live inside the
      // decorated content; its reserved action slot has no size or semantics.
      actions: const [SizedBox.shrink()],
      forceActionsBelow: true,
      minActionBarHeight: 0,
      overflowAlignment: OverflowBarAlignment.end,
    );
    final notice = messenger.showMaterialBanner(banner);
    unawaited(
      notice.closed.then((_) {
        if (identical(_errorOwners[messenger], owner)) {
          _errorOwners[messenger] = null;
        }
      }),
    );
    return dismiss;
  }
}
