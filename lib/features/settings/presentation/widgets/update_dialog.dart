// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/store_config.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/navigation/update_flow_admission.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/update/update_provider.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/open_rail/pixel_progress.dart';
import '../../../../shared/widgets/open_rail/wait_indicator.dart';
import 'dialog_primitives.dart';

/// Visible check state while a user-requested update lookup is in flight.
Future<void> showUpdateCheckingDialog(
  BuildContext context, {
  void Function(Route<dynamic>)? onRouteCreated,
}) {
  return _showTrackedUpdateDialog<void>(
    context: context,
    barrierDismissible: false,
    onRouteCreated: onRouteCreated,
    builder: (dialogContext) => AppDialog(
      icon: AppIcons.systemUpdate,
      title: AppLocalizations.of(dialogContext)!.checkForUpdates,
      body: PixelHopIndicator(
        label: AppLocalizations.of(dialogContext)!.checking,
      ),
      actions: [
        AppDialogButton(
          label: AppLocalizations.of(dialogContext)!.close,
          variant: AppDialogButtonVariant.ghost,
          onPressed: () => Navigator.pop(dialogContext),
        ),
      ],
    ),
  );
}

/// Shows the update available dialog.
void showUpdateDialog(BuildContext context, WidgetRef ref) {
  _showUpdateDialog(context, ref, fromReturn: false);
}

/// Shows an offer published and admitted on an Android return to Home.
void showReturnUpdateDialog(BuildContext context, WidgetRef ref) {
  _showUpdateDialog(context, ref, fromReturn: true);
}

final _returnOfferOwnershipProvider = Provider<void>((ref) {
  final admission = ref.watch(updateFlowAdmissionProvider);
  ref.listen(updateNotifierProvider, (previous, next) {
    if (previous == null || !next.hasUpdate) return;
    // A check settles by clearing isChecking. The other writers of a new
    // available result replace the offer through Play selection or status.
    if (previous.isChecking && !next.isChecking) return;
    final offer = next.lastResult!;
    if (!identical(previous.lastResult, offer) &&
        admission.isReturnOwned(previous.lastResult)) {
      admission.markReturnOffer(offer);
    }
  });
});

