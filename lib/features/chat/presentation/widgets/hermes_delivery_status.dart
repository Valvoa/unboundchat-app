// SPDX-License-Identifier: MIT
import '../../../e2e/presentation/widgets/agent_identity_scope.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/database/tables.dart' show HermesOutboxReasonCode;
import '../../../../features/hermes/hermes_messenger.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../support/domain/developer_contact.dart';
import '../../../support/presentation/widgets/contact_developer_sheet.dart';

/// Where the delivery row sits relative to the text it describes.
enum HermesDeliveryPlacement { transcript, composer }

/// Shows honest Hermes delivery state and only the actions valid for it.
class HermesDeliveryStatus extends StatefulWidget {
  const HermesDeliveryStatus({
    super.key,
    required this.delivery,
    this.placement = HermesDeliveryPlacement.transcript,
    this.onRetry,
    this.onCancel,
    this.onSendAgain,
    this.onDiscard,
  });

  final HermesMessageDelivery delivery;
  final HermesDeliveryPlacement placement;
  final ValueChanged<int>? onRetry;
  final ValueChanged<int>? onCancel;
  final ValueChanged<int>? onSendAgain;
  final ValueChanged<int>? onDiscard;

  @override
  HermesDeliveryStatusState createState() => HermesDeliveryStatusState();
}

/// Owns the decision focus for a mounted delivery row.
class HermesDeliveryStatusState extends State<HermesDeliveryStatus> {
  final _statusFocus = FocusNode(skipTraversal: true);

  /// Moves focus to the review status once the transcript has reached it.
  bool focusReviewStatus() {
    if (widget.delivery.status != HermesMessageDeliveryStatus.needsReview ||
        _statusFocus.context == null ||
        !_statusFocus.canRequestFocus) {
      return false;
    }
    _statusFocus.requestFocus();
    return true;
  }

  @override
  void dispose() {
    _statusFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final delivery = widget.delivery;
    final onRetry = widget.onRetry;
    final onDiscard = widget.onDiscard;
    final l10n = AppLocalizations.of(context)!;
    final status = delivery.status;
    // A message that went out is the unremarkable case, and a word under every
    // one of them is noise the owner reads as an error surface. Nothing is
    // rendered at all — not an empty `Wrap`, which would still take a run of
    // vertical space between the bubble and the next message.
    if (status == HermesMessageDeliveryStatus.sent &&
        delivery.recoveryState == null) {
      return const SizedBox.shrink();
    }
    final label = switch (delivery.recoveryState) {
      HermesUnfinishedState.awaitingDecision => l10n.hermesDeliveryUnfinished,
      HermesUnfinishedState.interrupted => l10n.agentRunInterrupted,
      HermesUnfinishedState.discarding => l10n.hermesDeliverySending,
      HermesUnfinishedState.unconfirmed =>
        l10n.hermesPromptResponseNotConfirmed,
      null => switch (status) {
        HermesMessageDeliveryStatus.queued => l10n.hermesDeliveryQueued,
        HermesMessageDeliveryStatus.sending => l10n.hermesDeliverySending,
        HermesMessageDeliveryStatus.sent => l10n.hermesDeliverySent,
        HermesMessageDeliveryStatus.notSent => l10n.hermesDeliveryNotSent,
        HermesMessageDeliveryStatus.needsReview =>
          l10n.hermesDeliveryNeedsReview,
        HermesMessageDeliveryStatus.canceled => l10n.hermesDeliveryCanceled,
        HermesMessageDeliveryStatus.stoppedRetrying =>
          l10n.hermesDeliveryStoppedRetrying,
      },
    };
    final needsReview = status == HermesMessageDeliveryStatus.needsReview;
    final detail = needsReview
        ? l10n.hermesDeliveryReviewDetail(AgentIdentityScope.nameOf(context))
        : status == HermesMessageDeliveryStatus.notSent &&
              delivery.reasonCode ==
                  HermesOutboxReasonCode.replyTargetUnavailable
        ? l10n.hermesReplyTargetUnavailableFailure
        : status == HermesMessageDeliveryStatus.queued &&
              delivery.recoveryState == null &&
              delivery.reasonCode == HermesOutboxReasonCode.quota
        ? l10n.hermesQuotaRetryDetail
        : delivery.reasonCode == HermesOutboxReasonCode.mailboxFull
        ? l10n.hermesMailboxFullFailure
        : null;
    final bubbleForeground = _bubbleForeground(context);
    final actionStyle = TextButton.styleFrom(
      foregroundColor: bubbleForeground,
      minimumSize: const Size(AppLayout.hitTarget, AppLayout.hitTarget),
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.s),
    );

