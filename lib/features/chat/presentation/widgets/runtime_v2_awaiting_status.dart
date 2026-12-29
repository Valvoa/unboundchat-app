// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../agent/data/providers/agent_child_permission_provider.dart';
import '../../../agent/data/providers/agent_run_state_provider.dart';
import '../../../agent/presentation/widgets/agent_run_timeline.dart';
import '../../../agent/presentation/widgets/run_timeline/agent_question_row.dart';
import '../../../agent/presentation/widgets/runtime_v2/runtime_activity_section.dart';
import '../../../agent/presentation/widgets/runtime_v2/runtime_turn_phase.dart';
import '../controllers/chat_scroll_controller.dart';
import 'chat_agent_run_card.dart';

/// Key of the tappable "waiting for you" line at the bottom of a v2 turn.
const runtimeAwaitingStatusKey = 'runtime-v2-awaiting-status';

/// What the bottom of a live v2 turn says while its run waits on the user,
/// or null while the run works.
///
/// Reads the same run timeline and delegated-children state the run card
/// uses for its approval rows and "Needs you" header, so the line and the
/// card change together. Approval state belongs to that persisted timeline.
String? watchRuntimeAwaitingLabel(
  WidgetRef ref,
  AppLocalizations l10n,
  String runSyncId,
) {
  final state = ref.watch(agentRunTimelineProvider(runSyncId)).value;
  if (state == null ||
      !isRuntimeV2Timeline(state) ||
      !RuntimeTurnStatus.fromTimeline(state).isActive) {
    return null;
  }
  final children =
      ref.watch(agentChildPermissionProvider(state.syncId)).value ??
      const <AgentRunTimelineState>[];
  final status = RuntimeTurnStatus.fromTimeline(
    state,
    waitingForChild: children.isNotEmpty,
  );
  if (status.phase != RuntimeTurnPhase.waitingForUser) return null;
  final kind =
      status.waitKind ??
      (children.isEmpty
          ? null
          : RuntimeTurnStatus.fromTimeline(children.first).waitKind);
  return runtimeUserWaitLabel(l10n, kind);
}

/// Reveals the first pending decision of [runSyncId] (approval,
/// question, draft or browser step) into view.
///
/// The decision lives in the run card of the same message row as [context],
/// above the status line, so the search never leaves that row's scrollable.
/// For a reader who scrolled away from a new decision, this explicit tap is
/// the way back to it.
void revealRuntimePendingDecision(BuildContext context, String runSyncId) {
  final card = _runCardNear(context, runSyncId);
  if (card == null) return;
  final target = _firstElement(card, _isPendingDecision) ?? card;
  final scroll = ChatScrollScope.maybeOf(context);
  if (scroll != null) {
    unawaited(scroll.revealDecision(target));
    return;
  }
  unawaited(revealChatDecision(target));
}

Element? _runCardNear(BuildContext context, String runSyncId) {
  bool isCard(Element element) {
    final widget = element.widget;
    return widget is ChatAgentRunCard && widget.runSyncId == runSyncId;
  }

  Element? card;
  var searched = context as Element;
  context.visitAncestorElements((ancestor) {
    if (ancestor.widget is Scrollable) return false;
    ancestor.visitChildElements((child) {
      if (card != null || identical(child, searched)) return;
      card = _firstElement(child, isCard);
    });
    searched = ancestor;
    return card == null;
  });
  return card;
}

Element? _firstElement(Element root, bool Function(Element) test) {
  if (test(root)) return root;
  Element? found;
  root.visitChildElements((child) => found ??= _firstElement(child, test));
  return found;
}

bool _isPendingDecision(Element element) {
  final widget = element.widget;
  if (widget is! AgentPermissionRequestRow &&
      widget is! AgentQuestionRow &&
      widget is! AgentExternalActionDraftRow &&
      widget is! AgentBrowserRecoveryCard) {
    return false;
  }
  // A question row without a saved question draws nothing.
  final box = element.renderObject;
  return box is RenderBox && box.hasSize && !box.size.isEmpty;
}

/// The bottom line of a live v2 turn that waits on the user. It replaces
/// "Thinking…" and leads back to the pending card when that card is
/// scrolled out of view.
///
/// The caller owns the button semantics and tap. The decision card owns
/// the live announcement.
class RuntimeAwaitingStatus extends StatelessWidget {
  /// Creates the line.
  const RuntimeAwaitingStatus({
    super.key,
    required this.label,
    required this.onTap,
  });

  /// "Waiting for your confirmation" or, for a question, its direction twin.
  final String label;

  /// Brings the pending card into view.
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return InkWell(
      key: const ValueKey(runtimeAwaitingStatusKey),
      onTap: onTap,
      excludeFromSemantics: true,
      borderRadius: AppRadius.rS,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 44),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(AppIcons.hourglass, size: 14, color: chroma.warning),
            const SizedBox(width: AppSpacing.s),
            Flexible(
              child: Text(
                label,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: chroma.textPrimary,
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.xs),
            Icon(AppIcons.arrowUp, size: 14, color: chroma.accentInk),
          ],
        ),
      ),
    );
  }
}