void _showUpdateDialog(
  BuildContext context,
  WidgetRef ref, {
  required bool fromReturn,
}) {
  final state = ref.read(updateNotifierProvider);
  if (!state.hasUpdate || state.updateInfo == null) return;
  final admission = ref.read(updateFlowAdmissionProvider);
  if (fromReturn) {
    ref.read(_returnOfferOwnershipProvider);
    admission.markReturnOffer(state.lastResult!);
  }
  if (admission.hasBlockingOffer(context, state.lastResult)) return;

  final hostContext = context;
  final hostRef = ref;
  final l10n = AppLocalizations.of(context)!;
  final initialInfo = state.updateInfo!;
  final playDialog =
      state.playAction != null || state.lastResult?.playStatusUnknown == true;
  final directReturn =
      fromReturn && ref.read(appUpdateServiceProvider).isDirectAndroidBuild;
  Route<dynamic>? updateRoute;
  var dialogOpen = true;

  void closeUpdateRoute() {
    final route = updateRoute;
    if (!dialogOpen || route == null || !route.isActive) return;
    // Close this dialog alone if another route was opened while awaiting.
    if (route.isCurrent) {
      route.navigator?.pop();
    } else {
      route.navigator?.removeRoute(route);
    }
  }

  _showTrackedUpdateDialog(
    context: context,
    barrierDismissible: !state.isForced,
    offer: state.lastResult,
    onRouteCreated: (route) => updateRoute = route,
    onRouteRetired: (_) => dialogOpen = false,
    builder: (context) => _PlayDialogLifecycle(
      builder: (context, ref, _) {
        final live = ref.watch(updateNotifierProvider);
        final presentsLivePlay =
            playDialog ||
            (live.playAction != null &&
                admission.isReturnOwned(live.lastResult));
        final presented = presentsLivePlay ? live : state;
        final updateInfo = presented.updateInfo ?? initialInfo;
        final forced = presented.isForced;
        if (presentsLivePlay) {
          ref.listen(
            updateNotifierProvider.select((value) => value.hasUpdate),
            (previous, available) {
              if (previous == true && !available) {
                closeUpdateRoute();
              }
            },
          );
        }
        return PopScope(
          canPop: !forced || live.canDismissForcedPlayDialog,
          child: AppDialog(
            icon: forced ? AppIcons.warningAmberRounded : AppIcons.systemUpdate,
            iconColor: forced ? context.chroma.warning : context.chroma.accent,
            title: live.playAction == PlayUpdateAction.restart
                ? l10n.restartToUpdate
                : live.playAction != null
                ? (forced ? l10n.requiredUpdate : l10n.updateAvailable)
                : forced
                ? l10n.requiredUpdate
                : l10n.updateAvailableTitle(updateInfo.version),
            maxWidth: 440,
            body: Consumer(
              builder: (context, ref, _) {
                final currentState = ref.watch(updateNotifierProvider);
                final behindCount = currentState.behindCount;
                final currentVersionText =
                    behindCount != null && behindCount >= 1
                    ? l10n.updateCurrentVersionBehind(
                        presented.currentVersion,
                        behindCount,
                      )
                    : l10n.currentVersion(presented.currentVersion);
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Semantics(
                      liveRegion: currentState.playAction != null,
                      child: Text(
                        currentState.playAction == PlayUpdateAction.restart
                            ? l10n.restartToUpdate
                            : currentState.playAction != null
                            ? currentVersionText
                            : forced
                            ? l10n.requiredUpdateMessage(updateInfo.version)
                            : StoreConfig.isStoreVersion
                            ? l10n.updateAvailableStore
                            : currentVersionText,
                        style: AppTypography.controlValue.copyWith(
                          color: context.chroma.textSecondary,
                        ),
                      ),
                    ),
                    if (updateInfo.releaseNotes != null) ...[
                      const SizedBox(height: AppSpacing.l),
                      Text(
                        l10n.whatsNew.toUpperCase(),
                        style: AppTypography.mono.copyWith(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: context.chroma.textTertiary,
                          letterSpacing: 0.88,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.s),
                      Container(
                        padding: const EdgeInsets.all(AppSpacing.m),
                        decoration: BoxDecoration(
                          color: context.chroma.surfaceRaised,
                          borderRadius: BorderRadius.circular(AppRadius.s),
                          border: Border.all(
                            color: context.chroma.borderSubtle,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (final line
                                in updateInfo.releaseNotes!
                                    .split('\n')
                                    .where((line) => line.trim().isNotEmpty))
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 3,
                                ),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Icon(
                                      AppIcons.check,
                                      size: 16,
                                      color: context.chroma.success,
                                    ),
                                    const SizedBox(width: AppSpacing.s),
                                    Expanded(
                                      child: Text(
                                        line.trim().replaceFirst(
                                          RegExp(r'^[-•*]\s*'),
                                          '',
                                        ),
                                        style: AppTypography.supporting
                                            .copyWith(
                                              color:
                                                  context.chroma.textSecondary,
                                            ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                    if (currentState.isDownloading) ...[
                      const SizedBox(height: AppSpacing.l),
                      if (currentState.playAction != null)
                        PixelHopIndicator(label: l10n.downloading)
                      else
                        PixelProgress(
                          value: currentState.downloadProgress,
                          semanticLabel: l10n.downloadProgress(
                            (currentState.downloadProgress * 100).round(),
                          ),
                        ),
                      if (currentState.playAction == null)
                        const SizedBox(height: AppSpacing.s),
                      if (currentState.playAction == null)
                        Text(
                          l10n.downloadProgress(
                            (currentState.downloadProgress * 100).round(),
                          ),
                          style: AppTypography.supporting.copyWith(
                            color: context.chroma.textTertiary,
                          ),
                        ),
                    ],
                    if (currentState.error != null) ...[
                      const SizedBox(height: AppSpacing.m),
                      _LoggedUpdateErrorCallout(error: currentState.error!),
                    ],
                  ],
                );
              },
            ),
            actions: [
              ..._dismissActions(
                forced,
                live,
                l10n,
                ref,
                closeUpdateRoute,
                presented: directReturn ? presented : null,
              ),
              Consumer(
                builder: (context, ref, _) {
                  final currentState = ref.watch(updateNotifierProvider);
                  if (!currentState.canStartUpdate ||
                      (presentsLivePlay && !currentState.hasUpdate)) {
                    return const SizedBox.shrink();
                  }
                  if (currentState.playAction != null) {
                    return AppDialogButton(
                      label: currentState.playAction == PlayUpdateAction.restart
                          ? l10n.restartToUpdate
                          : l10n.downloadAndInstall,
                      icon: AppIcons.systemUpdate,
                      onPressed: () async {
                        await ref
                            .read(updateNotifierProvider.notifier)
                            .startPlayUpdate();
                        if (!hostContext.mounted) return;
                        final current = hostRef.read(updateNotifierProvider);
                        if (!current.hasUpdate) closeUpdateRoute();
                        // A popped route can retain mounted widgets throughout
                        // its closing animation. Retirement tracks the real close.
                        if (!dialogOpen && current.playUpdateReady) {
                          await _reopenReadyOffer(
                            hostContext,
                            hostRef,
                            admission,
                          );
                        }
                      },
                    );
                  }
                  if (StoreConfig.isStoreVersion) {
                    return AppDialogButton(
                      label: l10n.openStore,
                      icon: AppIcons.store,
                      onPressed: () async {
                        final result = await ref
                            .read(updateNotifierProvider.notifier)
                            .openStorePage();
                        if (result == UpdatePageLaunchResult.opened) {
                          closeUpdateRoute();
                        }
                      },
                    );
                  }
                  if ((Platform.isAndroid &&
                          ref
                              .read(updateNotifierProvider.notifier)
                              .isDirectAndroidBuild) ||
                      (Platform.isWindows &&
                          !updateInfo.canInstallWindowsUpdate)) {
                    return AppDialogButton(
                      label: l10n.updateAvailable,
                      icon: AppIcons.download,
                      onPressed: () async {
                        final result = await ref
                            .read(updateNotifierProvider.notifier)
                            .openDirectDownloadPage();
                        if (result == UpdatePageLaunchResult.opened) {
                          closeUpdateRoute();
                        }
                      },
                    );
                  }
                  if (Platform.isAndroid) {
                    return AppDialogButton(
                      label: l10n.openPlayStore,
                      icon: AppIcons.shop,
                      onPressed: () async {
                        final result = await ref
                            .read(updateNotifierProvider.notifier)
                            .openPlayStore();
                        if (result == UpdatePageLaunchResult.opened) {
                          closeUpdateRoute();
                        }
                      },
                    );
                  }
                  return AppDialogButton(
                    label: l10n.downloadAndInstall,
                    icon: AppIcons.download,
                    onPressed: () {
                      ref
                          .read(updateNotifierProvider.notifier)
                          .downloadAndInstall();
                    },
                  );
                },
              ),
            ],
          ),
        );
      },
    ),
  );
}

List<Widget> _dismissActions(
  bool forced,
  UpdateState live,
  AppLocalizations l10n,
  WidgetRef ref,
  VoidCallback closeUpdateRoute, {
  required UpdateState? presented,
}) {
  return [
    if (!forced &&
        !(live.playAction != null && live.isDownloading) &&
        live.playAction != PlayUpdateAction.restart &&
        live.playAction != PlayUpdateAction.immediate)
      AppDialogButton(
        label: l10n.skipThisVersion,
        variant: AppDialogButtonVariant.ghost,
        onPressed: () {
          ref
              .read(updateNotifierProvider.notifier)
              .skipVersion(presented: presented);
          closeUpdateRoute();
        },
      ),
    if (!forced)
      AppDialogButton(
        label: l10n.remindMeLater,
        variant: AppDialogButtonVariant.ghost,
        onPressed: () {
          ref
              .read(updateNotifierProvider.notifier)
              .dismissForLater(presented: presented);
          closeUpdateRoute();
        },
      ),
  ];
}

Future<void> _reopenReadyOffer(
  BuildContext context,
  WidgetRef ref,
  UpdateFlowAdmission admission,
) async {
  while (context.mounted) {
    final state = ref.read(updateNotifierProvider);
    if (!state.playUpdateReady) return;
    final retiring = admission.blockingOfferRetirement(
      context,
      state.lastResult,
    );
    if (retiring == null) {
      showUpdateDialog(context, ref);
      return;
    }
    await retiring;
    if (!context.mounted) return;
  }
}

Future<T?> _showTrackedUpdateDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  required bool barrierDismissible,
  void Function(Route<dynamic>)? onRouteCreated,
  void Function(Route<dynamic>)? onRouteRetired,
  Object? offer,
}) {
  final admission = ProviderScope.containerOf(
    context,
    listen: false,
  ).read(updateFlowAdmissionProvider);
  VoidCallback? rollback;
  var pushed = false;
  try {
    final result = showAppDialog<T>(
      context: context,
      builder: builder,
      barrierDismissible: barrierDismissible,
      onRouteCreated: (route) {
        rollback = admission.registerUpdateRoute(
          route as TransitionRoute<T>,
          offer: offer == null
              ? null
              : (Navigator.of(context, rootNavigator: true), offer),
        );
        onRouteCreated?.call(route);
      },
      onRouteRetired: onRouteRetired,
    );
    pushed = true;
    return result;
  } finally {
    if (!pushed) rollback?.call();
  }
}

class _PlayDialogLifecycle extends ConsumerStatefulWidget {
  const _PlayDialogLifecycle({required this.builder});

  final Widget Function(BuildContext, WidgetRef, Widget?) builder;

  @override
  ConsumerState<_PlayDialogLifecycle> createState() =>
      _PlayDialogLifecycleState();
}

class _PlayDialogLifecycleState extends ConsumerState<_PlayDialogLifecycle> {
  late final AppLifecycleListener _listener;
  bool _backgrounded = false;

  @override
  void initState() {
    super.initState();
    _listener = AppLifecycleListener(onStateChange: _onLifecycle);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        ref
            .read(updateNotifierProvider.notifier)
            .reconcilePlayDialog(foregroundReturn: true);
      }
    });
  }

  void _onLifecycle(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _backgrounded = true;
    } else if (state == AppLifecycleState.resumed && _backgrounded) {
      _backgrounded = false;
      ref
          .read(updateNotifierProvider.notifier)
          .reconcilePlayDialog(foregroundReturn: true);
    }
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, ref, null);

  @override
  void dispose() {
    _listener.dispose();
    super.dispose();
  }
}