    final transcript = widget.placement == HermesDeliveryPlacement.transcript;
    final alignment = transcript ? WrapAlignment.end : WrapAlignment.start;
    final textAlign = transcript ? TextAlign.end : TextAlign.start;
    final canFocusReview = needsReview && delivery.recoveryState == null;
    final explanation = _explanation(
      context,
      label,
      detail,
      textAlign,
      bubbleForeground,
    );
    final row = Wrap(
      alignment: alignment,
      spacing: AppSpacing.s,
      runSpacing: AppSpacing.xs,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (canFocusReview)
          _ReviewExplanation(
            focusNode: _statusFocus,
            child: Wrap(
              alignment: alignment,
              spacing: AppSpacing.s,
              runSpacing: AppSpacing.xs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: explanation,
            ),
          )
        else
          ...explanation,
        if (status == HermesMessageDeliveryStatus.stoppedRetrying)
          Text(
            l10n.agentMayStillReply(AgentIdentityScope.nameOf(context)),
            textAlign: textAlign,
            style: Theme.of(
              context,
            ).textTheme.labelSmall?.copyWith(color: bubbleForeground),
          ),
        if (delivery.recoveryState == HermesUnfinishedState.awaitingDecision &&
            onDiscard != null)
          ConstrainedBox(
            key: ValueKey('hermes-discard-${delivery.localMessageId}'),
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            child: TextButton(
              style: actionStyle,
              onPressed: () => onDiscard(delivery.localMessageId),
              child: Text(l10n.hermesDeliveryDiscardAction),
            ),
          ),
        if (delivery.canRetry && onRetry != null)
          ConstrainedBox(
            key: ValueKey('hermes-retry-${delivery.localMessageId}'),
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            child: TextButton(
              style: actionStyle,
              onPressed: () => onRetry(delivery.localMessageId),
              child: Text(l10n.retry),
            ),
          ),
        if (status == HermesMessageDeliveryStatus.notSent ||
            status == HermesMessageDeliveryStatus.stoppedRetrying)
          Semantics(
            container: true,
            button: true,
            label: l10n.reportProblem,
            onTap: () => showContactDeveloperSheet(
              context: context,
              initialReason: ContactReason.bug,
              initialAttachDiagnostics: true,
            ),
            excludeSemantics: true,
            child: TextButton(
              key: ValueKey('hermes-report-${delivery.localMessageId}'),
              style: actionStyle.copyWith(
                visualDensity: VisualDensity.standard,
              ),
              onPressed: () => showContactDeveloperSheet(
                context: context,
                initialReason: ContactReason.bug,
                initialAttachDiagnostics: true,
              ),
              child: Text(l10n.reportProblem),
            ),
          ),
        ..._decisionActions(context, l10n, actionStyle, needsReview),
      ],
    );
    return Semantics(
      container: true,
      child: canFocusReview
          ? FocusTraversalGroup(
              policy: WidgetOrderTraversalPolicy(),
              child: row,
            )
          : row,
    );
  }

  List<Widget> _explanation(
    BuildContext context,
    String label,
    String? detail,
    TextAlign textAlign,
    Color bubbleForeground,
  ) {
    final messageId = widget.delivery.localMessageId;
    final labelStyle = Theme.of(
      context,
    ).textTheme.labelMedium?.copyWith(color: bubbleForeground);
    return [
      Text(
        label,
        key: ValueKey('hermes-delivery-$messageId'),
        style: labelStyle,
      ),
      if (detail != null)
        Text(
          detail,
          textAlign: textAlign,
          key: ValueKey('hermes-delivery-detail-$messageId'),
          style: labelStyle,
        ),
    ];
  }

  Color _bubbleForeground(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final chroma = context.chroma;
    final background = colors.primaryContainer;
    return [
      colors.onPrimaryContainer,
      chroma.textPrimary,
      chroma.onAccent,
      chroma.accentInk,
    ].reduce(
      (best, candidate) =>
          AppChroma.contrastRatio(candidate, background) >
              AppChroma.contrastRatio(best, background)
          ? candidate
          : best,
    );
  }

  List<Widget> _decisionActions(
    BuildContext context,
    AppLocalizations l10n,
    ButtonStyle actionStyle,
    bool needsReview,
  ) {
    final delivery = widget.delivery;
    final onCancel = widget.onCancel;
    final onSendAgain = widget.onSendAgain;
    Widget decision(Widget button) =>
        needsReview && MediaQuery.textScalerOf(context).scale(1) >= 2
        ? Align(
            alignment: widget.placement == HermesDeliveryPlacement.transcript
                ? AlignmentDirectional.centerEnd
                : AlignmentDirectional.centerStart,
            child: button,
          )
        : button;

    return [
      if (delivery.canCancel && onCancel != null)
        decision(
          ConstrainedBox(
            key: ValueKey('hermes-cancel-${delivery.localMessageId}'),
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            child: TextButton(
              style: actionStyle,
              onPressed: () => onCancel(delivery.localMessageId),
              child: Text(
                needsReview ? l10n.hermesDeliveryDontSendAction : l10n.cancel,
              ),
            ),
          ),
        ),
      if (needsReview && onSendAgain != null)
        decision(
          ConstrainedBox(
            key: ValueKey('hermes-send-again-${delivery.localMessageId}'),
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            child: TextButton(
              style: actionStyle,
              onPressed: () => onSendAgain(delivery.localMessageId),
              child: Text(l10n.hermesSendAgainAction),
            ),
          ),
        ),
    ];
  }
}

