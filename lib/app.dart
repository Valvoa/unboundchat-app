// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import 'core/config/agent_test_config.dart';
import 'core/navigation/navigator_keys.dart';
import 'features/onboarding/presentation/widgets/startup_retry_boundary.dart';
import 'services/logging/app_logger.dart';
import 'services/logging/log_fields.dart';
import 'features/settings/data/providers/download_location_provider.dart';
import 'features/e2e/data/e2e_runtime_provider.dart';
import 'services/hermes/hermes_android_fcm.dart';
import 'core/config/locale_provider.dart';
import 'core/config/paywall_copy.dart';
import 'core/config/theme.dart';
import 'core/config/theme_provider.dart';
import 'core/local_data/local_data_partition_controller.dart';
import 'core/errors/exceptions.dart';
import 'core/navigation/app_router.dart';
import 'services/logging/log_events.dart';
import 'services/window/window_state_service.dart';
import 'shared/providers/easter_eggs_provider.dart';
import 'shared/providers/subscription_presentation_provider.dart';
import 'shared/utils/premium_feature_l10n.dart';
import 'shared/utils/guarded_action.dart';
import 'shared/widgets/app_canvas.dart';
import 'features/settings/presentation/screens/lock_screen.dart';
import 'services/debug_control/agent_test_indicator.dart';
import 'services/background/background_streaming_service.dart';
import 'services/chat/chat_streaming_service.dart';
import 'services/chat/streaming/streaming_orchestrator.dart';
import 'services/hermes/hermes_relay_providers.dart';
import 'services/hermes/hermes_media_picker.dart';
import 'services/privacy/ai_transfer_consent_provider.dart';
import 'services/agent/agent_run_notification_service.dart';
import 'services/security/app_lock_service.dart';
import 'services/subscription/premium_features.dart';
import 'services/subscription/subscription_providers.dart';
import 'shared/widgets/lock_overlay.dart';
import 'shared/widgets/network_status_banner.dart';
import 'shared/widgets/open_rail/pixel_fx_host.dart';
import 'shared/widgets/open_rail/theme_reveal.dart';
import 'shared/widgets/upgrade_gate.dart';

class ChatApp extends ConsumerStatefulWidget {
  const ChatApp({super.key});

  @override
  ConsumerState<ChatApp> createState() => _ChatAppState();
}

class _ChatAppState extends ConsumerState<ChatApp> {
  String? _notificationStringsLocale;
  ProviderSubscription<AsyncValue<void>>? _consentCleanup;
  Completer<void>? _consentCleanupCancelled;

