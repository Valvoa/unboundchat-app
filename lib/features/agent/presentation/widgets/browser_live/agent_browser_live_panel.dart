// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/interaction_budgets.dart';
import '../../../../../core/config/motion.dart';
import '../../../../../core/config/platform_ui.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/errors/exceptions.dart';
import '../../../../../core/scenario_keys.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../shared/utils/app_overlays.dart';
import '../../../../../shared/utils/guarded_action.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import '../../../data/providers/agent_browser_controls_provider.dart';
import '../../../data/providers/agent_browser_live_state_provider.dart';
import '../../../data/providers/agent_run_state_provider.dart';
import '../../../domain/agent_browser_live_state.dart';
import '../../../domain/agent_browser_recovery.dart';
import '../../../domain/agent_live_trace.dart';
import '../agent_run_controls.dart';
import '../agent_run_status_visuals.dart';
import '../agent_run_timeline.dart'
    show agentBrowserRecoveryCompletionFeedback, agentBrowserRecoveryTitle;
import '../agent_workbench_surface.dart';
import 'agent_browser_live_dot.dart';
import 'agent_browser_dialog_host.dart';
import 'agent_browser_live_viewport.dart';

/// Opens the live browser panel for one agent run.
///
/// Phones get a full-height sheet; desktop and wide tablets get a large
/// dialog. The panel follows the run's newest browser session.
Future<void> showAgentBrowserLivePanel({
  required BuildContext context,
  required String runSyncId,
  required int runId,
}) {
  final size = MediaQuery.sizeOf(context);
  final wide = PlatformUI.isDesktop || size.width >= 720;
  if (wide) {
    return showAppDialog<void>(
      context: context,
      builder: (dialogContext) => SizedBox(
        width: math.min(1120, size.width - AppSpacing.xxl * 2),
        // Three 44 px controls, 72 px of spacing, a ~40 px takeover banner
        // and 76 px of page need 320 px. Preserve the page in shorter frames.
        height: switch (MediaQuery.sizeOf(dialogContext).height) {
          < 320 => size.height * 0.9,
          final free => math.min(size.height * 0.9, free),
        },
        child: AgentBrowserLivePanel(
          runSyncId: runSyncId,
          runId: runId,
          wide: true,
        ),
      ),
    );
  }
  return showAppSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    // Dragging belongs to the page while the user is in control.
    enableDrag: false,
    builder: (_) => SizedBox.expand(
      child: AgentBrowserLivePanel(runSyncId: runSyncId, runId: runId),
    ),
  );
}

/// The pending sign-in, check or manual page step that paused this run in
/// the browser session [sessionId], if any.
AgentBrowserRecovery? activeAgentBrowserRecovery(
  AgentRunTimelineState? state,
  String? sessionId,
) {
  final recovery = state?.browserRecovery;
  if (state == null ||
      !state.browserRecoveryNeeded ||
      recovery == null ||
      recovery.action != AgentBrowserRecoveryAction.openBrowser) {
    return null;
  }
  if (recovery.sessionId != null &&
      sessionId != null &&
      recovery.sessionId != sessionId) {
    return null;
  }
  return recovery;
}

/// Whether the run already holds the resume for [resumed] while [active] is
/// still shown: Give back stays disabled until that recovery clears.
bool agentBrowserRecoveryResumeHeld(
  AgentBrowserRecovery? resumed,
  AgentBrowserRecovery? active,
) =>
    resumed != null &&
    active != null &&
    resumed.id == active.id &&
    resumed.createdAt == active.createdAt;

/// Returns browser control to the agent.
///
/// A run paused for a sign-in or check resumes through its recovery (which
/// ends the takeover); otherwise the takeover simply ends. Returns the
/// recovery the run now resumes from, or null after a plain hand-back.
Future<AgentBrowserRecovery?> handBackAgentBrowser(
  WidgetRef ref, {
  required AgentRunTimelineState? state,
  required String sessionId,
}) async {
  final recovery = activeAgentBrowserRecovery(state, sessionId);
  if (state != null && recovery != null) {
    final submission = await ref
        .read(agentRunLifecycleActionsProvider)
        .submitFeedbackResult(
          state.syncId,
          agentBrowserRecoveryCompletionFeedback(recovery),
        );
    switch (submission) {
      case AgentFeedbackSubmission.accepted:
      // An earlier tap already resumed the run, which ends the takeover.
      case AgentFeedbackSubmission.alreadySubmitted:
        return recovery;
      case AgentFeedbackSubmission.notWaiting:
        throw const _BrowserRecoveryNotWaiting();
    }
  }
  await ref.read(agentBrowserControlsProvider).giveBack(sessionId);
  return null;
}