class _ReviewExplanation extends StatefulWidget {
  const _ReviewExplanation({required this.focusNode, required this.child});

  final FocusNode focusNode;
  final Widget child;

  @override
  State<_ReviewExplanation> createState() => _ReviewExplanationState();
}

class _ReviewExplanationState extends State<_ReviewExplanation> {
  bool _showFocus = false;

  @override
  Widget build(BuildContext context) => FocusableActionDetector(
    focusNode: widget.focusNode,
    includeFocusSemantics: false,
    onShowFocusHighlight: (show) => setState(() => _showFocus = show),
    shortcuts: const {
      SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
      SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
      SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
    },
    actions: {ActivateIntent: DoNothingAction()},
    child: ListenableBuilder(
      listenable: widget.focusNode,
      child: widget.child,
      builder: (context, child) => MergeSemantics(
        child: Semantics(
          container: true,
          focusable: true,
          focused: widget.focusNode.hasFocus,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              child!,
              if (_showFocus)
                Positioned.fill(
                  key: const ValueKey('hermes-review-explanation-focus-border'),
                  top: -AppSpacing.xs,
                  bottom: -AppSpacing.xs,
                  left: -AppSpacing.xs,
                  right: -AppSpacing.xs,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        border: Border.all(
                          color: context.chroma.accentBorder,
                          width: 2,
                        ),
                        borderRadius: AppRadius.rS,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// The composer notice for the channel's oldest blocking review row.
class HermesReviewBanner extends StatelessWidget {
  const HermesReviewBanner({super.key, required this.count, this.onReview});

  final int count;
  final VoidCallback? onReview;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      container: true,
      liveRegion: true,
      child: Padding(
        padding: const EdgeInsets.only(bottom: AppSpacing.s),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final usesStackedReview =
                constraints.maxWidth < 400 &&
                MediaQuery.textScalerOf(context).scale(1) > 1.3;
            final message = Text(
              count == 1
                  ? l10n.hermesReviewBlockedMessage
                  : l10n.hermesReviewBlockedCount(count),
              key: const ValueKey('hermes-review-blocked-message'),
              style: Theme.of(context).textTheme.bodySmall,
            );
            final action = TextButton(
              key: const ValueKey('hermes-review-button'),
              style: TextButton.styleFrom(
                foregroundColor: context.chroma.accentInk,
                minimumSize: const Size(44, 44),
              ),
              onPressed: onReview,
              child: Text(l10n.hermesReviewAction),
            );
            if (usesStackedReview) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  message,
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: action,
                  ),
                ],
              );
            }
            return Row(
              children: [
                Expanded(child: message),
                action,
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Explains when the Hermes composer is unavailable and offers its action.
class HermesComposerAvailability extends StatelessWidget {
  const HermesComposerAvailability({
    super.key,
    required this.message,
    required this.actionLabel,
    required this.onAction,
    required this.actionBusy,
  });

  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;
  final bool actionBusy;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.s),
      child: Row(
        children: [
          Expanded(
            child: Text(
              message,
              key: const ValueKey('hermes-availability-message'),
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
            ),
          ),
          if ((actionLabel, onAction) case (final label?, final action?))
            TextButton(
              key: const ValueKey('hermes-availability-action'),
              style: TextButton.styleFrom(
                foregroundColor: context.chroma.accentInk,
                minimumSize: const Size(44, 44),
              ),
              onPressed: actionBusy ? null : action,
              child: Text(label),
            ),
        ],
      ),
    );
  }
}
