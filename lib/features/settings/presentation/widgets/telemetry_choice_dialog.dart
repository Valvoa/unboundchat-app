// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/open_rail/kit/option_card.dart';
import '../../../../shared/widgets/open_rail/wait_indicator.dart';
import '../../data/providers/telemetry_choice_providers.dart';
import 'dialog_primitives.dart';

/// An acknowledged answer. [effect] completes once the choice's full effect
/// has finished: with its failure, or `null` when it succeeded. It never
/// throws, and its failure is already logged. [choice] is its
/// [TelemetryChoiceOwner] claim.
typedef TelemetryChoiceAnswer = ({
  bool granted,
  int choice,
  Future<(Object, StackTrace)?> effect,
});

/// Asks whether to send optional usage statistics and crash reports.
///
/// [onAnswered] runs once this device acknowledged the choice, before the
/// dialog closes and even if it was disposed meanwhile; an acknowledgement
/// after the storage budget, which already showed or logged the failure to
/// save, still runs it, once. The returned future
/// completes when the dialog starts closing; its route's `completed` follows
/// once the closing transition has ended. If the user closed it, nothing was
/// written. If its host closed it while a save ran ([TelemetryChoiceOwner]
/// `saving`), that save may still be acknowledged later.
Future<void> showTelemetryChoiceDialog(
  BuildContext context, {
  required ValueChanged<TelemetryChoiceAnswer> onAnswered,
  void Function(Route<dynamic> route)? onRouteCreated,
}) => showAppDialog<void>(
  context: context,
  onRouteCreated: onRouteCreated,
  builder: (_) => _TelemetryChoiceDialog(onAnswered: onAnswered),
);

class _TelemetryChoiceDialog extends ConsumerStatefulWidget {
  const _TelemetryChoiceDialog({required this.onAnswered});

  final ValueChanged<TelemetryChoiceAnswer> onAnswered;

  @override
  ConsumerState<_TelemetryChoiceDialog> createState() =>
      _TelemetryChoiceDialogState();
}

