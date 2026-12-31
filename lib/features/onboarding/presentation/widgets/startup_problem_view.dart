// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../shared/widgets/open_rail/open_corner.dart';
import '../../../../shared/widgets/open_rail/wait_indicator.dart';
import '../../../../shared/widgets/unbound_logo.dart';

/// The approved recovery composition, independent of storage and navigation.
class StartupProblemView extends StatelessWidget {
  const StartupProblemView({
    required this.code,
    required this.version,
    required this.onRetry,
    required this.onExport,
    required this.onCopy,
    this.lostKey = false,
    this.isSlow = false,
    this.slowLong = false,
    this.attempts = 1,
    this.busy = false,
    this.freshFailed = false,
    this.retryUnavailable = false,
    this.restartRequired = false,
    this.body,
    this.onStartFresh,
    this.onCloseApp,
    this.noticeFocus,
    super.key,
  });

  final String code;
  final String version;
  final VoidCallback onRetry;
  final VoidCallback onExport;
  final VoidCallback onCopy;
  final bool lostKey;
  final bool isSlow;
  final bool slowLong;
  final int attempts;
  final bool busy;
  final bool freshFailed;
  final bool retryUnavailable;

  /// Only a new process can recover, so the view offers no in-app retry.
  final bool restartRequired;
  final String? body;
  final VoidCallback? onStartFresh;

  /// Ends the process for [restartRequired]; unused on iOS.
  final VoidCallback? onCloseApp;
  final FocusNode? noticeFocus;

  bool get _freshPrimary => lostKey && (attempts >= 2 || busy || freshFailed);

  Widget _log(BuildContext context, {bool start = false}) {
    final l = AppLocalizations.of(context)!;
    return Align(
      alignment: start ? AlignmentDirectional.centerStart : Alignment.center,
      child: TextButton.icon(
        style: TextButton.styleFrom(
          foregroundColor: context.chroma.textSecondary,
          minimumSize: const Size(44, kMinInteractiveDimension),
          textStyle: AppTypography.controlLabel,
        ),
        onPressed: busy ? null : onExport,
        icon: Icon(
          PlatformUI.isMobile ? AppIcons.share : AppIcons.download,
          size: 16,
        ),
        label: Text(PlatformUI.isMobile ? l.startupShareLog : l.startupSaveLog),
      ),
    );
  }

