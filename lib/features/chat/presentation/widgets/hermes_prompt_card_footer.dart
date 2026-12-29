// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/widgets/permission_request_card.dart';
import '../../../hermes/hermes_interactive_messenger.dart';
import '../../../hermes/hermes_prompt.dart';

/// Presentation of the prompt outcome, including closed drafts.
class HermesPromptCardFooter {
  const HermesPromptCardFooter({
    required this.prompt,
    required this.agentName,
    required this.canSubmit,
    required this.denied,
    required this.nativeClosed,
    required this.lateDraftSent,
    required this.lateDraftFailed,
    required this.hasLateDraft,
    required this.followUpSending,
    required this.followUpFailed,
    required this.followUpSent,
    required this.answerMayBePending,
    required this.answerNotStarted,
    required this.submitting,
    required this.localResult,
  });

  final HermesPrompt prompt;
  final String agentName;
  final bool canSubmit;
  final bool denied;
  final bool nativeClosed;
  final bool lateDraftSent;
  final bool lateDraftFailed;
  final bool hasLateDraft;
  final bool followUpSending;
  final bool followUpFailed;
  final bool followUpSent;
  final bool answerMayBePending;
  final bool answerNotStarted;
  final bool submitting;
  final HermesPromptAnswerActionResult? localResult;

  /// Whether an approval is still awaiting a transport result.
  bool get approvalSending =>
      prompt.kind == HermesPromptKind.approval &&
      answerMayBePending &&
      !(prompt.pendingAnswer?.restoreQuarantined ?? false) &&
      (submitting ||
          (prompt.pendingAnswer?.state == HermesPromptPendingState.sending &&
              !(localResult?.reason == 'readiness_gave_up' ||
                  localResult?.reason == 'acknowledgement_gave_up')));

  String? _stateLabel(BuildContext context, AppLocalizations l10n) {
    // Gateway terminal evidence wins even when a local callback returns later.
    if (denied) return l10n.agentPermissionDeniedStatus;
    if (nativeClosed) {
      if (lateDraftSent) return l10n.hermesPromptSentAsNewMessage;
      if (lateDraftFailed && hasLateDraft) {
        return l10n.hermesPromptSendAsNewMessageFailed;
      }
      final name = agentName;
      return hasLateDraft
          ? l10n.hermesPromptNoLongerWaiting(name)
          : l10n.hermesPromptNoLongerWaitingReply(name);
    }
    if (prompt.state == HermesPromptState.responseWindowClosed ||
        prompt.state == HermesPromptState.outdated) {
      return l10n.hermesPromptRequestUnavailable;
    }
    if (prompt.state == HermesPromptState.acknowledged) {
      return l10n.hermesPromptAnswerReceived;
    }
    if (prompt.kind == HermesPromptKind.clarify && prompt.multiSelect == null) {
      if (followUpSending) return l10n.sending;
      if (followUpFailed) return l10n.hermesPromptSendAsNewMessageFailed;
      if (followUpSent) {
        return l10n.hermesPromptRelaySentUnconfirmed(agentName);
      }
    }
    if (prompt.multiSelect != null) {
      if (prompt.state == HermesPromptState.outcomeUnknown ||
          prompt.state == HermesPromptState.submitted) {
        return l10n.hermesPromptResponseNotConfirmed;
      }
    }
    if (localResult?.reason == 'readiness_gave_up' && answerMayBePending) {
      return l10n.hermesPromptResponseFailed;
    }
    final result = localResult;
    if (result != null && !answerNotStarted) {
      return switch (result.state) {
        HermesPromptAnswerActionState.notAttempted ||
        HermesPromptAnswerActionState.preparationNotStarted =>
          l10n.agentProblemUnavailable(agentName),
        HermesPromptAnswerActionState.submitted =>
          prompt.multiSelect == null
              ? prompt.kind == HermesPromptKind.approval
                    ? l10n.hermesApprovalResponseSubmitted
                    : l10n.hermesPromptRelaySentUnconfirmed(agentName)
              : l10n.hermesPromptResponseNotConfirmed,
        HermesPromptAnswerActionState.submitUnknown =>
          l10n.hermesPromptResponseNotConfirmed,
        HermesPromptAnswerActionState.failed => l10n.hermesPromptResponseFailed,
        HermesPromptAnswerActionState.unavailable =>
          l10n.hermesPromptRequestUnavailable,
      };
    }
    final pending = prompt.pendingAnswer;
    if (pending != null) {
      if (pending.restoreQuarantined) {
        return l10n.hermesPromptRestoredQuarantined;
      }
      return switch (pending.state) {
        HermesPromptPendingState.sending => l10n.loading,
        HermesPromptPendingState.submitUnknown =>
          l10n.hermesPromptResponseNotConfirmed,
        HermesPromptPendingState.failed => l10n.hermesPromptResponseFailed,
      };
    }
    if (submitting && answerMayBePending) {
      return prompt.kind == HermesPromptKind.clarify ? l10n.loading : null;
    }
    if (prompt.kind == HermesPromptKind.clarify &&
        prompt.state == HermesPromptState.submitted) {
      return prompt.multiSelect == null
          ? l10n.hermesPromptRelaySentUnconfirmed(agentName)
          : l10n.hermesPromptResponseNotConfirmed;
    }
    if (prompt.selectedOptionId != null) {
      return l10n.hermesPromptAnswerReceived;
    }
    return switch (prompt.state) {
      HermesPromptState.submitted =>
        prompt.kind == HermesPromptKind.approval
            ? l10n.hermesPromptAnswerReceived
            : prompt.multiSelect == null
            ? l10n.hermesPromptRelaySentUnconfirmed(agentName)
            : l10n.hermesPromptResponseNotConfirmed,
      HermesPromptState.acknowledged => l10n.hermesPromptAnswerReceived,
      HermesPromptState.outcomeUnknown => l10n.hermesPromptResponseNotConfirmed,
      HermesPromptState.responseWindowClosed ||
      HermesPromptState.outdated => l10n.hermesPromptRequestUnavailable,
      HermesPromptState.open =>
        prompt.ownerEvidence == HermesPromptOwnerEvidence.matching &&
                (answerNotStarted || canSubmit)
            ? (answerNotStarted
                  ? l10n.agentProblemUnavailable(agentName)
                  : null)
            : l10n.hermesPromptRequestUnavailable,
    };
  }

