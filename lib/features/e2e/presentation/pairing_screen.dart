// SPDX-License-Identifier: MIT
import '../../../core/navigation/app_routes.dart';
import 'package:go_router/go_router.dart';
import '../../chat/domain/engine_ref.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/async/bounded.dart';
import '../../../core/config/app_chroma.dart';
import '../../../core/config/app_icons.dart';
import '../../../core/config/backend_build_profile.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/widgets/section_header.dart';
import '../../../core/config/spacing.dart';
import '../../../core/config/typography.dart';
import '../../../l10n/app_localizations.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../shared/widgets/app_feedback.dart';
import '../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../shared/widgets/open_rail/kit/note.dart';
import '../../../shared/widgets/open_rail/kit/state_card.dart';
import '../../../shared/widgets/open_rail/wait_indicator.dart';
import '../../hermes/presentation/widgets/hermes_command_block.dart';
import '../../settings/presentation/widgets/dialog_primitives.dart';
import '../../settings/presentation/widgets/settings_card.dart';
import '../../settings/presentation/widgets/settings_scaffold.dart';
import '../../settings/presentation/widgets/sync_auth_dialog.dart';
import '../application/manual_pairing_controller.dart';
import '../application/pairing_controller.dart';

/// Explicit SAS comparison. A camera adapter can supply the same QR text.
class PairingScreen extends ConsumerStatefulWidget {
  const PairingScreen({
    required this.controllerProvider,
    this.manualController,
    this.now = DateTime.now,
    this.elapsed,
    this.profiles = const [],
    this.scanQr,
    this.onPaired,
    this.onAgentPaired,
    this.migrationOffer,
    this.historyOffer,
    this.keepScreenAwake,
    super.key,
  });

  /// A routed owner may finish its enclosing setup after verified success.
  /// Back and cancellation never invoke this action.
  final VoidCallback? onPaired;
  final ValueChanged<HermesEngine>? onAgentPaired;
  final Widget? migrationOffer;
  final Widget? historyOffer;
  final NotifierProvider<PairingController, PairingState> controllerProvider;
  final ManualPairingSession? manualController;
  final DateTime Function() now;
  final Duration Function()? elapsed;
  final List<PairingProfile> profiles;
  final Future<String?> Function()? scanQr;

  /// The shared native screen-awake flag. This route holds one lease while
  /// the hosted install waits, so the phone does not sleep through the window.
  final void Function(
    Object lease, {
    required bool enabled,
    required String reason,
  })?
  keepScreenAwake;

  @override
  ConsumerState<PairingScreen> createState() => _PairingScreenState();
}

