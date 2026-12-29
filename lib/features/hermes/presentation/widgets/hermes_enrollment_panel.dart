// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../shared/providers/pending_identity_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/app_surface.dart';
import '../../../../shared/widgets/open_rail/wait_indicator.dart';
import '../../hermes_cli_command.dart';
import 'hermes_command_block.dart';
import '../../hermes_management_controller.dart';
import '../../hermes_management_models.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';

// Verified against stock Hermes v2026.8.31 `gateway/run.py`, which resolves
// the `display` section's `tool_progress` key (off | new | all | verbose).
// Kept as one constant behind an ARB placeholder so an upstream rename is a
// one-line change and never an ARB migration.
const _hermesToolProgressSetting = 'display.tool_progress: verbose';

/// Restarts Hermes when sent to the agent in its chat.
const _restartInChat = '/restart';

class HermesEnrollmentPanel extends ConsumerStatefulWidget {
  const HermesEnrollmentPanel({
    super.key,
    required this.state,
    required this.managementEnabled,
    required this.onIssueEnrollmentCode,
    this.onCloseSetup,
  });

  final HermesManagementState state;
  final bool managementEnabled;

  /// Owned by the screen so the action shares the confirmation scope the other
  /// confirm-then-mutate flows use.
  final VoidCallback onIssueEnrollmentCode;
  final VoidCallback? onCloseSetup;

  @override
  ConsumerState<HermesEnrollmentPanel> createState() =>
      _HermesEnrollmentPanelState();
}

class _HermesEnrollmentPanelState extends ConsumerState<HermesEnrollmentPanel> {
  Timer? _countdownTimer;
  DateTime? _scheduledExpiry;
  final _signInFocus = FocusNode(debugLabel: 'hermes-enrollment-sign-in');
  final _createFocus = FocusNode(debugLabel: 'hermes-issue-enrollment-code');

  /// Set by a sign-in this panel started; consumed once Create is enabled.
  bool _focusCreateWhenEnabled = false;

  @override
  void didUpdateWidget(HermesEnrollmentPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    _scheduleCountdown();
    _focusCreateIfEnabled();
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    _signInFocus.dispose();
    _createFocus.dispose();
    super.dispose();
  }

  Future<void> _signIn() async {
    final signedIn = await ref.read(identityDialogLauncherProvider)(context);
    if (!mounted) return;
    if (signedIn == true) {
      _focusCreateWhenEnabled = true;
      _focusCreateIfEnabled();
    } else {
      _signInFocus.requestFocus();
    }
  }

