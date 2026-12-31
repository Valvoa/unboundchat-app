// SPDX-License-Identifier: MIT
import '../../../chat/domain/engine_ref.dart';
import '../../../agent/data/providers/agent_engagement_provider.dart';
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_config.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/locale_provider.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/typography.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/storage/secure_storage_service.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/providers/open_source_news_provider.dart';
import '../../../../shared/utils/legal_document_launcher.dart';
import '../../../../shared/widgets/app_canvas.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/animated_ub_logo.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../shared/widgets/open_rail/kit/kicker.dart';
import '../../../../shared/widgets/open_rail/pixel_field.dart';
import '../../../../shared/widgets/open_rail/pixel_fx.dart';
import '../../../byoc/data/agent_setup_policy.dart';
import '../../../e2e/data/e2e_gateway_providers.dart';
import '../../../e2e/presentation/pairing_page.dart';
import '../../../settings/presentation/screens/api_key_setup_screen.dart';
import '../../data/onboarding_admission_provider.dart';
import '../widgets/onboarding_page_indicator.dart';
import '../widgets/onboarding_pages.dart';

/// Keeps the bootstrap read injectable without replacing its timeout policy.
final onboardingPreferencesLoaderProvider =
    Provider<Future<SharedPreferences> Function()>(
      (_) => SharedPreferences.getInstance,
    );

/// Only the first-run flag determines whether onboarding can finish.
final onboardingCompletionWriterProvider =
    Provider<Future<bool> Function(SharedPreferences)>(
      (_) => (prefs) {
        final completion = prefs.setBool('onboarding_completed', true);
        unawaited(OpenSourceNews.markSeen(prefs));
        return completion;
      },
    );

/// Provider to check if onboarding has been completed.
///
/// Riverpod's automatic retry retains Loading while backing off. Startup must
/// expose the read error at its deadline; the home gate owns the Retry action.
final onboardingCompletedProvider = FutureProvider<bool>((ref) async {
  final prefs = await bounded(
    ref.watch(onboardingPreferencesLoaderProvider)(),
    within: InteractionBudgets.storage,
    onTimeout: LogEvents.uiActionTimedOut,
    fields: {'operation': LogValue.token('onboarding_status')},
  );
  return prefs.getBool('onboarding_completed') ?? false;
}, retry: (retryCount, error) => null);

/// Persisted completion state; the eligible pages stay session-local.
class OnboardingNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  Future<void> checkOnboardingStatus() async {
    final prefs = await bounded(
      ref.read(onboardingPreferencesLoaderProvider)(),
      within: InteractionBudgets.storage,
      onTimeout: LogEvents.uiActionTimedOut,
      fields: {'operation': LogValue.token('onboarding_status')},
    );
    if (ref.mounted) state = prefs.getBool('onboarding_completed') ?? false;
  }

  Future<void>? _completion;

  Future<void> completeOnboarding() => _completion ??= _persistCompletion()
      .whenComplete(() => _completion = null);

  Future<void> _persistCompletion() async {
    final prefs = await ref.read(onboardingPreferencesLoaderProvider)();
    if (!await ref.read(onboardingCompletionWriterProvider)(prefs)) {
      throw StateError('Onboarding completion was not saved');
    }
    if (ref.mounted) state = true;
  }
}

final onboardingNotifierProvider = NotifierProvider<OnboardingNotifier, bool>(
  OnboardingNotifier.new,
);

/// Whether onboarding is showing its language step. A prompt that the user
/// must be able to read waits until the language is chosen.
final onboardingLanguageStepProvider = Provider<ValueNotifier<bool>>((ref) {
  final languageStep = ValueNotifier(false);
  ref.onDispose(languageStep.dispose);
  return languageStep;
});

/// Agent-first welcome and start choices with persisted completion storage.
class OnboardingScreen extends ConsumerStatefulWidget {
  const OnboardingScreen({
    required this.onComplete,
    this.initialPage = 0,
    this.debugServerFreeTierEnabled,
    super.key,
  });

  final VoidCallback onComplete;
  @visibleForTesting
  final int initialPage;
  @visibleForTesting
  // Overrides build eligibility without changing the first-run steps.
  final bool? debugServerFreeTierEnabled;