class _PairingScreenState extends ConsumerState<PairingScreen>
    with WidgetsBindingObserver {
  late PairingController _controller;
  ProviderSubscription<PairingState>? _controllerSubscription;

  void _listenController() {
    _controllerSubscription?.close();
    _controllerSubscription = ref.listenManual(widget.controllerProvider, (
      _,
      _,
    ) {
      // Consent and results remain visible with animations disabled, just as
      // the previous AnimatedBuilder did while Riverpod watch is paused.
      if (mounted && !TickerMode.valuesOf(context).enabled) setState(() {});
    });
  }

  final _text = TextEditingController();
  String? _binding;
  String _command = '';
  bool _pasteOpen = false;
  bool _consoleOwnsScreen = false;
  Timer? _minutes;
  late final DateTime Function() _countdownNow;
  Completer<void>? _retryReady;
  final _screenAwakeLease = Object();

  void _syncScreenAwake() {
    final state = widget.manualController?.state;
    final waiting =
        state is ManualPairingWaitingForServer ||
        state is ManualPairingVerifying;
    widget.keepScreenAwake?.call(
      _screenAwakeLease,
      enabled: waiting,
      reason: waiting ? 'manual_wait' : 'manual_stopped',
    );
  }

  void _manualChanged() {
    final state = widget.manualController?.state;
    _syncScreenAwake();
    if (state is! ManualPairingWaitingForServer) {
      _minutes?.cancel();
      _minutes = null;
    }
    if (state is ManualPairingReserving || state is ManualPairingCancelled) {
      _command = '';
    } else if (state is ManualPairingWaitingForServer) {
      _command = state.command;
      _minutes ??= Timer.periodic(const Duration(minutes: 1), (_) {
        if (mounted) setState(() {});
      });
    } else if (state is ManualPairingPaired) {
      _command = '';
    }
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _controller = ref.read(widget.controllerProvider.notifier);
    _listenController();
    _countdownNow = manualPairingNow(
      wallNow: widget.now,
      elapsed: widget.elapsed,
    );
    WidgetsBinding.instance.addObserver(this);
    if (widget.profiles.length == 1) _binding = widget.profiles.single.binding;
    widget.manualController?.addListener(_manualChanged);
    _manualChanged();
    _consoleOwnsScreen = _controller.stage != PairingStage.input;
    if (!_consoleOwnsScreen) unawaited(widget.manualController?.start());
  }

  @override
  void didUpdateWidget(covariant PairingScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controllerProvider != widget.controllerProvider) {
      _controller = ref.read(widget.controllerProvider.notifier);
      _listenController();
    }
    if (oldWidget.keepScreenAwake != widget.keepScreenAwake) {
      oldWidget.keepScreenAwake?.call(
        _screenAwakeLease,
        enabled: false,
        reason: 'page_closed',
      );
      _syncScreenAwake();
    }
    if (oldWidget.manualController != widget.manualController) {
      oldWidget.manualController?.removeListener(_manualChanged);
      _retryReady = null;
      _command = '';
      _consoleOwnsScreen = _controller.stage != PairingStage.input;
      widget.manualController?.addListener(_manualChanged);
      _manualChanged();
      if (!_consoleOwnsScreen) unawaited(widget.manualController?.start());
    }
  }

  @override
  void dispose() {
    _controllerSubscription?.close();
    _minutes?.cancel();
    _command = '';
    widget.manualController?.removeListener(_manualChanged);
    widget.keepScreenAwake?.call(
      _screenAwakeLease,
      enabled: false,
      reason: 'page_closed',
    );
    WidgetsBinding.instance.removeObserver(this);
    _text.clear();
    _text.dispose();
    // QR/SAS consent remains route-owned; hosted installation is resumable.
    unawaited(_controller.cancel());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      final manual = widget.manualController;
      final console =
          _consoleOwnsScreen || _controller.stage != PairingStage.input;
      final resumable =
          manual != null &&
          manual.state is! ManualPairingIdle &&
          manual.state is! ManualPairingCancelled &&
          manual.state is! ManualPairingExpired &&
          manual.state is! ManualPairingPaired;
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'operation': LogValue.token('manual_resume'),
          'state': LogValue.token(
            console
                ? 'console_owned'
                : resumable
                ? 'resuming'
                : 'inactive',
          ),
        },
      );
      if (!console && resumable) unawaited(manual.start());
    }
  }

  Future<void> _start() async {
    final controller = _controller;
    final manual = widget.manualController;
    final text = _text.text;
    if (manual != null && text.trim().isEmpty) {
      AppLogger.instance.event(
        LogEvents.uiManualPairPasteBlocked,
        fields: {'reason': LogValue.token('empty_input')},
      );
      return;
    }
    _text.clear();
    // Ownership changes before awaiting cancellation, so a resume during that
    // await cannot allocate another hidden hosted setup.
    _consoleOwnsScreen = true;
    await _cancelManual(manual, _retryReady);
    if (!mounted ||
        controller != _controller ||
        manual != widget.manualController) {
      return;
    }
    if (manual?.state is ManualPairingPaired ||
        manual?.state is ManualPairingVerifying) {
      return;
    }
    await controller.start(text, _binding);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final state = ref.watch(widget.controllerProvider);
    final c = _controller;
    return SettingsScaffold(
      title: l.e2ePairingTitle,
      child: ListView(
        padding: EdgeInsetsDirectional.symmetric(
          vertical:
              state.stage == PairingStage.paired ||
                  widget.manualController?.state is ManualPairingPaired ||
                  state.stage == PairingStage.input &&
                      widget.manualController != null
              ? AppSpacing.l
              : AppSpacing.xl,
        ),
        children: [
          if (state.stage == PairingStage.paired ||
              widget.manualController?.state is ManualPairingPaired)
            ..._paired(l)
          else ...[
            if (state.stage == PairingStage.input &&
                widget.manualController != null)
              ..._manual(l),
            if (state.stage == PairingStage.input &&
                widget.manualController != null &&
                !_pasteOpen)
              _alreadyInstalled(l)
            else
              SettingsCard(
                dividers: false,
                children: [
                  Padding(
                    padding: const EdgeInsets.all(AppSpacing.l),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (state.stage == PairingStage.input) ...[
                          if (widget.profiles.length > 1) ...[
                            DropdownButtonFormField<String>(
                              initialValue: _binding,
                              isExpanded: true,
                              decoration: InputDecoration(
                                labelText: l.e2ePairingProfile,
                              ),
                              items: [
                                for (final p in widget.profiles)
                                  DropdownMenuItem(
                                    value: p.binding,
                                    child: Text(
                                      p.label,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                              ],
                              onChanged: (value) =>
                                  setState(() => _binding = value),
                            ),
                            const SizedBox(height: AppSpacing.l),
                          ],
                          TextField(
                            controller: _text,
                            minLines: 3,
                            maxLines: 6,
                            maxLength: 8192,
                            autocorrect: false,
                            enableSuggestions: false,
                            enableIMEPersonalizedLearning: false,
                            keyboardType: TextInputType.visiblePassword,
                            decoration: InputDecoration(
                              labelText: l.e2ePairingPaste,
                              counterText: widget.manualController == null
                                  ? null
                                  : '',
                            ),
                          ),
                          const SizedBox(height: AppSpacing.l),
                          CtaButton(
                            label: l.continueButton,
                            variant: CtaVariant.secondary,
                            onPressedAsync:
                                widget.profiles.length > 1 && _binding == null
                                ? null
                                : _start,
                          ),
                          if (widget.scanQr != null) ...[
                            const SizedBox(height: AppSpacing.m),
                            CtaButton(
                              label: l.e2ePairingScan,
                              variant: CtaVariant.secondary,
                              onPressedAsync: () async {
                                final text = await widget.scanQr!();
                                if (text != null && mounted) {
                                  _text.text = text;
                                  await _start();
                                }
                              },
                            ),
                          ],
                        ],
                        if (state.comparison case final data?) ...[
                          Text(
                            l.e2ePairingCompare,
                            style: Theme.of(context).textTheme.bodyLarge
                                ?.copyWith(color: context.chroma.textPrimary),
                          ),
                          const SizedBox(height: AppSpacing.xl),
                          LayoutBuilder(
                            builder: (context, constraints) {
                              final fingerprint = _identity(
                                l.e2ePairingFingerprint,
                                data.fingerprint,
                                groupSize: 8,
                              );
                              final sas = _identity(l.e2ePairingCode, data.sas);
                              if (constraints.maxWidth <
                                      AppLayout.onboardingTwoColumnAt / 2 ||
                                  MediaQuery.textScalerOf(context).scale(1) >
                                      1.5) {
                                return Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    fingerprint,
                                    const SizedBox(height: AppSpacing.xl),
                                    sas,
                                  ],
                                );
                              }
                              return Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(child: fingerprint),
                                  const SizedBox(width: AppSpacing.xl),
                                  Expanded(child: sas),
                                ],
                              );
                            },
                          ),
                          const SizedBox(height: AppSpacing.xl),
                        ],
                        if (state.stage == PairingStage.comparing)
                          CtaButton(
                            label: l.e2ePairingConfirm,
                            onPressedAsync: c.confirm,
                          ),
                        if (state.stage == PairingStage.working ||
                            state.stage == PairingStage.waiting)
                          Semantics(
                            liveRegion: true,
                            child: Text(l.e2ePairingWaiting),
                          ),
                        if (state.failure == PairingStage.unknown)
                          Semantics(
                            liveRegion: true,
                            child: Text(l.e2ePairingUnknown),
                          ),
                        if (state.stage == PairingStage.paired)
                          Semantics(
                            liveRegion: true,
                            child: Text(l.e2ePairingSuccess),
                          ),
                        if ((state.stage == PairingStage.stopped ||
                                state.unavailable) &&
                            state.failure != PairingStage.unknown)
                          Semantics(
                            liveRegion: true,
                            child: Text(l.e2ePairingError),
                          ),
                        if (state.stage == PairingStage.expired)
                          Semantics(
                            liveRegion: true,
                            child: Text(l.e2ePairingExpired),
                          ),
                        if ((state.stage != PairingStage.input ||
                                widget.manualController == null) &&
                            state.stage != PairingStage.paired &&
                            state.stage != PairingStage.stopped &&
                            state.stage != PairingStage.expired) ...[
                          const SizedBox(height: AppSpacing.l),
                          CtaButton(
                            label: l.cancel,
                            variant: CtaVariant.secondary,
                            onPressedAsync: c.cancel,
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
          ],
        ],
      ),
    );
  }

  List<Widget> _paired(AppLocalizations l) => [
    StateCard(
      margin: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.l,
        0,
        AppSpacing.l,
        AppSpacing.l,
      ),
      icon: AppIcons.check,
      tone: StateCardTone.ok,
      title: l.e2ePairingSuccess,
      subtitle: l.byocDoneSubtitle,
    ),
    _padded(
      CtaButton(
        label: l.byocStartChatting,
        onPressed: () {
          final manual = widget.manualController?.state;
          final id = manual is ManualPairingPaired
              ? manual.binding
              : _controller.comparison?.binding;
          if (id == null) return;
          final engine = HermesEngine(gatewayId: id);
          if (widget.onAgentPaired case final callback?) {
            callback(engine);
          } else {
            final router = GoRouter.of(context);
            final navigator = Navigator.of(context);
            widget.onPaired?.call();
            navigator.popUntil((route) => route.isFirst);
            router.go(
              NewChatRoute(agentEngine: engine, autofocus: true).location,
            );
          }
        },
      ),
    ),
    ?widget.migrationOffer,
    ?widget.historyOffer,
  ];

  Widget _padded(Widget child) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
    child: child,
  );

  Future<void> _retryManual() async {
    AppLogger.instance.event(LogEvents.uiManualPairNewCommandObserved);
    if (_retryReady case final ready? when !ready.isCompleted) return;
    final manual = widget.manualController!;
    final ready = Completer<void>();
    _retryReady = ready;
    void preparing() {
      if (manual.state is! ManualPairingCancelled && !ready.isCompleted) {
        ready.complete();
        manual.removeListener(preparing);
      }
    }

    manual.addListener(preparing);
    try {
      await manual.retry();
    } finally {
      manual.removeListener(preparing);
      if (!ready.isCompleted) ready.complete();
    }
  }

  Future<void> _cancelManual(
    ManualPairingSession? manual,
    Completer<void>? ready,
  ) async {
    // Retry first retires the old owner, then starts a new one. Join that
    // transition before cancelling so paste/exit cannot miss the new owner.
    await ready?.future;
    await manual?.cancel();
  }

  List<Widget> _manual(AppLocalizations l) {
    final state = widget.manualController!.state;
    final c = context.chroma;
    final expired = state is ManualPairingExpired;
    final failed = state is ManualPairingFailed;
    // One predicate drives both the sign-in text and the Sign In button.
    final needsSignIn =
        state is ManualPairingFailed &&
        switch (state.code) {
          AppErrorCode.guestAdmissionDisabled ||
          AppErrorCode.bootUnauthenticated ||
          AppErrorCode.byocInvalidToken => true,
          _ => false,
        };
    final timedOut = state is ManualPairingTimedOut;
    final waiting = state is ManualPairingWaitingForServer;
    final minutes = waiting
        ? math.max(
            0,
            (state.expiresAt
                        .difference((state.now ?? _countdownNow)())
                        .inMilliseconds /
                    Duration.millisecondsPerMinute)
                .ceil(),
          )
        : 0;
    return [
      OpenRailNote(l.e2eManualPairIntro),
      _padded(
        HermesCommandBlock(
          label: 'Unbound Connector',
          command: _command,
          copyLabel: l.copy,
          onCopy: () => unawaited(_copy()),
          horizontalScroll: true,
        ),
      ),
      const SizedBox(height: AppSpacing.m),
      if (expired || failed || timedOut) ...[
        _padded(
          AppCallout(
            tone: expired ? CalloutTone.warning : CalloutTone.error,
            icon: expired ? AppIcons.timer : AppIcons.error,
            message: expired
                ? l.e2eManualPairExpired
                : needsSignIn
                ? l.e2eManualPairSignInRequired
                : state is ManualPairingFailed
                ? switch (state.code) {
                    AppErrorCode.bootProofInvalid =>
                      l.authLocalStateUnavailable,
                    AppErrorCode.bootQuotaExceeded => l.bootAgentLimitReached,
                    AppErrorCode.guestQuotaDevice => l.bootGuestQuotaDevice,
                    AppErrorCode.guestQuotaNetwork => l.bootGuestQuotaNetwork,
                    AppErrorCode.guestQuotaGlobal => l.bootGuestQuotaGlobal,
                    _ => l.e2eManualPairFailed,
                  }
                : l.e2eManualPairFailed,
          ),
        ),
        const SizedBox(height: AppSpacing.m),
        if (needsSignIn) ...[
          _padded(
            CtaButton(
              label: l.signIn,
              onPressedAsync: () async {
                await SyncAuthDialog.show(context);
              },
            ),
          ),
          const SizedBox(height: AppSpacing.m),
        ],
        _padded(
          CtaButton(
            label: l.e2eManualPairNewCommand,
            variant: needsSignIn ? CtaVariant.secondary : CtaVariant.primary,
            icon: AppIcons.refresh,
            onPressed: () => unawaited(_retryManual()),
          ),
        ),
      ] else
        _padded(
          Semantics(
            liveRegion: true,
            child: Row(
              children: [
                const PixelHopIndicator(scale: .6),
                const SizedBox(width: AppSpacing.s),
                Expanded(
                  child: Text(
                    waiting
                        ? l.e2eManualPairWaiting
                        : state is ManualPairingVerifying
                        ? l.e2eManualPairChecking
                        : l.e2eManualPairPreparing,
                    style: AppTypography.supporting.copyWith(
                      color: c.textSecondary,
                    ),
                  ),
                ),
                if (waiting)
                  Text(
                    l.e2eManualPairExpires(minutes),
                    style: AppTypography.note.copyWith(color: c.textTertiary),
                  ),
              ],
            ),
          ),
        ),
      if (!_pasteOpen && (waiting || expired || failed)) ...[
        const SizedBox(height: AppSpacing.m),
        _padded(
          Text(
            l.e2eManualPairNeedsAgent,
            style: AppTypography.supporting.copyWith(color: c.textSecondary),
          ),
        ),
        _padded(
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: Semantics(
              link: true,
              label: l.e2eManualPairGuide,
              hint: l.opensInBrowser,
              excludeSemantics: true,
              onTap: () => unawaited(_openGuide()),
              child: TextButton.icon(
                style: TextButton.styleFrom(
                  padding: EdgeInsets.zero,
                  minimumSize: const Size(0, AppLayout.hitTarget),
                  visualDensity: VisualDensity.standard,
                  foregroundColor: c.accentInk,
                ),
                onPressed: () => unawaited(_openGuide()),
                icon: const Icon(AppIcons.openInNew, size: 16),
                label: Text(l.e2eManualPairGuide),
              ),
            ),
          ),
        ),
      ],
      if (_pasteOpen) SectionHeader(label: l.e2eManualPairSelfHostedHeader),
    ];
  }

  Widget _alreadyInstalled(AppLocalizations l) {
    final c = context.chroma;
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.l,
        AppSpacing.m,
        AppSpacing.l,
        0,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l.e2eManualPairAlreadyInstalled,
            style: AppTypography.supporting.copyWith(color: c.textSecondary),
          ),
          Semantics(
            container: true,
            button: true,
            label: l.e2eManualPairSelfHostedLink,
            onTap: () => setState(() => _pasteOpen = true),
            excludeSemantics: true,
            child: TextButton(
              style: TextButton.styleFrom(
                padding: EdgeInsets.zero,
                minimumSize: const Size(0, AppLayout.hitTarget),
                visualDensity: VisualDensity.standard,
                alignment: AlignmentDirectional.centerStart,
                foregroundColor: c.accentInk,
              ),
              onPressed: () => setState(() => _pasteOpen = true),
              child: Text(
                l.e2eManualPairSelfHostedLink,
                style: AppTypography.supporting.copyWith(
                  color: c.accentInk,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _openGuide() async {
    final watch = Stopwatch()..start();
    void log(String state, [Object? error]) => AppLogger.instance.event(
      error == null
          ? LogEvents.apiHermesPathObserved
          : LogEvents.uiActionFailed,
      fields: {
        'operation': LogValue.token('pair_guide_link'),
        'state': LogValue.token(state),
        'elapsedMs': LogValue.elapsed(watch.elapsed),
        if (error != null) 'causeType': LogValue.errorType(error),
        if (error != null)
          'errorCode': LogValue.errorCode(AppErrorCode.byocUnknown),
      },
    );
    log('started');
    try {
      // The connector release directory also serves its setup guide.
      final guideUrl = BackendBuildProfile.selected.connectorReleaseBaseUrl;
      if (guideUrl.isEmpty) {
        throw StateError('Connector guide unavailable');
      }
      final opened = await launchUrl(
        Uri.parse(guideUrl),
        mode: LaunchMode.externalApplication,
      );
      if (!opened) {
        throw StateError('External launch rejected');
      }
      log('ok');
    } on Object catch (error) {
      log('failed', error);
      if (mounted) {
        AppFeedback.error(context, AppLocalizations.of(context)!.unknownError);
      }
    }
  }

  Future<void> _copy() async {
    final command = _command;
    final available = command.isNotEmpty;
    AppLogger.instance.event(
      LogEvents.uiManualPairCopyObserved,
      fields: {'available': LogValue.flag(available)},
    );
    if (!available) {
      return;
    }
    final watch = Stopwatch()..start();
    AppLogger.instance.event(LogEvents.uiManualPairCopyStarted);
    try {
      await bounded(
        Clipboard.setData(ClipboardData(text: command)),
        within: const Duration(seconds: 5),
        onTimeout: LogEvents.uiManualPairCopyTimedOut,
      );
      AppLogger.instance.event(
        LogEvents.uiManualPairCopyOk,
        fields: {'elapsedMs': LogValue.elapsed(watch.elapsed)},
      );
      if (!mounted) return;
      AppFeedback.success(
        context,
        AppLocalizations.of(context)!.copiedToClipboard,
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.uiManualPairCopyTimedOut
            : LogEvents.uiManualPairCopyFailed,
        fields: {
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.clipboardWriteFailed),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      if (!mounted) return;
      AppFeedback.warning(
        context,
        AppLocalizations.of(context)!.e2eKeysCopyFailed,
      );
    }
  }

  Widget _identity(String label, String value, {int? groupSize}) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(label, style: AppTypography.rowTitle),
      const SizedBox(height: AppSpacing.s),
      Semantics(
        label: '$label: $value',
        excludeSemantics: true,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Wrap(
            spacing: AppSpacing.s,
            runSpacing: AppSpacing.s,
            children: [
              for (final group
                  in groupSize == null
                      ? value.split('-')
                      : [
                          for (var i = 0; i < value.length; i += groupSize)
                            value.substring(
                              i,
                              (i + groupSize).clamp(0, value.length),
                            ),
                        ])
                Text(group, style: AppTypography.rowTitle),
            ],
          ),
        ),
      ),
    ],
  );
}