  /// Keeps an absent footer absent from the card shell.
  Widget? buildFooter(BuildContext context) {
    final stateLabel = _stateLabel(context, AppLocalizations.of(context)!);
    return stateLabel == null
        ? null
        : Semantics(
            liveRegion: true,
            child: Text(
              stateLabel,
              key: const ValueKey('hermes-prompt-state'),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          );
  }
}

/// Explicit ordinary-message action for an unsent closed-question draft.
class HermesPromptLateDraftAction extends StatelessWidget {
  const HermesPromptLateDraftAction({
    super.key,
    required this.busy,
    required this.onPressed,
  });
  final bool busy;
  final VoidCallback onPressed;
  @override
  Widget build(BuildContext context) => PermissionRequestAction(
    label: AppLocalizations.of(context)!.hermesPromptSendAsNewMessage,
    icon: AppIcons.send,
    style: PermissionRequestActionStyle.neutral,
    key: const ValueKey('hermes-prompt-send-as-new-message'),
    busy: busy,
    onPressed: busy ? null : onPressed,
  ).build(context);
}

/// The native multi-select submit action.
class HermesPromptMultiSendAction extends StatelessWidget {
  const HermesPromptMultiSendAction({
    super.key,
    required this.enabled,
    required this.onPressed,
  });

  final bool enabled;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: const BoxConstraints(minHeight: 44),
    child: FilledButton(
      key: const ValueKey('hermes-prompt-multi-send'),
      style: FilledButton.styleFrom(
        minimumSize: const Size(44, 44),
        // M3 gives a bare FilledButton a stadium shape, which is
        // why Send read as a pill next to every rectangular button
        // around it. The app has no filledButtonTheme, so the card
        // adopts the same shape token every other button uses.
        shape: RoundedRectangleBorder(
          borderRadius: PlatformUI.buttonBorderRadius,
        ),
        foregroundColor: context.chroma.onAccent,
        backgroundColor: context.chroma.accent,
      ),
      onPressed: enabled ? onPressed : null,
      child: Text(
        AppLocalizations.of(context)!.hermesPromptSendSelection,
        textAlign: TextAlign.center,
      ),
    ),
  );
}