  @visibleForTesting
  static int debugVisibleStepCount({
    required bool systemLocaleSupported,
    required bool serverFreeTierEnabled,
  }) => _buildOnboardingSteps(
    systemLocaleSupported: systemLocaleSupported,
  ).length;

  @override
  ConsumerState<OnboardingScreen> createState() => _OnboardingHostState();
}

class _OnboardingHostState extends ConsumerState<OnboardingScreen> {
  final _navigator = GlobalKey<NavigatorState>();

  @override
  Widget build(BuildContext context) {
    final stack = CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            unawaited(_navigator.currentState!.maybePop()),
      },
      child: NavigatorPopHandler<Object?>(
        onPopWithResult: (result) =>
            unawaited(_navigator.currentState!.maybePop(result)),
        child: Navigator(
          key: _navigator,
          onGenerateRoute: (_) => platformPageRoute(
            builder: (_) => _OnboardingFlow(configuration: widget),
          ),
        ),
      ),
    );
    // The startup shell withholds its routed Navigator during first run.
    // Dispatch here before GoRouter tries to inspect that unmounted shell.
    return Router.maybeOf(context) == null
        ? stack
        : BackButtonListener(
            onBackButtonPressed: () => _navigator.currentState!.maybePop(),
            child: stack,
          );
  }
}

class _OnboardingFlow extends ConsumerStatefulWidget {
  const _OnboardingFlow({required this.configuration});

  final OnboardingScreen configuration;

  @override
  ConsumerState<_OnboardingFlow> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends ConsumerState<_OnboardingFlow>
    with SingleTickerProviderStateMixin {
  late final PageController _pages;
  late final AnimationController _artHop;
  late final List<OnboardingPageKind> _steps;
  late int _page;
  late final ValueNotifier<bool> _languageStep;
  bool _initialEntrance = true;
  bool _forward = true;
  bool _finishing = false;
  bool _routing = false;
  String? _routingChoice;
  bool _startObserved = false;
  Object? _observedAdmissionError;
  bool get _busy => _finishing || _routing;
  final GlobalKey _finishKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    _artHop = AnimationController(
      vsync: this,
      duration: AppMotionFx.onboardingArtHop,
    );
    _steps = _buildOnboardingSteps(
      systemLocaleSupported: ref
          .read(localeProvider.notifier)
          .isSystemLocaleSupported(),
    );
    _page = widget.configuration.initialPage.clamp(0, _steps.length - 1);
    _pages = PageController(initialPage: _page);
    _languageStep = ref.read(onboardingLanguageStepProvider)
      ..value = _steps[_page] == OnboardingPageKind.language;
  }

  @override
  void dispose() {
    _languageStep.value = false;
    _pages.dispose();
    _artHop.dispose();
    super.dispose();
  }

  void _goTo(int page) {
    if (_busy || page < 0 || page >= _steps.length || page == _page) {
      return;
    }
    _forward = page > _page;
    if (AppMotion.reduce(context) || (page - _page).abs() > 1) {
      _pages.jumpToPage(page);
    } else {
      _pages.animateToPage(
        page,
        duration: AppMotionFx.onboardingPage,
        curve: AppMotion.easeOut,
      );
    }
  }

  void _onPageChanged(int page) {
    if (_finishing) return;
    _forward = page > _page;
    _languageStep.value = _steps[page] == OnboardingPageKind.language;
    setState(() {
      _page = page;
      // PageView has already exposed the incoming copy before this callback.
      // Replaying E17 here would hide content the user has just seen.
      _initialEntrance = false;
    });
    if (!AppMotion.reduce(context)) {
      _artHop.forward(from: 0);
    }
  }

  HermesEngine? _pairedEngine;