  Widget _footer(BuildContext context) {
    final c = context.chroma;
    final l = AppLocalizations.of(context)!;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        const SizedBox(width: 44),
        Flexible(
          child: Semantics(
            label: l.startupErrorCodeSemantics(code, version),
            excludeSemantics: true,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: '${l.startupErrorCodeLabel} ',
                        style: AppTypography.note.copyWith(
                          color: c.textTertiary,
                        ),
                      ),
                      TextSpan(
                        text: code,
                        style: AppTypography.metaMono.copyWith(
                          color: c.textSecondary,
                        ),
                      ),
                    ],
                  ),
                  textAlign: TextAlign.center,
                ),
                Text(
                  version,
                  textAlign: TextAlign.center,
                  style: AppTypography.metaMono.copyWith(color: c.textTertiary),
                ),
              ],
            ),
          ),
        ),
        Semantics(
          label: '${l.startupCopyErrorCode} $code',
          button: true,
          excludeSemantics: true,
          onTap: onCopy,
          child: IconButton(
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            tooltip: l.startupCopyErrorCode,
            icon: Icon(AppIcons.copy, size: 16, color: c.textSecondary),
            onPressed: onCopy,
          ),
        ),
      ],
    );
  }

  List<Widget> _intro(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final c = context.chroma;
    final lostKey = this.lostKey && !restartRequired;
    final notice = restartRequired
        ? null
        : freshFailed
        ? l.startupStartFreshFailed
        : lostKey && attempts >= 2
        ? l.startupLostKeyRetried(attempts)
        : !lostKey && (attempts >= 3 || retryUnavailable)
        ? l.startupFailedRetried(attempts)
        : null;
    return [
      const Align(
        alignment: AlignmentDirectional.centerStart,
        child: UnboundLogo(dimension: 40),
      ),
      const SizedBox(height: 24),
      Semantics(
        header: true,
        child: Text(
          restartRequired
              ? l.startupRestartRequiredTitle
              : lostKey
              ? l.startupLostKeyTitle
              : l.startupFailedTitle,
          style: AppTypography.screenTitle.copyWith(color: c.textPrimary),
        ),
      ),
      const SizedBox(height: 12),
      Text(
        restartRequired
            ? l.startupRestartRequiredBody
            : body ?? (lostKey ? l.startupLostKeyBody : l.startupFailedBody),
        style: AppTypography.stubBody.copyWith(color: c.textSecondary),
      ),
      const SizedBox(height: 16),
      if (code == AppErrorCode.accountDeletionFailed ||
          code == AppErrorCode.localAccountDeletionCutoverFailed ||
          code == AppErrorCode.remoteAccountDeletionPending)
        Text(l.syncAccountWipeHandlingFailed, style: AppTypography.stubBody)
      else
        _StartupFact(
          title: l.startupNothingDeleted,
          subtitle: lostKey ? l.startupLostKeyFact : l.startupFailedFact,
        ),
      if (restartRequired) ...[
        if (_isIos(context)) ...[
          const SizedBox(height: 12),
          Semantics(
            container: true,
            excludeSemantics: true,
            label: '${l.startupCloseAppIosTitle}. ${l.startupCloseAppIosSteps}',
            child: _StartupFact(
              title: l.startupCloseAppIosTitle,
              subtitle: l.startupCloseAppIosSteps,
              icon: AppIcons.smartphone,
              tileColor: c.surfaceRaised,
              iconColor: c.textSecondary,
            ),
          ),
        ],
        const SizedBox(height: 12),
        Text(
          l.startupRestartRequiredPersist,
          style: AppTypography.note.copyWith(color: c.textTertiary),
        ),
      ],
      if (notice != null) ...[
        const SizedBox(height: 12),
        Focus(
          focusNode: noticeFocus,
          skipTraversal: true,
          child: Semantics(
            liveRegion: true,
            focusable: true,
            container: true,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: freshFailed ? c.dangerContainer : c.warningContainer,
                borderRadius: AppRadius.rM,
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    freshFailed ? AppIcons.errorOutline : AppIcons.warning,
                    size: 18,
                    color: freshFailed ? c.danger : c.warning,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      notice,
                      style: AppTypography.supporting.copyWith(
                        color: c.textPrimary,
                        height: 1.45,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    ];
  }

  static bool _isIos(BuildContext context) =>
      Theme.of(context).platform == TargetPlatform.iOS;

  /// iOS shows the steps card instead; an app may not end itself there.
  List<Widget> _closeAction(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    return [
      CtaButton(
        key: const ValueKey('startup_close_app'),
        label: l.startupCloseApp,
        icon: AppIcons.close,
        autofocus: true,
        onPressed: onCloseApp,
      ),
      const SizedBox(height: 6),
      Text(
        l.startupCloseAppHint,
        textAlign: TextAlign.center,
        style: AppTypography.note.copyWith(color: context.chroma.textTertiary),
      ),
    ];
  }

  Widget _actions(BuildContext context, {required bool wide}) {
    final l = AppLocalizations.of(context)!;
    final retry = CtaButton(
      key: const ValueKey('startup_retry'),
      label: l.startupTryAgain,
      icon: AppIcons.refresh,
      autofocus: !_freshPrimary,
      variant: _freshPrimary ? CtaVariant.secondary : CtaVariant.primary,
      onPressed: busy ? null : onRetry,
    );
    final fresh = CtaButton(
      key: const ValueKey('startup_fresh'),
      label: l.startupStartFresh,
      variant: _freshPrimary ? CtaVariant.primary : CtaVariant.secondary,
      busy: busy,
      busyLabel: l.startupStartFreshBusy,
      onPressed: busy ? null : onStartFresh,
    );
    final primary = _freshPrimary ? fresh : retry;
    final secondary = _freshPrimary ? retry : fresh;
    // Visual order on wide screens follows the desktop trailing-primary rule.
    // Ordered traversal still starts with the primary action.
    Widget ordered(Widget child, double order) =>
        FocusTraversalOrder(order: NumericFocusOrder(order), child: child);
    return FocusTraversalGroup(
      policy: OrderedTraversalPolicy(),
      child: wide
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (lostKey) ...[
                  Expanded(child: ordered(secondary, 2)),
                  const SizedBox(width: 12),
                ],
                Expanded(child: ordered(primary, 1)),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ordered(primary, 1),
                if (lostKey) ...[
                  const SizedBox(height: 10),
                  ordered(secondary, 2),
                ],
              ],
            ),
    );
  }

  Widget _slow(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final c = context.chroma;
    return CustomScrollView(
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(24, 24, 24, 12),
          sliver: SliverFillRemaining(
            hasScrollBody: false,
            child: Column(
              children: [
                Expanded(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 400),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const PixelHopIndicator(),
                          const SizedBox(height: 24),
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              l.startupTakingLonger,
                              textAlign: TextAlign.center,
                              style: AppTypography.sheetTitle.copyWith(
                                color: c.textPrimary,
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            slowLong
                                ? l.startupSlowLongBody
                                : l.startupSlowBody,
                            textAlign: TextAlign.center,
                            style: AppTypography.stubBody.copyWith(
                              color: c.textSecondary,
                            ),
                          ),
                          if (slowLong) ...[
                            const SizedBox(height: 16),
                            _log(context),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
                if (slowLong) ...[const SizedBox(height: 24), _footer(context)],
              ],
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: context.chroma.canvas,
    body: SafeArea(
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (isSlow) return _slow(context);
          if (constraints.maxWidth >= 600) {
            return Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(32),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      OpenCornerBox(
                        animatePixels: false,
                        radius: AppRadius.l,
                        background: context.chroma.surface,
                        padding: const EdgeInsets.fromLTRB(32, 32, 32, 20),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            ..._intro(context),
                            const SizedBox(height: 24),
                            if (!restartRequired)
                              _actions(context, wide: true)
                            else if (!_isIos(context))
                              ..._closeAction(context),
                            if (!restartRequired || !_isIos(context))
                              const SizedBox(height: 12),
                            Divider(
                              height: 1,
                              color: context.chroma.borderSubtle,
                            ),
                            const SizedBox(height: 4),
                            _log(context, start: true),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                      _footer(context),
                    ],
                  ),
                ),
              ),
            );
          }
          return CustomScrollView(
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(24, 40, 24, 0),
                sliver: SliverFillRemaining(
                  hasScrollBody: false,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      ..._intro(context),
                      const Spacer(),
                      const SizedBox(height: 24),
                      if (!restartRequired)
                        _actions(context, wide: false)
                      else if (!_isIos(context))
                        ..._closeAction(context),
                      const SizedBox(height: 4),
                      _log(context),
                      _footer(context),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    ),
  );
}

class _StartupFact extends StatelessWidget {
  const _StartupFact({
    required this.title,
    required this.subtitle,
    this.icon,
    this.tileColor,
    this.iconColor,
  });
  final String title;
  final String subtitle;
  final IconData? icon;
  final Color? tileColor;
  final Color? iconColor;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: AppRadius.rM,
        border: Border.all(color: c.borderSubtle),
      ),
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: tileColor ?? c.successContainer,
              borderRadius: BorderRadius.circular(AppRadius.button),
            ),
            child: Icon(
              icon ?? AppIcons.shieldCheck,
              size: 18,
              color: iconColor ?? c.success,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: AppTypography.rowTitle.copyWith(color: c.textPrimary),
                ),
                Text(
                  subtitle,
                  style: AppTypography.note.copyWith(color: c.textTertiary),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