  @override
  void initState() {
    super.initState();
    ref.listenManual(localDataPartitionControllerProvider, (previous, current) {
      _stopConsentCleanup();
      if (!current.isReady) return;
      // Storage maintenance starts only after the ready partition has painted.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            !identical(
              ref.read(localDataPartitionControllerProvider),
              current,
            )) {
          return;
        }
        final cancelled = _consentCleanupCancelled = Completer<void>();
        _consentCleanup = ref.listenManual(
          legacyHermesConsentCleanupProvider(cancelled.future),
          (previous, current) {},
        );
      });
    }, fireImmediately: true);
  }

  @override
  void dispose() {
    _stopConsentCleanup();
    super.dispose();
  }

  void _stopConsentCleanup() {
    _consentCleanupCancelled?.complete();
    _consentCleanupCancelled = null;
    _consentCleanup?.close();
    _consentCleanup = null;
  }

  @override
  Widget build(BuildContext context) {
    final themeSettings = ref.watch(themeSettingsProvider);
    final accent =
        ref.watch(transientAccentProvider) ?? themeSettings.seedColor;
    final isLocked = ref.watch(isAppLockedProvider);
    final isLockResolved = ref.watch(isAppLockResolvedProvider);
    final locale = ref.watch(localeProvider);
    final router = ref.watch(appRouterProvider);
    final localDataPartition = ref.watch(localDataPartitionControllerProvider);
    ref.watch(hermesMediaCapabilityLoggingProvider);
    ref.watch(downloadLocationProvider);
    ref.watch(hermesRelaySessionProvider);
    ref.watch(hermesE2eStartupProvider);

    if (!AgentTestConfig.isActive) {
      // Keep RevenueCat identity and subscription state aligned with Supabase.
      ref.watch(subscriptionAuthLifecycleProvider);
    }

    // Activate the downgrade listener so DowngradeHandler fires only after an
    // authoritative granted → denied transition.
    ref.watch(proDowngradeListenerProvider);

    final downgradePending = ref.watch(downgradeNotificationProvider);
    if (downgradePending &&
        PaywallCopy.showPaidFeatureReminders &&
        isLockResolved &&
        !isLocked &&
        localDataPartition.isReady) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            !ref.read(downgradeNotificationProvider) ||
            !ref.read(isAppLockResolvedProvider) ||
            ref.read(isAppLockedProvider) ||
            !identical(
              ref.read(localDataPartitionControllerProvider),
              localDataPartition,
            )) {
          return;
        }
        // The Navigator overlay is below MaterialApp's localization boundary.
        // Retain the notification until that boundary can accept the route.
        final dialogContext = appNavigatorKey.currentState?.overlay?.context;
        if (dialogContext != null && _showDowngradeDialog(dialogContext)) {
          ref.read(downgradeNotificationProvider.notifier).state = false;
        }
      });
    }

    return MaterialApp.router(
      title: 'UnboundChat',
      debugShowCheckedModeBanner: false,
      routerConfig: router,
      theme: accent != null
          ? AppTheme.fromSeed(accent, Brightness.light)
          : AppTheme.buildLight(),
      darkTheme: accent != null
          ? AppTheme.fromSeed(accent, Brightness.dark)
          : AppTheme.buildDark(),
      themeMode: themeSettings.themeMode,
      // Keep Flutter's usual 200 ms transition except during a captured wave
      // or in System mode, where the reveal replaces the tween.
      themeAnimationDuration: themeSettings.animationDuration(
        capturing: ThemeReveal.isCapturing,
      ),
      locale: locale,
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: AppLocales.supportedLocales,
      localeListResolutionCallback: AppLocales.resolvePreferredLocales,
      builder: (context, child) {
        // Initialize localized strings for background notifications
        final l10n = AppLocalizations.of(context);
        if (l10n != null && _notificationStringsLocale != l10n.localeName) {
          _notificationStringsLocale = l10n.localeName;
          publishHermesNotificationStrings(
            newMessage: l10n.hermesNotificationNewMessage,
            needsInput: l10n.agentRunNotificationNeedsInput,
            channelName: l10n.agentNotificationChannelName,
            channelDescription: l10n.agentNotificationChannelDescription,
            mediaLabels: HermesNotificationMediaLabels(
              image: l10n.hermesNotificationMediaImage,
              video: l10n.hermesNotificationMediaVideo,
              audio: l10n.hermesNotificationMediaAudio,
              voice: l10n.hermesNotificationMediaVoice,
              document: l10n.hermesNotificationMediaDocument,
            ),
          );
        }
        if (l10n != null && localDataPartition.isReady) {
          ref
              .read(backgroundStreamingServiceProvider)
              .setLocalizedStrings(
                BackgroundStreamingStrings(
                  processingTitle: l10n.processingAiResponse,
                  receivingFromModel: (model) =>
                      l10n.receivingResponseFrom(model),
                  receivingGeneric: l10n.receivingAiResponse,
                  responseReadyTitle: l10n.aiResponseReady,
                  responseFailedTitle: l10n.aiResponseFailed,
                  responseReadyInChat: (title) =>
                      l10n.aiResponseReadyInChat(title),
                  responseReadyGeneric: l10n.aiResponseReadyGeneric,
                  responseError: l10n.aiResponseError,
                  genericTitle: l10n.notificationGenericTitle,
                  genericBody: l10n.notificationGenericBody,
                  channelName: l10n.aiCompletionChannelName,
                  channelDescription: l10n.aiCompletionChannelDescription,
                ),
              );
          ref
              .read(agentRunNotificationServiceProvider)
              .setLocalizedStrings(
                AgentRunNotificationStrings(
                  genericTitle: l10n.notificationGenericTitle,
                  genericBody: l10n.notificationGenericBody,
                  finished: l10n.agentRunNotificationFinished,
                  timeCapSummary: l10n.runtimeActivityTimeCapSummary,
                  timeCapNoSummary: l10n.agentRuntimeTimeCapNoSummary,
                  needsInput: l10n.agentRunNotificationNeedsInput,
                  failed: l10n.agentRunNotificationFailed,
                  channelName: l10n.agentRunNotificationChannelName,
                  channelDescription:
                      l10n.agentRunNotificationChannelDescription,
                ),
              );
          ref
              .read(chatStreamingServiceProvider)
              .setLocalizedStrings(
                StreamingStrings(
                  toolIterationLimitReached: (cap) =>
                      l10n.toolIterationLimitReached(cap),
                  responseTruncatedForRepetition:
                      l10n.responseTruncatedForRepetition,
                ),
              );
        }

        // Wrap with lock screen if locked
        Widget content = child ?? const SizedBox.shrink();

        if (!localDataPartition.isReady) {
          content = LocalDataBoundary(
            isError:
                localDataPartition.status == LocalDataPartitionStatus.error,
          );
        }

        if (!isLockResolved) {
          // The lock configuration has not been read yet, so we know neither
          // that content is safe to show nor that a PIN is required. Showing
          // LockScreen here would prompt every user — including those who
          // never enabled a lock — for a PIN they do not have.
          content = const LocalDataBoundary(isError: false);
        } else {
          // Cover the app, don't replace it — see [LockOverlay]. LockScreen
          // paints an opaque AppCanvas, so nothing shows through. The overlay
          // stays mounted in both states so the app below it is never
          // reparented; only the lock slot swaps.
          content = LockOverlay(
            locked: isLocked,
            lock: (_) => LockScreen(
              onUnlock: () {
                // State is managed by AppLockService
              },
            ),
            child: content,
          );
        }

        Widget shell = AppCanvas(child: NetworkAwareWidget(child: content));
        if (AgentTestConfig.isActive) {
          // RepaintBoundary lives INSIDE the indicator so screenshots
          // captured by the agent don't include the harness banner.
          shell = AgentTestIndicator(
            child: RepaintBoundary(
              key: AgentTestConfig.repaintBoundaryKey,
              child: shell,
            ),
          );
        }
        // Android draws edge to edge, so bar icons must follow the app theme
        // (which can differ from the system theme), not the system default.
        final dark = Theme.of(context).brightness == Brightness.dark;
        return PixelFxHost(
          child: EasterEggsBridge(
            child: ThemeRevealHost(
              followSystem: themeSettings.followSystem,
              captureAllowed:
                  isLockResolved && !isLocked && localDataPartition.isReady,
              captureScope: localDataPartition,
              onPlatformBrightnessChanged: (brightness) {
                WindowStateService.setTitleBarDarkMode(
                  themeSettings.titleBarIsDark(brightness),
                );
              },
              child: AnnotatedRegion<SystemUiOverlayStyle>(
                value: SystemUiOverlayStyle(
                  statusBarColor: Colors.transparent,
                  systemNavigationBarColor: Colors.transparent,
                  statusBarIconBrightness: dark
                      ? Brightness.light
                      : Brightness.dark,
                  statusBarBrightness: dark
                      ? Brightness.dark
                      : Brightness.light,
                  systemNavigationBarIconBrightness: dark
                      ? Brightness.light
                      : Brightness.dark,
                ),
                child: shell,
              ),
            ),
          ),
        );
      },
    );
  }

  bool _showDowngradeDialog(BuildContext context) {
    // A downgrade is only meaningful where a subscription is sold. Builds
    // that sell none must never surface expiry, "reverted to free" or
    // resubscribe copy; flip AppConfig.kSubscriptionsEnabled to restore it.
    if (!PaywallCopy.showPaidFeatureReminders) return false;
    final l10n = AppLocalizations.of(context);
    if (l10n == null) return false;

    final unoffered = ref.read(sharedUnofferedPaidFeaturesProvider);
    final paidFeatures = PremiumFeature.values
        .where((f) => f.isPaid && !unoffered.contains(f))
        .toList();

    final watch = Stopwatch()..start();
    final operationId = identityHashCode(watch);
    AppLogger.instance.event(
      LogEvents.subscriptionDowngradeStarted,
      fields: {
        'phase': LogValue.token('notification'),
        'operationId': LogValue.count(operationId),
        'elapsedMs': LogValue.elapsed(watch.elapsed),
      },
    );
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.subscriptionExpired),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.subscriptionRevertedToFree),
            const SizedBox(height: 12),
            ...paidFeatures.map(
              (f) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(
                  children: [
                    Icon(
                      f.icon,
                      size: 18,
                      color: Theme.of(
                        dialogContext,
                      ).colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 8),
                    Text(f.localizedName(l10n)),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            Text(l10n.wouldYouLikeToResubscribe),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(MaterialLocalizations.of(dialogContext).okButtonLabel),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(dialogContext);
              UpgradeGate.show(context);
            },
            child: Text(l10n.resubscribe),
          ),
        ],
      ),
    );
    AppLogger.instance.event(
      LogEvents.subscriptionDowngradeOk,
      fields: {
        'phase': LogValue.token('notification'),
        'operationId': LogValue.count(operationId),
        'elapsedMs': LogValue.elapsed(watch.elapsed),
      },
    );
    return true;
  }
}