class _TelemetryChoiceDialogState
    extends ConsumerState<_TelemetryChoiceDialog> {
  static final _fields = {'operation': LogValue.token('telemetry_choice')};

  /// The choice being saved, or kept after it was acknowledged.
  bool? _saving;
  bool _failed = false;

  Future<void> _choose(bool granted) async {
    if (_saving != null) return;
    final analytics = ref.read(analyticsServiceProvider);
    final enabled = ref.read(analyticsEnabledProvider.notifier);
    final owner = ref.read(telemetryChoiceOwnerProvider);
    final onAnswered = widget.onAnswered;
    final choice = owner.claim();
    _failed = false;
    // The Settings writer: a no denies both transports before any wait.
    final save = ref.read(sentryServiceProvider).saveTelemetryChoice(granted);
    if (!granted) enabled.state = false;
    // Observed at once, so a fast failure is never unhandled.
    final effect = save.completion.then<(Object, StackTrace)?>(
      (_) => null,
      // log-hygiene: ignore reported below once acknowledged; the service logs every failure
      onError: (Object error, StackTrace stackTrace) => (error, stackTrace),
    );
    var acknowledged = false;
    // In flight until acknowledged or refused: a refusal has no deadline of
    // its own, so it can still win after the guard gave up on it.
    owner.beginSave();
    unawaited(
      save.acknowledged
          .then<void>(
            (_) {},
            // log-hygiene: ignore the guard below reports a failed acknowledgement
            onError: (Object _, StackTrace _) {},
          )
          .whenComplete(owner.endSave),
    );
    await runGuardedAction<bool>(
      context,
      event: LogEvents.settingsAnalyticsPreferenceFailed,
      within: InteractionBudgets.storage,
      silent: true,
      fields: _fields,
      setBusy: (busy) {
        if (busy) setState(() => _saving = granted);
      },
      action: () async {
        await save.acknowledged;
        acknowledged = true;
        return true;
      },
    );
    enabled.state = analytics.isEnabled;
    // An answer's full effect is observed and its failure logged once.
    void answer() {
      onAnswered((granted: granted, choice: choice, effect: effect));
      unawaited(
        effect.then((failure) {
          if (failure != null) {
            reportActionFailure(
              event: LogEvents.settingsAnalyticsPreferenceFailed,
              errorCode: AppErrorCode.boundedOperationFailed,
              error: failure.$1,
              stackTrace: failure.$2,
              fields: _fields,
            );
          }
          enabled.state = analytics.isEnabled;
        }),
      );
    }

    if (!acknowledged) {
      // Logged by the guard. A refusal it gave up on can still be saved,
      // even after this dialog is gone: that late acknowledgement answers
      // and, while its callout is still shown, closes it as in time.
      unawaited(
        save.acknowledged.then<void>(
          (_) {
            answer();
            if (mounted && owner.isCurrent(choice)) _close();
          },
          // log-hygiene: ignore the guard above reported this failure
          onError: (Object _, StackTrace _) {},
        ),
      );
      // Reporting stays off; tapping a card retries.
      if (!mounted) return;
      setState(() {
        _saving = null;
        _failed = true;
      });
      final l10n = AppLocalizations.of(context)!;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _focusCard(
          granted ? l10n.telemetryChoiceSend : l10n.telemetryChoiceDecline,
        ),
      );
      return;
    }
    answer();
    if (!mounted) return;
    _close();
  }

  /// Closes this route only, also when another route covers it.
  void _close() {
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) return;
    if (route.isCurrent) {
      route.navigator!.pop();
    } else {
      route.navigator!.removeRoute(route);
    }
  }

  /// OptionCard owns its focus node; reach the one its InkWell registered.
  void _focusCard(String title) {
    void focus(Element element) {
      if (element.widget is Focus) {
        // Below the Focus and its inherited scope, the node is the InkWell's.
        element.visitChildElements(
          (scope) => scope.visitChildElements(
            (child) => Focus.of(child, createDependency: false).requestFocus(),
          ),
        );
      } else {
        element.visitChildElements(focus);
      }
    }

    void find(Element element) {
      final widget = element.widget;
      if (widget is OptionCard && widget.title == title) {
        focus(element);
      } else {
        element.visitChildElements(find);
      }
    }

    if (mounted) context.visitChildElements(find);
  }

  /// System Back under a Router. GoRouter cannot pop past the startup shell
  /// while onboarding withholds it, so this route consumes Back itself. A
  /// route covering it without its own handler keeps Back too: this route
  /// never pops it, and onboarding beneath never receives it.
  Future<bool> _onBack() async {
    final route = ModalRoute.of(context);
    if (route == null) return false;
    if (!route.isCurrent || _saving != null) return true;
    return route.navigator!.maybePop();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final dialog = PopScope<void>(
      canPop: _saving == null,
      child: Semantics(
        scopesRoute: true,
        namesRoute: true,
        explicitChildNodes: true,
        label: l10n.helpImproveApp,
        child: AppDialog(
          title: l10n.helpImproveApp,
          body: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(l10n.telemetryChoiceBody),
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    AppIcons.shieldOutlined,
                    size: 16,
                    color: chroma.textTertiary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      l10n.telemetryChoiceContents,
                      style: AppTypography.supporting.copyWith(
                        color: chroma.textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              if (_failed) ...[
                _SaveFailedCallout(message: l10n.telemetryChoiceSaveFailed),
                const SizedBox(height: 12),
              ],
              // Both choices keep one height, however their labels wrap. The
              // key keeps their state while the callout comes and goes.
              IntrinsicHeight(
                key: const ValueKey('choices'),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: _card(context, granted: true)),
                    const SizedBox(height: AppSpacing.s),
                    Expanded(child: _card(context, granted: false)),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Text(
                l10n.telemetryChoiceSettingsHint,
                style: AppTypography.supporting.copyWith(
                  color: chroma.textTertiary,
                ),
              ),
            ],
          ),
          actions: const [],
        ),
      ),
    );
    return Router.maybeOf(context) == null
        ? dialog
        : BackButtonListener(onBackButtonPressed: _onBack, child: dialog);
  }

  Widget _card(BuildContext context, {required bool granted}) {
    final l10n = AppLocalizations.of(context)!;
    final busy = _saving == granted;
    return OptionCard(
      icon: granted ? AppIcons.insightsOutlined : AppIcons.doNotDisturbOutlined,
      title: granted ? l10n.telemetryChoiceSend : l10n.telemetryChoiceDecline,
      busy: busy,
      semanticValue: busy ? l10n.loading : null,
      // The busy footprint keeps the chevron's 18-point space.
      trailing: SizedBox.square(
        dimension: 18,
        child: Center(
          child: busy
              ? const PixelHopIndicator(scale: .5)
              : Transform.flip(
                  flipX: Directionality.of(context) == TextDirection.rtl,
                  child: Icon(
                    AppIcons.chevronRight,
                    size: 18,
                    color: context.chroma.textTertiary,
                  ),
                ),
        ),
      ),
      onTap: _saving == null ? () => unawaited(_choose(granted)) : null,
    );
  }
}

/// The temporary tone of the onboarding admission notice, without its title
/// or Retry: tapping a card again is the retry.
class _SaveFailedCallout extends StatelessWidget {
  const _SaveFailedCallout({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: AppSpacing.m,
        ),
        decoration: BoxDecoration(
          color: chroma.warningContainer,
          borderRadius: AppRadius.rS,
          border: Border.all(color: chroma.warning.withValues(alpha: 0.45)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: ExcludeSemantics(
                child: Icon(
                  AppIcons.errorOutline,
                  size: 18,
                  color: chroma.warning,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                message,
                style: AppTypography.supporting.copyWith(
                  fontSize: 13,
                  height: 1.45,
                  color: chroma.textPrimary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