/// The shown recovery has no pause to resume: it is not armed yet, or the
/// run has stopped.
class _BrowserRecoveryNotWaiting with LoggableError implements Exception {
  const _BrowserRecoveryNotWaiting();

  @override
  String get errorCode => AppErrorCode.agentBrowserRecoveryNotWaiting;
}

/// Watch the agent browse, take control, and hand back.
class AgentBrowserLivePanel extends ConsumerStatefulWidget {
  const AgentBrowserLivePanel({
    super.key,
    required this.runSyncId,
    required this.runId,
    this.wide = false,
  });

  /// The run whose status, activity and Stop control the panel shows.
  final String runSyncId;

  /// The run whose browser session the panel follows.
  final int runId;

  /// Whether the panel is laid out as a large dialog rather than a sheet.
  final bool wide;

  @override
  ConsumerState<AgentBrowserLivePanel> createState() =>
      _AgentBrowserLivePanelState();
}

class _AgentBrowserLivePanelState extends ConsumerState<AgentBrowserLivePanel> {
  final _address = TextEditingController();
  final _addressFocus = FocusNode(debugLabel: 'agentBrowserAddress');
  bool _busy = false;
  bool _recoveryTakeoverRequested = false;
  AgentBrowserRecovery? _resumedRecovery;

  @override
  void initState() {
    super.initState();
    _syncAddress(ref.read(agentBrowserLiveStateProvider(widget.runId)).value);
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _ensureRecoveryTakeover(),
    );
  }

  @override
  void dispose() {
    _address.dispose();
    _addressFocus.dispose();
    super.dispose();
  }

  void _syncAddress(AgentBrowserLiveState? live) {
    if (_addressFocus.hasFocus) return;
    final text = live?.url?.toString() ?? '';
    if (_address.text != text) _address.text = text;
  }

  /// A recovery pause normally starts takeover itself; if the panel opens
  /// before that landed, request it so the panel opens straight into control.
  void _ensureRecoveryTakeover() {
    if (!mounted || _recoveryTakeoverRequested) return;
    final live = ref.read(agentBrowserLiveStateProvider(widget.runId));
    final state = ref.read(agentRunTimelineProvider(widget.runSyncId));
    final current = live.value;
    if (current == null || current.inTakeover) return;
    if (activeAgentBrowserRecovery(state.asData?.value, current.sessionId) ==
        null) {
      return;
    }
    _recoveryTakeoverRequested = true;
    unawaited(_takeControl(current.sessionId));
  }

  Future<void> _takeControl(String sessionId) async {
    await runGuardedAction<void>(
      context,
      event: LogEvents.agentBrowserLiveControlFailed,
      setBusy: _setBusy,
      action: () =>
          ref.read(agentBrowserControlsProvider).takeControl(sessionId),
      failureMessage: (l10n) => l10n.agentBrowserLiveActionFailed,
    );
  }

  Future<void> _giveBack(String sessionId, AgentRunTimelineState? state) async {
    final resumed = await runGuardedAction<AgentBrowserRecovery?>(
      context,
      event: LogEvents.agentBrowserLiveControlFailed,
      setBusy: _setBusy,
      action: () =>
          handBackAgentBrowser(ref, state: state, sessionId: sessionId),
      failureMessage: (l10n) => l10n.agentBrowserLiveActionFailed,
    );
    if (resumed != null && mounted) {
      setState(() => _resumedRecovery = resumed);
    }
  }

  Future<void> _navigate(
    String sessionId,
    AgentBrowserUserNavigation action, {
    String? url,
  }) async {
    final succeeded = await runGuardedAction<bool>(
      context,
      event: LogEvents.agentBrowserLiveControlFailed,
      within: InteractionBudgets.longOperation,
      action: () => ref
          .read(agentBrowserControlsProvider)
          .navigate(sessionId, action, url: url),
      failureMessage: (l10n) => l10n.agentBrowserLiveActionFailed,
    );
    if (succeeded == false && mounted) {
      AppFeedback.error(
        context,
        AppLocalizations.of(context)!.agentBrowserLiveActionFailed,
      );
    }
  }

  Future<void> _stop() {
    return AgentRunControls.confirmAndStop(
      context: context,
      ref: ref,
      runSyncId: widget.runSyncId,
      onConfirmed: (runSyncId) async {
        await ref.read(agentRunLifecycleActionsProvider).cancelRun(runSyncId);
        if (mounted) await Navigator.of(context).maybePop();
      },
    );
  }

  void _setBusy(bool busy) {
    if (mounted) setState(() => _busy = busy);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    // A transient preview error keeps the last state: only a null state (the
    // session closed) shows the ended view.
    ref.listen(agentBrowserLiveStateProvider(widget.runId), (previous, next) {
      _syncAddress(next.value);
      if (previous?.value == null && next.value != null) {
        _ensureRecoveryTakeover();
      }
    });
    final state = ref
        .watch(agentRunTimelineProvider(widget.runSyncId))
        .asData
        ?.value;
    final live = ref.watch(agentBrowserLiveStateProvider(widget.runId)).value;
    final liveTrace =
        ref.watch(agentRunLiveTraceProvider(widget.runSyncId)).asData?.value ??
        AgentRunLiveTraceSnapshot.empty(widget.runSyncId);
    final inControl = live?.inTakeover ?? false;
    final recovery = activeAgentBrowserRecovery(state, live?.sessionId);
    final runActive = state?.canCancel ?? false;
    final agentBusy =
        live != null &&
        runActive &&
        !inControl &&
        (live.loading || state?.status == AgentRunFeatureStatus.running);
    final status = inControl
        ? l10n.agentBrowserLivePausedStatus
        : state == null
        ? l10n.loading
        : agentRunCurrentActivityLabel(l10n, state, liveTrace) ??
              agentRunStatusLabel(l10n, state.status);
    final canStop =
        runActive && state?.status != AgentRunFeatureStatus.cancelling;
    final padding = widget.wide ? AppSpacing.xl : AppSpacing.l;

    return AgentBrowserDialogHost(
      live: live,
      child: Semantics(
        key: const ValueKey(ScenarioKeys.agentBrowserLivePanel),
        container: true,
        explicitChildNodes: true,
        child: Material(
          type: MaterialType.transparency,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              padding,
              AppSpacing.s,
              padding,
              padding,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _PanelHeader(
                  live: live,
                  inControl: inControl,
                  agentBusy: agentBusy,
                  onClose: () => Navigator.of(context).maybePop(),
                ),
                const SizedBox(height: AppSpacing.s),
                if (live != null)
                  _AddressBar(
                    live: live,
                    inControl: inControl,
                    controller: _address,
                    focusNode: _addressFocus,
                    onNavigate: (action, {url}) =>
                        _navigate(live.sessionId, action, url: url),
                  ),
                if (inControl) ...[
                  const SizedBox(height: AppSpacing.s),
                  _InControlBanner(
                    reason: recovery == null
                        ? null
                        : agentBrowserRecoveryTitle(l10n, recovery),
                  ),
                ],
                const SizedBox(height: AppSpacing.m),
                Expanded(
                  child: live == null
                      ? _SessionEnded(label: l10n.agentBrowserLiveEnded)
                      : AgentBrowserLiveViewport(
                          live: live,
                          inControl: inControl,
                        ),
                ),
                const SizedBox(height: AppSpacing.m),
                _PanelFooter(
                  wide: widget.wide,
                  status: status,
                  statusActive: agentBusy,
                  inControl: inControl,
                  busy:
                      _busy ||
                      agentBrowserRecoveryResumeHeld(
                        _resumedRecovery,
                        recovery,
                      ),
                  onStop: canStop ? _stop : null,
                  onPrimary: live == null || (!inControl && !runActive)
                      ? null
                      : inControl
                      ? () => _giveBack(live.sessionId, state)
                      : () => _takeControl(live.sessionId),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PanelHeader extends StatelessWidget {
  const _PanelHeader({
    required this.live,
    required this.inControl,
    required this.agentBusy,
    required this.onClose,
  });

  final AgentBrowserLiveState? live;
  final bool inControl;
  final bool agentBusy;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    return Row(
      children: [
        Icon(AppIcons.language, size: 18, color: chroma.textTertiary),
        const SizedBox(width: AppSpacing.s),
        Expanded(
          child: Row(
            children: [
              Flexible(
                child: Text(
                  l10n.agentBrowserTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.sectionTitle.copyWith(
                    color: chroma.textPrimary,
                  ),
                ),
              ),
              // In control, the banner below says so; one message is calmer.
              if (live != null && !inControl) ...[
                const SizedBox(width: AppSpacing.s),
                Flexible(
                  child: AgentBrowserLiveStatusPill(
                    inControl: inControl,
                    active: agentBusy,
                  ),
                ),
              ],
            ],
          ),
        ),
        Semantics(
          key: const ValueKey(ScenarioKeys.agentBrowserLiveCloseButton),
          button: true,
          label: l10n.close,
          onTap: onClose,
          excludeSemantics: true,
          child: SizedBox.square(
            dimension: 44,
            child: IconButton(
              onPressed: onClose,
              tooltip: l10n.close,
              icon: const Icon(AppIcons.close, size: 18),
              color: chroma.textSecondary,
            ),
          ),
        ),
      ],
    );
  }
}

/// The "Live" / "You're in control" pill shared by the tile and the panel.
class AgentBrowserLiveStatusPill extends StatelessWidget {
  const AgentBrowserLiveStatusPill({
    super.key,
    required this.inControl,
    required this.active,
  });

  /// Whether the user holds control of the browser.
  final bool inControl;

  /// Whether the agent is loading or acting (drives the live pulse).
  final bool active;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final foreground = inControl ? chroma.accentInk : chroma.textSecondary;
    return Container(
      padding: const EdgeInsets.fromLTRB(AppSpacing.xs, 2, AppSpacing.s + 2, 2),
      decoration: BoxDecoration(
        color: inControl ? chroma.accentContainer : chroma.surfaceRaised,
        borderRadius: AppRadius.rPill,
        border: Border.all(
          color: inControl ? chroma.accentBorder : chroma.borderSubtle,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (inControl)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
              child: Icon(AppIcons.takeControl, size: 12, color: foreground),
            )
          else
            AgentBrowserLiveDot(color: chroma.accent, active: active, size: 6),
          Flexible(
            child: Text(
              inControl
                  ? l10n.agentBrowserLiveInControlBadge
                  : l10n.agentBrowserLiveBadge,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.compactLabel.copyWith(
                color: foreground,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AddressBar extends StatelessWidget {
  const _AddressBar({
    required this.live,
    required this.inControl,
    required this.controller,
    required this.focusNode,
    required this.onNavigate,
  });

  final AgentBrowserLiveState live;
  final bool inControl;
  final TextEditingController controller;
  final FocusNode focusNode;
  final void Function(AgentBrowserUserNavigation action, {String? url})
  onNavigate;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final reduce = AppMotion.reduce(context);
    final url = live.url;
    final secure = url?.scheme == 'https';
    return Container(
      constraints: const BoxConstraints(minHeight: 44),
      decoration: BoxDecoration(
        color: chroma.surfaceRaised,
        borderRadius: AppRadius.rM,
        border: Border.all(
          color: inControl ? chroma.borderStrong : chroma.borderSubtle,
        ),
      ),
      child: ClipRRect(
        borderRadius: AppRadius.rM,
        child: Stack(
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 44),
              child: Row(
                children: [
                  if (inControl) ...[
                    _NavButton(
                      keyValue: ScenarioKeys.agentBrowserLiveBackButton,
                      icon: AppIcons.arrowBack,
                      label: l10n.back,
                      onPressed: live.canGoBack
                          ? () => onNavigate(AgentBrowserUserNavigation.back)
                          : null,
                    ),
                    _NavButton(
                      keyValue: ScenarioKeys.agentBrowserLiveForwardButton,
                      icon: AppIcons.arrowRightNav,
                      label: l10n.agentBrowserLiveForward,
                      onPressed: live.canGoForward
                          ? () => onNavigate(AgentBrowserUserNavigation.forward)
                          : null,
                    ),
                    _NavButton(
                      keyValue: ScenarioKeys.agentBrowserLiveReloadButton,
                      icon: AppIcons.refresh,
                      label: l10n.agentBrowserLiveReload,
                      onPressed: () =>
                          onNavigate(AgentBrowserUserNavigation.reload),
                    ),
                    Container(
                      width: 1,
                      height: 20,
                      color: chroma.borderSubtle,
                      margin: const EdgeInsets.only(right: AppSpacing.s),
                    ),
                  ] else
                    const SizedBox(width: AppSpacing.m),
                  Icon(
                    secure ? AppIcons.lockOutline : AppIcons.language,
                    size: 14,
                    color: chroma.textTertiary,
                  ),
                  const SizedBox(width: AppSpacing.s),
                  Expanded(
                    child: inControl
                        ? Semantics(
                            textField: true,
                            label: l10n.agentBrowserLiveAddressLabel,
                            child: TextField(
                              key: const ValueKey(
                                ScenarioKeys.agentBrowserLiveAddressField,
                              ),
                              controller: controller,
                              focusNode: focusNode,
                              keyboardType: TextInputType.url,
                              textInputAction: TextInputAction.go,
                              autocorrect: false,
                              enableSuggestions: false,
                              cursorColor: chroma.accent,
                              style: AppTypography.controlValue.copyWith(
                                color: chroma.textPrimary,
                              ),
                              decoration: InputDecoration.collapsed(
                                hintText: l10n.agentBrowserLiveAddressLabel,
                                hintStyle: AppTypography.controlValue.copyWith(
                                  color: chroma.textDisabled,
                                ),
                              ),
                              onSubmitted: (value) {
                                final trimmed = value.trim();
                                if (trimmed.isEmpty) return;
                                onNavigate(
                                  AgentBrowserUserNavigation.open,
                                  url: trimmed,
                                );
                              },
                            ),
                          )
                        : Semantics(
                            label: l10n.agentBrowserLiveAddressLabel,
                            value: url?.toString() ?? '',
                            excludeSemantics: true,
                            child: _ReadOnlyAddress(url: url),
                          ),
                  ),
                  if (live.loading && reduce)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.s,
                      ),
                      child: Text(
                        l10n.loading,
                        style: AppTypography.compactLabel.copyWith(
                          color: chroma.textTertiary,
                        ),
                      ),
                    ),
                  const SizedBox(width: AppSpacing.m),
                ],
              ),
            ),
            if (live.loading && !reduce)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: LinearProgressIndicator(
                  minHeight: 2,
                  color: chroma.accent,
                  backgroundColor: Colors.transparent,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ReadOnlyAddress extends StatelessWidget {
  const _ReadOnlyAddress({required this.url});

  final Uri? url;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final host = url?.host;
    final path = url == null || url!.path == '/' ? '' : url!.path;
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: (host == null || host.isEmpty)
                ? l10n.agentBrowserTitle
                : host,
            style: TextStyle(
              color: chroma.textPrimary,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (path.isNotEmpty)
            TextSpan(
              text: path,
              style: TextStyle(color: chroma.textTertiary),
            ),
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: AppTypography.controlValue,
    );
  }
}

class _NavButton extends StatelessWidget {
  const _NavButton({
    required this.keyValue,
    required this.icon,
    required this.label,
    required this.onPressed,
  });

  final String keyValue;
  final IconData icon;
  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      key: ValueKey(keyValue),
      button: true,
      enabled: onPressed != null,
      onTap: onPressed,
      label: label,
      excludeSemantics: true,
      child: SizedBox.square(
        dimension: 44,
        child: IconButton(
          onPressed: onPressed,
          tooltip: label,
          icon: Icon(icon, size: 16),
          color: context.chroma.textSecondary,
          disabledColor: context.chroma.textDisabled,
        ),
      ),
    );
  }
}

class _InControlBanner extends StatelessWidget {
  const _InControlBanner({required this.reason});

  /// The recovery reason ("Sign in to continue"), or null for a manual
  /// takeover.
  final String? reason;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final tone = reason == null
        ? AgentWorkbenchTone.live
        : AgentWorkbenchTone.attention;
    final spec = AgentWorkbenchToneSpec.resolve(context, tone);
    final body = l10n.agentBrowserLiveInControlBody;
    return Semantics(
      container: true,
      liveRegion: true,
      label: reason == null ? body : '$reason. $body',
      excludeSemantics: true,
      child: AgentWorkbenchSurface(
        tone: tone,
        borderRadius: AppRadius.rM,
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.m,
          vertical: AppSpacing.s + 2,
        ),
        child: Row(
          crossAxisAlignment: reason == null
              ? CrossAxisAlignment.center
              : CrossAxisAlignment.start,
          children: [
            Icon(AppIcons.takeControl, size: 16, color: spec.foreground),
            const SizedBox(width: AppSpacing.s),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (reason != null) ...[
                    Text(
                      reason!,
                      style: AppTypography.controlValue.copyWith(
                        color: spec.foreground,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                  ],
                  Text(
                    body,
                    style: AppTypography.controlValue.copyWith(
                      color: context.chroma.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SessionEnded extends StatelessWidget {
  const _SessionEnded({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: chroma.surfaceRaised,
        borderRadius: AppRadius.rM,
        border: Border.all(color: chroma.borderSubtle),
      ),
      child: Center(
        child: Semantics(
          liveRegion: true,
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.l),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(AppIcons.language, size: 22, color: chroma.textDisabled),
                const SizedBox(height: AppSpacing.s),
                Text(
                  label,
                  textAlign: TextAlign.center,
                  style: AppTypography.controlValue.copyWith(
                    color: chroma.textTertiary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PanelFooter extends StatelessWidget {
  const _PanelFooter({
    required this.wide,
    required this.status,
    required this.statusActive,
    required this.inControl,
    required this.busy,
    required this.onStop,
    required this.onPrimary,
  });

  final bool wide;
  final String status;
  final bool statusActive;
  final bool inControl;
  final bool busy;
  final VoidCallback? onStop;
  final VoidCallback? onPrimary;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final statusLine = Semantics(
      liveRegion: true,
      child: Row(
        children: [
          AgentBrowserLiveDot(
            color: inControl ? chroma.textDisabled : chroma.accent,
            active: statusActive,
          ),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Text(
              status,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.controlValue.copyWith(
                color: chroma.textSecondary,
              ),
            ),
          ),
        ],
      ),
    );
    final stop = onStop == null
        ? null
        : OutlinedButton.icon(
            key: const ValueKey(ScenarioKeys.agentBrowserLiveStopButton),
            onPressed: onStop,
            icon: const Icon(AppIcons.stop, size: 14),
            label: Text(l10n.stop),
            style: OutlinedButton.styleFrom(
              foregroundColor: chroma.danger,
              side: BorderSide(color: chroma.borderStrong),
              minimumSize: const Size(0, 44),
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              shape: RoundedRectangleBorder(borderRadius: AppRadius.rS),
              textStyle: AppTypography.controlValue.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          );
    final primary = onPrimary == null
        ? null
        : FilledButton.icon(
            key: ValueKey(
              inControl
                  ? ScenarioKeys.agentBrowserLiveGiveBackButton
                  : ScenarioKeys.agentBrowserLiveTakeControlButton,
            ),
            onPressed: busy ? null : onPrimary,
            icon: Icon(
              inControl ? AppIcons.playArrow : AppIcons.takeControl,
              size: 15,
            ),
            label: Text(
              inControl
                  ? l10n.agentBrowserLiveGiveBack
                  : l10n.agentBrowserLiveTakeControl,
            ),
            style: FilledButton.styleFrom(
              backgroundColor: chroma.accent,
              foregroundColor: chroma.onAccent,
              disabledBackgroundColor: chroma.accent.withValues(alpha: 0.5),
              disabledForegroundColor: chroma.onAccent,
              minimumSize: const Size(0, 44),
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              shape: RoundedRectangleBorder(borderRadius: AppRadius.rS),
              textStyle: AppTypography.controlValue.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          );
    if (wide) {
      return Row(
        children: [
          Expanded(child: statusLine),
          if (stop != null) ...[const SizedBox(width: AppSpacing.m), stop],
          if (primary != null) ...[
            const SizedBox(width: AppSpacing.s),
            primary,
          ],
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        statusLine,
        if (stop != null || primary != null) ...[
          const SizedBox(height: AppSpacing.s),
          Row(
            children: [
              if (stop != null) Expanded(child: stop),
              if (stop != null && primary != null)
                const SizedBox(width: AppSpacing.s),
              if (primary != null) Expanded(flex: 2, child: primary),
            ],
          ),
        ],
      ],
    );
  }
}