class LocalDataBoundary extends ConsumerStatefulWidget {
  const LocalDataBoundary({required this.isError, super.key});

  final bool isError;

  @override
  ConsumerState<LocalDataBoundary> createState() => _LocalDataBoundaryState();
}

class _LocalDataBoundaryState extends ConsumerState<LocalDataBoundary>
    with WidgetsBindingObserver {
  // ChatApp replaces its routed Navigator with this boundary, so the boundary
  // hosts its own for the dialogs it opens. Routed content is never built here.
  final _navigator = GlobalKey<NavigatorState>();
  int _attempts = 1;
  bool _retryUnavailable = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// No Router is mounted to forward system Back to [_navigator]. Closes its
  /// open dialog; without one, Back stays unhandled.
  @override
  Future<bool> didPopRoute() async {
    final navigator = _navigator.currentState;
    if (navigator == null || !navigator.canPop()) return false;
    return navigator.maybePop();
  }

  @override
  Widget build(BuildContext context) {
    // Drop any open account confirmation on lock. Unlocking must not
    // restore an earlier destructive action or its dialog route.
    if (widget.isError &&
        ref.watch(localDataPartitionControllerProvider).accountFailure !=
            null &&
        ref.watch(isAppLockedProvider)) {
      return const SizedBox.shrink();
    }
    return Navigator(
      key: _navigator,
      pages: [
        MaterialPage<void>(
          key: const ValueKey('local_data_boundary'),
          child: _buildContent(context),
        ),
      ],
      // Required with [Navigator.pages]; the only page is never removed.
      onDidRemovePage: (_) {},
    );
  }

  Widget _buildContent(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    // Startup must select its identity before a controller binds admission.
    // Only observe an owner that startup or an interactive cutover created.
    final partition = ref.container.exists(localDataPartitionControllerProvider)
        ? ref.watch(localDataPartitionControllerProvider)
        : null;
    if (partition?.isAccountDeletionPending ?? false) {
      return StartupRetryBoundary(
        isSlow: true,
        step: 'account_deletion',
        errorCode: AppErrorCode.remoteAccountDeletionPending,
        onRetry: () {},
      );
    }
    if (!widget.isError || l10n == null) {
      return Semantics(
        label: l10n?.loading,
        liveRegion: true,
        child: const Center(child: CircularProgressIndicator()),
      );
    }

    final failure = ref.watch(localDataPartitionControllerProvider);
    final errorCode = failure.errorCode;
    final restoreError =
        errorCode == AppErrorCode.databaseRestorePreviousDatabaseAvailable ||
        errorCode == AppErrorCode.databaseRestoreRecoveryUnavailable;
    final message = restoreError
        ? l10n.restoreFailed(l10n.agentFailureRecoveryRetryLater)
        : l10n.unknownError;

    return StartupRetryBoundary(
      key: failure.canStartFresh ? ObjectKey(failure) : null,
      databaseFailure: failure.accountFailure,
      confirmationReason: failure.canStartFresh
          ? l10n.startupStartFreshAccount
          : null,
      onStartFresh: failure.canStartFresh
          ? () => ref
                .read(localDataPartitionControllerProvider.notifier)
                .startFreshForAccount(failure)
          : null,
      step: 'partition',
      errorCode: errorCode,
      body: restoreError ? message : null,
      failedAttempts: _attempts,
      retryUnavailable: _retryUnavailable,
      onRetry: () async {
        // A confirmed switch already rebuilt the graph.
        if (!identical(
          ref.read(localDataPartitionControllerProvider),
          failure,
        )) {
          return;
        }
        final watch = Stopwatch()..start();
        setState(() => _attempts++);
        final result = await runGuardedAction<bool>(
          context,
          event: LogEvents.storageLocalDataPartitionRetryFailed,
          action: ref
              .read(localDataPartitionControllerProvider.notifier)
              .retryFailedOperation,
          failureMessage: (_) => message,
        );
        if (!mounted) return;
        if (result == false) {
          setState(() => _retryUnavailable = true);
          AppLogger.instance.event(
            LogEvents.uiStartupRetryBlocked,
            fields: {
              'errorCode': LogValue.errorCode(
                AppErrorCode.startupRetryUnavailable,
              ),
              'step': LogValue.token('partition'),
              'attempt': LogValue.count(_attempts),
              'elapsedMs': LogValue.elapsed(watch.elapsed),
            },
          );
        } else if (result == true) {
          final current = ref.read(localDataPartitionControllerProvider);
          AppLogger.instance.event(
            current.isReady
                ? LogEvents.uiStartupRetryOk
                : LogEvents.uiStartupRetryFailed,
            fields: {
              'step': LogValue.token('partition'),
              'attempt': LogValue.count(_attempts),
              'elapsedMs': LogValue.elapsed(watch.elapsed),
              if (!current.isReady)
                'errorCode': LogValue.errorCode(
                  current.errorCode ?? AppErrorCode.startupFailed,
                ),
            },
          );
        }
      },
    );
  }
}