class _LoggedUpdateErrorCallout extends StatefulWidget {
  const _LoggedUpdateErrorCallout({required this.error});

  final String error;

  @override
  State<_LoggedUpdateErrorCallout> createState() =>
      _LoggedUpdateErrorCalloutState();
}

class _LoggedUpdateErrorCalloutState extends State<_LoggedUpdateErrorCallout> {
  @override
  void initState() {
    super.initState();
    _logFailure();
  }

  @override
  void didUpdateWidget(_LoggedUpdateErrorCallout oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.error != oldWidget.error) {
      _logFailure();
    }
  }

  void _logFailure() {
    // The Store action reports a refused launch before updating this callout.
    if (widget.error == AppErrorCode.storeLaunchRefused) return;
    AppLogger.instance.event(
      widget.error == AppErrorCode.remoteOperationOutcomeUnknownUnclassified
          ? LogEvents.settingsUpdateCheckDegraded
          : LogEvents.settingsUpdateDialogFailed,
      error: widget.error,
      stackTrace: StackTrace.current,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return AppCallout(
      tone: CalloutTone.error,
      icon: AppIcons.errorOutline,
      message:
          widget.error == AppErrorCode.remoteOperationOutcomeUnknownUnclassified
          ? l10n.unknownError
          : l10n.updateFailed(l10n.unknownError),
    );
  }
}