  Future<void> _completeOnboarding({String? choice, Stopwatch? watch}) async {
    if (_finishing) return;
    setState(() => _finishing = true);
    final target = _finishKey.currentContext;
    if (target != null) {
      PixelFx.burstAt(
        context,
        target: target,
        spec: PixelBurst.onboardingFinish,
      );
    }
    if (!AppMotion.reduce(context)) {
      await Future<void>.delayed(AppMotionFx.onboardingFinishDelay);
    }
    if (!mounted) return;
    final stopwatch = Stopwatch()..start();
    AppLogger.instance.event(LogEvents.uiOnboardingFinishStarted);
    final saved = await runGuardedAction<bool>(
      context,
      event: LogEvents.uiOnboardingFinishTimedOut,
      fields: {
        'operation': LogValue.token('onboarding_finish'),
        'errorCode': LogValue.errorCode(
          AppErrorCode.onboardingCompletionUnconfirmed,
        ),
      },
      action: () async {
        await ref
            .read(onboardingNotifierProvider.notifier)
            .completeOnboarding();
        return true;
      },
      within: InteractionBudgets.storage,
      setBusy: (busy) => setState(() => _finishing = busy),
      failureMessage: (l10n) => l10n.unknownError,
    );
    if (saved == true && mounted) {
      AppLogger.instance.event(
        LogEvents.uiOnboardingFinishOk,
        fields: {'elapsedMs': LogValue.elapsed(stopwatch.elapsed)},
      );
      if (choice != null && watch != null) {
        AppLogger.instance.event(
          LogEvents.uiOnboardingChoiceOk,
          fields: {
            'choice': LogValue.token(choice),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
      }
      final router = choice == 'start_chat' || choice == 'agent_pairing'
          ? GoRouter.maybeOf(context)
          : null;
      widget.configuration.onComplete();
      router?.go(
        NewChatRoute(
          agentEngine: choice == 'agent_pairing' ? _pairedEngine : null,
          autofocus: true,
        ).location,
      );
    }
  }

  Future<void> _runChoice(
    String choice,
    Future<bool> Function() navigate,
  ) async {
    if (_busy) return;
    final analyticsChoice = switch (choice) {
      'start_chat' => 'chat',
      'agent_pairing' || 'agent_add_code' => 'connect',
      'cloud' => 'cloud',
      'api_key' => 'api_key',
      'skip' => 'skip',
      _ => null,
    };
    if (analyticsChoice != null) {
      ref.read(onboardingChoiceAnalyticsProvider)(analyticsChoice);
    }
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.uiOnboardingChoiceObserved,
      fields: {'choice': LogValue.token(choice)},
    );
    setState(() {
      _routing = true;
      _routingChoice = choice;
    });
    try {
      final complete = await navigate();
      if (!mounted) return;
      if (complete) {
        await _completeOnboarding(choice: choice, watch: watch);
      } else {
        AppLogger.instance.event(
          LogEvents.uiOnboardingChoiceCancelled,
          fields: {
            'choice': LogValue.token(choice),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
      }
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.uiActionTimedOut
            : LogEvents.uiActionFailed,
        error: error,
        fields: {
          'operation': LogValue.token('onboarding_choice'),
          'choice': LogValue.token(choice),
          'causeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.onboardingChoiceFailed),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      if (mounted) {
        AppFeedback.error(context, AppLocalizations.of(context)!.unknownError);
      }
    } finally {
      if (mounted) {
        setState(() {
          _routing = false;
          _routingChoice = null;
        });
      }
    }
  }

  Future<void> _openApiKeySetup() => _runChoice('api_key', () async {
    final result = await Navigator.push<bool>(
      context,
      platformPageRoute(
        builder: (context) =>
            const ApiKeySetupScreen(provider: ApiProvider.openRouter),
      ),
    );
    return result == true;
  });

  Future<void> _openAgentPairing() => _runChoice('agent_pairing', () async {
    _pairedEngine = null;
    final engine = await Navigator.push<HermesEngine>(
      context,
      platformPageRoute(
        builder: (_) => E2ePairingPage(
          onAgentPaired: (engine) => Navigator.of(context).pop(engine),
        ),
      ),
    );
    if (!mounted || engine == null) {
      return false;
    }
    final paired = await bounded(
      ref.read(hermesE2eGatewaysProvider.future),
      within: InteractionBudgets.storage,
      onTimeout: LogEvents.uiActionTimedOut,
      fields: {
        'operation': LogValue.token('onboarding_pairing_status'),
        'errorCode': LogValue.errorCode(AppErrorCode.onboardingChoiceFailed),
      },
    );
    if (!paired.containsKey(engine.gatewayId)) return false;
    _pairedEngine = engine;
    return true;
  });

  Widget _pageAt(
    int index,
    Locale locale,
    AppLocalizations l10n,
    double? heroWidth,
    bool manualOffered,
    bool freeChatOffered,
    bool chatOffered,
    OnboardingAdmissionFailure? admissionFailure,
    bool admissionRetryBusy,
  ) => OnboardingPage(
    key: ValueKey('${_steps[index]}-$index'),
    kind: _steps[index],
    activeLocale: locale,
    forward: _forward,
    replay: index == _page && _initialEntrance ? 0 : -1,
    heroWidth: heroWidth,
    manualOffered: manualOffered,
    freeChatOffered: freeChatOffered,
    chatOffered: chatOffered,
    admissionFailure: admissionFailure,
    admissionRetryBusy: admissionRetryBusy,
    onAdmissionRetry: () =>
        unawaited(ref.read(onboardingAdmissionRetryProvider.notifier).retry()),
    routingChoice: _routingChoice,
    onConnect: _busy ? null : _openAgentPairing,
    onChat: _busy
        ? null
        : freeChatOffered
        ? () => _runChoice('start_chat', () async => true)
        : _openApiKeySetup,
    onApiKey: _busy ? null : _openApiKeySetup,
    onAddCodePaired: () =>
        unawaited(_runChoice('agent_add_code', () async => true)),
    onLanguageSelected: (choice) =>
        ref.read(localeProvider.notifier).setLocale(choice),
    benefits: [
      (AppIcons.server, l10n.onboardingBenefitAgent),
      (AppIcons.lockOutline, l10n.onboardingBenefitEncrypted),
      (AppIcons.keyOutlined, l10n.onboardingBenefitApiKey),
    ],
    noAccountRequired: l10n.onboardingNoAccountRequired,
  );

  Widget _art(AppLocalizations l10n) => SizedBox.square(
    dimension: 300,
    // Updating placement during paint avoids scheduling the enclosing
    // LayoutBuilder (and repainting its static atmosphere) on every hop tick.
    child: RepaintBoundary(
      child: Flow(
        clipBehavior: Clip.none,
        delegate: _OnboardingArtHop(
          _artHop,
          reduced: AppMotion.reduce(context),
        ),
        children: [
          AnimatedUbLogo(
            dimension: 300,
            intro: true,
            alive: true,
            interactive: true,
            semanticLabel: l10n.appTitle,
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final locale =
        ref.watch(localeProvider) ??
        ref.read(localeProvider.notifier).getEffectiveLocale();
    final current = _steps[_page];
    // First run follows the existing Apple policy; Settings keeps its own paths.
    final chatOffered = ref.watch(agentSetupOfferedProvider);
    final admission = ref.watch(onboardingManualAdmissionProvider);
    final admissionProblem = ref.watch(onboardingAdmissionProblemProvider);
    final admissionRetryBusy = ref.watch(onboardingAdmissionRetryProvider);
    final manualOffered =
        !admission.isLoading && admission.asData?.value == true;
    final freeChatOffered =
        chatOffered &&
        manualOffered &&
        (widget.configuration.debugServerFreeTierEnabled ??
            AppConfig.kServerFreeTierEnabled);
    // The eventual eligibility decision is observed once; the live projection
    // keeps the offered cards in sync while the protected Guest key resolves.
    final settled = !admission.isLoading;
    if (current == OnboardingPageKind.start &&
        settled &&
        admissionProblem != null &&
        !identical(admission.error, _observedAdmissionError)) {
      _observedAdmissionError = admission.error;
      AppLogger.instance.event(
        LogEvents.uiOnboardingStartDegraded,
        fields: {
          'manualOffered': LogValue.flag(false),
          'freeChatOffered': LogValue.flag(false),
          'causeType': LogValue.errorType(admission.error!),
          'errorCode': LogValue.errorCode(admissionProblem.errorCode),
        },
      );
    }
    if (current == OnboardingPageKind.start && settled && !_startObserved) {
      _startObserved = true;
      final reason = ref.read(onboardingAdmissionReasonProvider);
      AppLogger.instance.event(
        LogEvents.uiOnboardingStartObserved,
        fields: {
          'manualOffered': LogValue.flag(manualOffered),
          'freeChatOffered': LogValue.flag(freeChatOffered),
          'chatOffered': LogValue.flag(chatOffered),
          'reason': LogValue.token(reason),
          'platform': LogValue.token(defaultTargetPlatform.name),
        },
      );
    }
    final last = _page == _steps.length - 1;
    final digits = NumberFormat('00', locale.toLanguageTag());
    final stepLabel =
        '${digits.format(_page + 1)} / ${digits.format(_steps.length)}';
    Widget primary() => SizedBox(
      key: _finishKey,
      child: CtaButton(
        label: l10n.continueButton,
        trailingIcon: AppIcons.arrowRightNav,
        onPressed: _busy ? null : () => _goTo(_page + 1),
        busy: _busy,
      ),
    );
    Widget back() => Opacity(
      opacity: _busy ? .55 : 1,
      child: TextButton(
        onPressed: _busy ? null : () => _goTo(_page - 1),
        child: Text(l10n.back),
      ),
    );
    Widget dots({bool centered = false}) => OnboardingPageIndicator(
      centerMarks: centered,
      totalSteps: _steps.length,
      currentStep: _page + 1,
      onStepTap: _busy ? null : _goTo,
    );

    return Scaffold(
      backgroundColor: context.chroma.canvas,
      body: AppCanvas(
        tone: AppCanvasTone.atmospheric,
        child: PixelField(
          child: SafeArea(
            child: LayoutBuilder(
              builder: (context, size) {
                final wide = size.maxWidth >= 760;
                final scrollbarGutter = wide
                    ? onboardingDesktopScrollbarGutter(context)
                    : 0.0;
                return Column(
                  children: [
                    Padding(
                      padding: EdgeInsetsDirectional.fromSTEB(
                        wide ? 28 : 20,
                        18,
                        wide ? 28 : 20,
                        0,
                      ),
                      child: Row(
                        children: [
                          if (!wide) ...[
                            AnimatedUbLogo(
                              dimension: 36,
                              intro: true,
                              semanticLabel: l10n.appTitle,
                            ),
                            const SizedBox(width: 16),
                          ],
                          Expanded(
                            child: Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: Kicker(stepLabel),
                            ),
                          ),
                          Opacity(
                            opacity: _busy ? .55 : 1,
                            child: TextButton(
                              key: const ValueKey('onboarding_skip'),
                              onPressed: _busy
                                  ? null
                                  : last
                                  ? () => _runChoice('skip', () async => true)
                                  : () => _goTo(_steps.length - 1),
                              child: Text(l10n.skip),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: wide
                          ? Center(
                              // The column's end edge lines up with "Back";
                              // the desktop scrollbar and its gap take the
                              // outer margin past it, mirrored at the start
                              // so the row stays centred.
                              child: ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxWidth: 1040 + 2 * scrollbarGutter,
                                ),
                                child: Padding(
                                  padding: EdgeInsetsDirectional.only(
                                    start: scrollbarGutter,
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Stack(
                                          children: [
                                            Center(child: _art(l10n)),
                                            Align(
                                              alignment: AlignmentDirectional
                                                  .bottomStart,
                                              child: Padding(
                                                padding:
                                                    EdgeInsetsDirectional.fromSTEB(
                                                      Directionality.of(
                                                                context,
                                                              ) ==
                                                              ui
                                                                  .TextDirection
                                                                  .rtl
                                                          ? 20
                                                          : 0,
                                                      0,
                                                      Directionality.of(
                                                                context,
                                                              ) ==
                                                              ui
                                                                  .TextDirection
                                                                  .rtl
                                                          ? 20
                                                          : 0,
                                                      20,
                                                    ),
                                                child: Text(
                                                  OnboardingPage.caption(
                                                    current,
                                                    l10n,
                                                  ).toUpperCase(),
                                                  style: AppTypography.kicker.copyWith(
                                                    fontFamily:
                                                        onboardingHasNonLatin(
                                                          OnboardingPage.caption(
                                                            current,
                                                            l10n,
                                                          ),
                                                        )
                                                        ? AppTypography
                                                              .fontFamily
                                                        : null,
                                                    fontFamilyFallback:
                                                        onboardingScriptFontFallback,
                                                    color: context
                                                        .chroma
                                                        .textTertiary,
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: 56),
                                      SizedBox(
                                        width: 440 + scrollbarGutter,
                                        child: PageView.builder(
                                          controller: _pages,
                                          physics: AppMotion.reduce(context)
                                              ? const NeverScrollableScrollPhysics()
                                              : null,
                                          onPageChanged: _onPageChanged,
                                          itemCount: _steps.length,
                                          itemBuilder: (context, index) =>
                                              _pageAt(
                                                index,
                                                locale,
                                                l10n,
                                                size.maxWidth,
                                                manualOffered,
                                                freeChatOffered,
                                                chatOffered,
                                                admissionProblem?.kind,
                                                admissionRetryBusy,
                                              ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            )
                          : PageView.builder(
                              controller: _pages,
                              // Count the initial horizontal movement even when
                              // the welcome copy can also scroll vertically.
                              dragStartBehavior:
                                  current == OnboardingPageKind.welcome
                                  ? DragStartBehavior.down
                                  : DragStartBehavior.start,
                              physics: AppMotion.reduce(context)
                                  ? const NeverScrollableScrollPhysics()
                                  : null,
                              onPageChanged: _onPageChanged,
                              itemCount: _steps.length,
                              itemBuilder: (context, index) => _pageAt(
                                index,
                                locale,
                                l10n,
                                null,
                                manualOffered,
                                freeChatOffered,
                                chatOffered,
                                admissionProblem?.kind,
                                admissionRetryBusy,
                              ),
                            ),
                    ),
                    Padding(
                      padding: EdgeInsetsDirectional.fromSTEB(
                        wide ? 32 : 28,
                        8,
                        wide ? 32 : 28,
                        24,
                      ),
                      child: Center(
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: wide ? 1040 : 488,
                          ),
                          child: Column(
                            children: [
                              if (wide)
                                Row(
                                  children: [
                                    dots(),
                                    const Spacer(),
                                    if (current != OnboardingPageKind.start)
                                      primary(),
                                    if (_page > 0) ...[
                                      const SizedBox(width: 8),
                                      back(),
                                    ],
                                  ],
                                )
                              else
                                Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    Center(child: dots(centered: true)),
                                    const SizedBox(height: 16),
                                    if (current != OnboardingPageKind.start)
                                      primary(),
                                    if (_page > 0) back(),
                                  ],
                                ),
                              if (last)
                                _LegalFootnote(
                                  l10n: l10n,
                                  onTerms: () => openLegalDocument(
                                    context,
                                    LegalDocument.terms,
                                  ),
                                  onPrivacy: () => openLegalDocument(
                                    context,
                                    LegalDocument.privacy,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _OnboardingArtHop extends FlowDelegate {
  _OnboardingArtHop(this.progress, {required this.reduced})
    : super(repaint: progress);

  final Animation<double> progress;
  final bool reduced;

  @override
  void paintChildren(FlowPaintingContext context) {
    final t = progress.value;
    final peak = t < .4
        ? AppMotion.easeSpring.transform(t / .4)
        : 1 - AppMotion.easeSpring.transform((t - .4) / .6);
    final amount = reduced ? 0.0 : peak.clamp(0.0, 1.0);
    final center = context.getChildSize(0)!.center(Offset.zero);
    context.paintChild(
      0,
      transform: Matrix4.identity()
        ..translateByDouble(0, -18 * amount, 0, 1)
        ..translateByDouble(center.dx, center.dy, 0, 1)
        ..rotateZ(-3 * math.pi / 180 * amount)
        ..translateByDouble(-center.dx, -center.dy, 0, 1),
    );
  }

  @override
  bool shouldRepaint(_OnboardingArtHop oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.reduced != reduced;
}

List<OnboardingPageKind> _buildOnboardingSteps({
  required bool systemLocaleSupported,
}) => [
  if (!systemLocaleSupported) OnboardingPageKind.language,
  OnboardingPageKind.welcome,
  OnboardingPageKind.start,
];

class _LegalFootnote extends StatelessWidget {
  const _LegalFootnote({
    required this.l10n,
    required this.onTerms,
    required this.onPrivacy,
  });
  final AppLocalizations l10n;
  final VoidCallback onTerms;
  final VoidCallback onPrivacy;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Text(
        l10n.onboardingTermsAndPrivacy,
        textAlign: TextAlign.center,
        style: AppTypography.supporting.copyWith(
          color: context.chroma.textTertiary,
        ),
      ),
      Wrap(
        alignment: WrapAlignment.center,
        spacing: 0,
        runSpacing: 0,
        children: [
          TextButton(onPressed: onTerms, child: Text(l10n.termsOfService)),
          TextButton(onPressed: onPrivacy, child: Text(l10n.privacyPolicy)),
        ],
      ),
    ],
  );
}
