// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/async/bounded.dart';
import '../../../../../core/errors/exceptions.dart';
import '../../../../../core/utils/log_ref.dart';
import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/interaction_budgets.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../../../shared/utils/app_overlays.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import '../../../data/providers/agent_browser_controls_provider.dart';
import '../../../domain/agent_browser_live_state.dart';
import '../../../../settings/presentation/widgets/dialog_primitives.dart';

/// Presents local native dialog content only while its page is in takeover.
class AgentBrowserDialogHost extends ConsumerStatefulWidget {
  const AgentBrowserDialogHost({
    super.key,
    required this.live,
    required this.child,
  });

  final AgentBrowserLiveState? live;
  final Widget child;

  @override
  ConsumerState<AgentBrowserDialogHost> createState() => _DialogHostState();
}

class _DialogHostState extends ConsumerState<AgentBrowserDialogHost> {
  AgentBrowserDialog? _active;
  AgentBrowserDialog? _handled;
  TransitionRoute<dynamic>? _route;
  bool _retired = false;

  AgentBrowserDialog? get _pending =>
      widget.live?.inTakeover == true ? widget.live?.pendingDialog : null;

  @override
  void initState() {
    super.initState();
    _schedule();
  }

  @override
  void didUpdateWidget(covariant AgentBrowserDialogHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.live?.inTakeover != true) _handled = null;
    if (_active != null && !_active!.sameDialog(_pending)) _retired = true;
    _schedule();
  }

  void _schedule() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final active = _active;
      if (active != null) {
        if ((_retired || !active.sameDialog(_pending)) &&
            _route?.isActive == true) {
          _retired = true;
          // Remove exactly this route, even if another route is above it.
          _route!.navigator!.removeRoute(_route!);
        }
        return;
      }
      final pending = _pending;
      if (pending != null && !pending.sameDialog(_handled)) {
        unawaited(_present(pending));
      }
    });
  }

  Map<String, LogValue> _fields(AgentBrowserDialog dialog, Stopwatch clock) => {
    'operation': LogValue.token('live_dialog'),
    'sessionId': LogValue.ref(LogRef.opaque(dialog.sessionId)),
    'tabId': LogValue.ref(LogRef.uuid(dialog.tabId)),
    'pageId': LogValue.ref(LogRef.opaque(dialog.pageId)),
    'operationId': LogValue.ref(LogRef.uuid(dialog.id)),
    'kind': LogValue.token(dialog.type),
    'elapsedMs': LogValue.elapsed(clock.elapsed),
  };

  Future<void> _present(AgentBrowserDialog dialog) async {
    _active = dialog;
    _handled = dialog;
    _retired = false;
    final controls = ref.read(agentBrowserControlsProvider);
    final clock = Stopwatch()..start();
    final input = TextEditingController(text: dialog.defaultValue);
    AppLogger.instance.event(
      LogEvents.agentBrowserNativeCallStarted,
      fields: _fields(dialog, clock),
    );
    try {
      final answer = await showAppDialog<bool>(
        context: context,
        onRouteCreated: (route) => _route = route as TransitionRoute<dynamic>,
        builder: (context) => _PageDialog(dialog: dialog, input: input),
      );
      // Keep the old modal's lifecycle joined before showing any replacement.
      await _route?.completed;
      if (_retired || !mounted || !dialog.sameDialog(_pending)) {
        AppLogger.instance.event(
          LogEvents.agentBrowserNativeCallCancelled,
          fields: _fields(dialog, clock),
        );
        if (mounted && widget.live?.inTakeover == true) _gone();
        return;
      }
      final accepted = answer ?? dialog.type == 'alert';
      final answered = await bounded(
        controls.answerDialog(
          dialog,
          accept: accepted,
          text: dialog.type == 'prompt' ? input.text : null,
        ),
        within: InteractionBudgets.longOperation,
        onTimeout: LogEvents.agentBrowserDialogAnswerTimedOut,
      );
      AppLogger.instance.event(
        answered
            ? LogEvents.agentBrowserNativeCallOk
            : LogEvents.agentBrowserNativeCallCancelled,
        fields: {
          ..._fields(dialog, clock),
          'decision': LogValue.token(accepted ? 'accept' : 'dismiss'),
        },
      );
      if (!answered && mounted) _gone();
    } catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.agentBrowserNativeCallTimedOut
            : LogEvents.agentBrowserNativeCallFailed,
        fields: {
          ..._fields(dialog, clock),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.agentBrowserFailureUnclassified,
          ),
          ...asyncFailureFields(
            error,
            source: 'agent_browser_dialog_host',
            operation: 'live_dialog',
            category: 'agent',
          ),
        },
      );
      if (mounted) {
        AppFeedback.error(
          context,
          AppLocalizations.of(context)!.agentBrowserLiveActionFailed,
        );
      }
    } finally {
      input.dispose();
      _route = null;
      _active = null;
      if (mounted) _schedule();
    }
  }

  void _gone() => AppFeedback.show(
    context,
    message: AppLocalizations.of(context)!.agentBrowserDialogGone,
  );

  @override
  void dispose() {
    _retired = true;
    final route = _route;
    // The parent route may be tearing down the navigator at the same time.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (route?.isActive == true) route!.navigator!.removeRoute(route);
    });
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _PageDialog extends StatelessWidget {
  const _PageDialog({required this.dialog, required this.input});

  final AgentBrowserDialog dialog;
  final TextEditingController input;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final title = switch (dialog.type) {
      'confirm' => l10n.agentBrowserDialogConfirmTitle,
      'prompt' => l10n.agentBrowserDialogPromptTitle,
      'beforeunload' => l10n.agentBrowserDialogBeforeUnloadTitle,
      _ => l10n.agentBrowserDialogAlertTitle,
    };
    final style = Theme.of(
      context,
    ).textTheme.bodyMedium!.copyWith(color: context.chroma.textSecondary);
    final lineHeight =
        MediaQuery.textScalerOf(context).scale(style.fontSize!) *
        (style.height ?? 1);
    return AppDialog(
      title: title,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: lineHeight * 12),
            child: SingleChildScrollView(
              child: SelectableText(dialog.message, style: style),
            ),
          ),
          const SizedBox(height: AppSpacing.s),
          Text(
            dialog.origin,
            style: AppTypography.supporting.copyWith(
              color: context.chroma.textTertiary,
            ),
          ),
          if (dialog.type == 'prompt') ...[
            const SizedBox(height: AppSpacing.m),
            Semantics(
              label: title,
              textField: true,
              child: TextField(
                controller: input,
                autofocus: true,
                autocorrect: false,
                enableSuggestions: false,
                decoration: appDialogInputDecoration(context, hint: ''),
                onSubmitted: (_) => Navigator.pop(context, true),
              ),
            ),
          ],
        ],
      ),
      actions: [
        if (dialog.type != 'alert')
          IntrinsicWidth(
            child: AppDialogButton(
              variant: AppDialogButtonVariant.ghost,
              onPressed: () => Navigator.pop(context, false),
              label: dialog.type == 'beforeunload'
                  ? l10n.agentBrowserDialogStay
                  : l10n.cancel,
            ),
          ),
        IntrinsicWidth(
          child: AppDialogButton(
            onPressed: () => Navigator.pop(context, true),
            label: dialog.type == 'beforeunload'
                ? l10n.agentBrowserDialogLeave
                : l10n.ok,
          ),
        ),
      ],
    );
  }
}