  void _focusCreateIfEnabled() {
    if (!_focusCreateWhenEnabled || !widget.managementEnabled) return;
    _focusCreateWhenEnabled = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _createFocus.context != null) _createFocus.requestFocus();
    });
  }

  void _scheduleCountdown() {
    final enrollment = widget.state.enrollment;
    final expiresAt = enrollment.status == HermesEnrollmentStatus.active
        ? enrollment.expiresAt
        : null;
    if (expiresAt == null) {
      _countdownTimer?.cancel();
      _countdownTimer = null;
      _scheduledExpiry = null;
      return;
    }
    if (_countdownTimer != null && _scheduledExpiry == expiresAt) return;
    _countdownTimer?.cancel();
    _scheduledExpiry = expiresAt;
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    _scheduleCountdown();
    final l10n = AppLocalizations.of(context)!;
    final state = widget.state;
    final issuing =
        state.activeOperation == HermesManagementOperation.issueEnrollmentCode;
    final enrollment = state.enrollment;
    final signInRequired = state.access == HermesManagementAccess.signedOut;

    return AppSurface(
      key: const ValueKey('hermes-enrollment-panel'),
      margin: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
      padding: const EdgeInsets.all(AppSpacing.l),
      borderRadius: AppRadius.rM,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(AppIcons.cloud, size: 20, color: context.chroma.accentInk),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Text(
                  l10n.hermesSimpleModeSheetTitle,
                  style: AppTypography.sectionTitle.copyWith(
                    color: context.chroma.textPrimary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.m),
          Text(
            l10n.hermesEnrollmentOverview,
            style: AppTypography.controlValue.copyWith(
              color: context.chroma.textSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.m),
          if (enrollment.status == HermesEnrollmentStatus.active)
            _buildActiveEnrollment(context, enrollment)
          else if (enrollment.status == HermesEnrollmentStatus.enrolled)
            _buildEnrolled(context, l10n)
          else if (enrollment.status == HermesEnrollmentStatus.connected)
            _buildConnectedEnrollment(l10n)
          else ...[
            if (enrollment.status == HermesEnrollmentStatus.expired)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.m),
                child: AppCallout(
                  tone: CalloutTone.warning,
                  icon: AppIcons.history,
                  message: l10n.hermesEnrollmentExpired,
                ),
              ),
            if (enrollment.status == HermesEnrollmentStatus.issuanceUnknown)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.m),
                child: AppCallout(
                  tone: CalloutTone.warning,
                  icon: AppIcons.warningAmberOutlined,
                  title: l10n.hermesEnrollmentUncertain,
                  message: l10n.hermesEnrollmentUncertainHelp,
                ),
              ),
            if (signInRequired) _buildSignInHint(l10n),
            Wrap(
              spacing: AppSpacing.s,
              runSpacing: AppSpacing.s,
              children: [
                if (signInRequired) _buildSignInButton(l10n),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    key: const ValueKey('hermes-issue-enrollment-code'),
                    focusNode: _createFocus,
                    onPressed: widget.managementEnabled && !issuing
                        ? widget.onIssueEnrollmentCode
                        : null,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(44, 44),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (issuing)
                          const SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        else
                          const Icon(AppIcons.keyOutlined),
                        const SizedBox(width: AppSpacing.s),
                        Flexible(
                          child: Text(
                            l10n.hermesCreateEnrollmentCode,
                            textAlign: TextAlign.center,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (issuing || enrollment.status != HermesEnrollmentStatus.none)
                  SizedBox(
                    width: double.infinity,
                    child: _buildCloseButton(l10n),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildCloseButton(AppLocalizations l10n) => OutlinedButton(
    key: const ValueKey('hermes-close-setup'),
    onPressed: _closeSetup,
    style: OutlinedButton.styleFrom(minimumSize: const Size(44, 44)),
    child: Text(l10n.hermesCloseSetup),
  );

  Widget _buildSignInHint(AppLocalizations l10n) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.m),
      child: AppCallout(
        tone: CalloutTone.info,
        icon: AppIcons.accountCircle,
        message: l10n.hermesEnrollmentSignInHint,
      ),
    );
  }

  Widget _buildSignInButton(AppLocalizations l10n) {
    return SizedBox(
      width: double.infinity,
      child: FilledButton(
        key: const ValueKey('hermes-enrollment-sign-in'),
        focusNode: _signInFocus,
        onPressed: () => unawaited(_signIn()),
        style: FilledButton.styleFrom(minimumSize: const Size(44, 44)),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(AppIcons.login, size: 18),
            const SizedBox(width: AppSpacing.s),
            Flexible(child: Text(l10n.signIn, textAlign: TextAlign.center)),
          ],
        ),
      ),
    );
  }

  Widget _buildActiveEnrollment(
    BuildContext context,
    HermesEnrollmentState enrollment,
  ) {
    final l10n = AppLocalizations.of(context)!;
    final now = ref.watch(hermesManagementNowProvider)().toUtc();
    final remaining = enrollment.expiresAt!.difference(now);
    final expiresIn = l10n.hermesEnrollmentExpiresIn(
      _formatRemaining(remaining.isNegative ? Duration.zero : remaining),
    );
    final relayBaseUri = ref.watch(hermesManagementRelayBaseUriProvider);
    HermesCliCommands? commands;
    String? configurationError;
    if (relayBaseUri == null) {
      configurationError = l10n.hermesCommandUnavailable;
    } else {
      try {
        commands = buildHermesCliCommands(
          enrollmentCode: enrollment.code!,
          relayBaseUri: relayBaseUri,
        );
      } on ArgumentError {
        configurationError = l10n.hermesCommandUnavailable;
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          commands == null
              ? l10n.hermesPairingCodeExplainNoMessage
              : l10n.hermesPairingCodeExplain,
          style: AppTypography.controlValue.copyWith(
            color: context.chroma.textSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.s),
        HermesCommandBlock(
          label: l10n.hermesPairingCodeLabel,
          command: enrollment.code!,
          copyLabel: l10n.copy,
          // The message below carries the code, so only the message is copied.
          onCopy: commands != null ? null : () => _copy(enrollment.code!),
          semanticValue: expiresIn,
          responsiveHeader: true,
        ),
        const SizedBox(height: AppSpacing.s),
        _PairingStatus(expiresIn: expiresIn),
        const SizedBox(height: AppSpacing.m),
        if (commands case final readyCommands?) ...[
          _buildAgentMessage(l10n, readyCommands),
          const SizedBox(height: AppSpacing.s),
          _buildToolProgressTip(context, l10n),
        ] else if (configurationError != null)
          AppCallout(
            tone: CalloutTone.error,
            icon: AppIcons.warningAmberOutlined,
            message: configurationError,
          ),
        const SizedBox(height: AppSpacing.m),
        Wrap(
          spacing: AppSpacing.s,
          runSpacing: AppSpacing.s,
          children: [
            SizedBox(
              width: double.infinity,
              child: OutlinedButton(
                key: const ValueKey('hermes-close-setup'),
                onPressed: _closeSetup,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(44, 44),
                ),
                child: Text(l10n.hermesCloseSetup),
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// The one message the person sends to their agent, and what to do next.
  Widget _buildAgentMessage(AppLocalizations l10n, HermesCliCommands commands) {
    final message = l10n.hermesPairingAgentMessage(
      commands.configCommand,
      commands.enrollCommand,
    );
    final afterSend = l10n.hermesPairingAfterSend(commands.restart);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        HermesCommandBlock(
          key: const ValueKey('hermes-pairing-message'),
          label: l10n.hermesPairingMessageLabel,
          command: message,
          copyLabel: l10n.hermesPairingCopyMessage,
          copySemanticLabel: l10n.hermesPairingCopyMessageSemantics,
          onCopy: () => _copy(message),
          responsiveHeader: true,
        ),
        const SizedBox(height: AppSpacing.s),
        Text(
          // A word joiner keeps the command on one line; it is not spoken.
          afterSend.replaceAll(
            _restartInChat,
            '/${String.fromCharCode(0x2060)}restart',
          ),
          key: const ValueKey('hermes-pairing-after-send'),
          semanticsLabel: afterSend,
          style: AppTypography.supporting.copyWith(
            color: context.chroma.textSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          l10n.hermesPairingTerminalHint,
          key: const ValueKey('hermes-pairing-terminal-hint'),
          style: AppTypography.supporting.copyWith(
            color: context.chroma.textTertiary,
          ),
        ),
      ],
    );
  }

  /// The agent has used the code and only needs a restart. No Create button,
  /// because a second code would set up a second agent.
  Widget _buildEnrolled(BuildContext context, AppLocalizations l10n) {
    HermesCommandBlock restart(String key, String label, String command) =>
        HermesCommandBlock(
          key: ValueKey(key),
          label: label,
          command: command,
          copyLabel: l10n.copy,
          copySemanticLabel: '${l10n.copy}: $command',
          onCopy: () => _copy(command),
          responsiveHeader: true,
          ltrCommand: true,
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          container: true,
          liveRegion: true,
          child: Text(
            l10n.hermesPairingJoined,
            key: const ValueKey('hermes-pairing-joined'),
            style: AppTypography.controlValue.copyWith(
              color: context.chroma.textSecondary,
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.s),
        const _PairingStatus(),
        const SizedBox(height: AppSpacing.m),
        restart(
          'hermes-restart-chat',
          l10n.hermesPairingRestartInChat,
          _restartInChat,
        ),
        const SizedBox(height: AppSpacing.s),
        restart(
          'hermes-restart-computer',
          l10n.hermesPairingRestartOnComputer,
          hermesRestartCommand,
        ),
        const SizedBox(height: AppSpacing.s),
        Text(
          l10n.hermesPairingAfterRestart,
          key: const ValueKey('hermes-pairing-after-restart'),
          style: AppTypography.supporting.copyWith(
            color: context.chroma.textSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.s),
        Text(
          l10n.hermesPairingAgentError,
          key: const ValueKey('hermes-pairing-agent-error'),
          style: AppTypography.supporting.copyWith(
            color: context.chroma.textSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.s),
        _buildToolProgressTip(context, l10n),
        const SizedBox(height: AppSpacing.m),
        _buildCloseButton(l10n),
      ],
    );
  }

  /// Replaces the used code and its commands; no Create button, because a
  /// second code would set up a second agent.
  Widget _buildConnectedEnrollment(AppLocalizations l10n) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          container: true,
          liveRegion: true,
          child: AppCallout(
            key: const ValueKey('hermes-enrollment-connected'),
            tone: CalloutTone.success,
            icon: AppIcons.checkCircle,
            message: l10n.connected,
          ),
        ),
        const SizedBox(height: AppSpacing.m),
        SizedBox(
          width: double.infinity,
          child: OutlinedButton(
            key: const ValueKey('hermes-close-setup'),
            onPressed: _closeSetup,
            style: OutlinedButton.styleFrom(minimumSize: const Size(44, 44)),
            child: Text(l10n.hermesCloseSetup),
          ),
        ),
      ],
    );
  }

  /// The config key is a literal the user retypes on the Hermes machine, so it
  /// stays mono and forced LTR even inside an RTL sentence; only the sentence
  /// around it is translated.
  Widget _buildToolProgressTip(BuildContext context, AppLocalizations l10n) {
    final tip = l10n.hermesToolProgressTip(_hermesToolProgressSetting);
    final style = AppTypography.supporting.copyWith(
      color: context.chroma.textSecondary,
    );
    final splitAt = tip.indexOf(_hermesToolProgressSetting);
    Widget literal({TextScaler? textScaler}) => Directionality(
      textDirection: TextDirection.ltr,
      child: Text(
        _hermesToolProgressSetting,
        key: const ValueKey('hermes-tool-progress-setting'),
        style: AppTypography.mono.copyWith(color: context.chroma.textPrimary),
        textScaler: textScaler,
      ),
    );
    if (splitAt < 0) {
      // A translation that dropped the placeholder must still show the key.
      return Semantics(
        container: true,
        label: tip,
        child: ExcludeSemantics(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(tip, style: style),
              literal(),
            ],
          ),
        ),
      );
    }
    final after = splitAt + _hermesToolProgressSetting.length;
    return Semantics(
      container: true,
      label: tip,
      child: ExcludeSemantics(
        child: Text.rich(
          TextSpan(
            children: [
              TextSpan(text: tip.substring(0, splitAt)),
              WidgetSpan(
                alignment: PlaceholderAlignment.baseline,
                baseline: TextBaseline.alphabetic,
                // The sentence already scales the widgets inside it.
                child: literal(textScaler: TextScaler.noScaling),
              ),
              TextSpan(text: tip.substring(after)),
            ],
          ),
          key: const ValueKey('hermes-tool-progress-tip'),
          style: style,
        ),
      ),
    );
  }

  void _closeSetup() {
    ref.read(hermesManagementControllerProvider.notifier).closeSetup();
    widget.onCloseSetup?.call();
  }

  void _copy(String value) {
    final context = this.context;
    final l10n = AppLocalizations.of(context)!;
    unawaited(
      Clipboard.setData(ClipboardData(text: value)).then(
        (_) {
          if (context.mounted) {
            AppFeedback.success(context, l10n.copiedToClipboard);
          }
        },
        // log-hygiene: ignore reported by reportHermesSetupCopyFailure (hermes_management_controller.dart)
        onError: (Object error, StackTrace stack) {
          reportHermesSetupCopyFailure(error, stack);

          if (context.mounted) {
            AppFeedback.error(context, l10n.hermesCopyFailed);
          }
        },
      ),
    );
  }
}

/// The waiting label and the code's lifetime: one line when both fit, otherwise
/// the lifetime on its own row. Without a lifetime only the waiting label.
class _PairingStatus extends StatelessWidget {
  const _PairingStatus({this.expiresIn});

  static const _separator = ' · ';
  static const _indicatorWidth = 19.0;
  static const _indicatorGap = 10.0;

  final String? expiresIn;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final waiting = l10n.hermesPairingWaiting;
    final color = context.chroma.textTertiary;
    final expiryStyle = AppTypography.supporting.copyWith(color: color);
    // The label style of [PixelHopIndicator], whose own label cannot wrap.
    final waitingStyle = AppTypography.settingsTitle.copyWith(
      fontSize: 13,
      fontWeight: FontWeight.w400,
      fontStyle: FontStyle.italic,
      color: color,
    );
    final label = Text(waiting, style: waitingStyle);
    final expiresIn = this.expiresIn;
    if (expiresIn == null) {
      return Row(
        children: [
          const PixelHopIndicator(),
          const SizedBox(width: _indicatorGap),
          Expanded(child: label),
        ],
      );
    }
    final expiry = Text(
      expiresIn,
      key: const ValueKey('hermes-enrollment-countdown'),
      style: expiryStyle,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        Size measure(String text, TextStyle style, [double? maxWidth]) {
          final painter = hermesTextPainter(context, text, style)
            ..layout(maxWidth: maxWidth ?? double.infinity);
          final size = painter.size;
          painter.dispose();
          return size;
        }

        // A fixed five-character time keeps the layout steady as it counts.
        final reserved = l10n.hermesEnrollmentExpiresIn('00:00');
        final oneLine =
            _indicatorWidth +
                _indicatorGap +
                measure(waiting, waitingStyle).width.ceil() +
                measure(_separator, expiryStyle).width.ceil() +
                measure(reserved, expiryStyle).width.ceil() <=
            constraints.maxWidth;
        final row = Row(
          children: [
            const PixelHopIndicator(),
            const SizedBox(width: _indicatorGap),
            if (oneLine) ...[
              label,
              Text(_separator, style: expiryStyle),
              Flexible(child: expiry),
            ] else
              Expanded(child: label),
          ],
        );
        if (oneLine) return row;
        final width = constraints.maxWidth;
        final expiryHeight = measure(reserved, expiryStyle, width).height;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            row,
            const SizedBox(height: AppSpacing.xs),
            ConstrainedBox(
              constraints: BoxConstraints(minHeight: expiryHeight),
              child: expiry,
            ),
          ],
        );
      },
    );
  }
}

String _formatRemaining(Duration remaining) {
  final totalSeconds = remaining.inSeconds.clamp(0, 359999);
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}
