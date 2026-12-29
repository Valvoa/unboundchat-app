// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../services/logging/log_fields.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/app_logger.dart';
import 'ui_aware_markdown.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/utils/utf16_sanitizer.dart';
import '../../../agent/data/providers/agent_runtime_provider.dart';
import '../../../agent/presentation/widgets/runtime_v2/runtime_activity_section.dart';
import '_pulse_halo.dart';
import 'bubbles/generated_workspace_image.dart';
import 'lightweight_markdown.dart';
import 'message_link_opener.dart';
import 'runtime_v2_awaiting_status.dart';
import 'thinking_section.dart';

/// The live answer of a v2 turn, rendered in place of the assistant row while
/// that row is still streaming.
///
/// The text comes from the facade's turn state (fed by its `TurnEvent`
/// stream), not from the database: the row only receives the final answer
/// when the turn ends, and then renders as an ordinary reply. Tool activity
/// belongs to the run card above, so this shows only reasoning and answer,
/// plus a "waiting for you" line while the run is parked on a decision.
class RuntimeV2StreamingAnswer extends ConsumerWidget {
  /// Creates the live answer for the chat [conversationId].
  const RuntimeV2StreamingAnswer({
    super.key,
    required this.conversationId,
    required this.runSyncId,
  });

  /// The chat whose turn state is shown.
  final int conversationId;

  /// The run the row belongs to; a different live run shows nothing here.
  final String? runSyncId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final snapshot = ref.watch(runtimeTurnStateProvider(conversationId));
    if (snapshot.hasError) {
      final error = snapshot.error!;
      AppLogger.instance.event(
        LogEvents.chatStreamingAnswerLoadFailed,
        fields: asyncReadFailureFields(error),
        error: error,
        stackTrace: snapshot.stackTrace,
      );
      return const SizedBox.shrink();
    }
    final turn = snapshot.value;
    final turnRun = turn?.runSyncId;
    if (snapshot.isLoading ||
        turn == null ||
        !turn.active ||
        runSyncId == null ||
        turnRun != runSyncId) {
      // Refreshes retain the previous snapshot, and bootstrap tags a new row
      // before linking its run. Neither can safely supply this row's text.
      // A row left streaming by a crash has no live turn; the run card
      // explains what happened, so nothing is drawn here.
      return const SizedBox.shrink();
    }
    final l10n = AppLocalizations.of(context)!;
    final runId = turn.runId;
    final rowsReady =
        runId == null ||
        ref
            .watch(
              sessionRunMessagesProvider((
                conversationId: conversationId,
                runId: runId,
              )),
            )
            .hasValue;
    // Visual blocks are JSON; layout soft breaks would corrupt a long line.
    // Only the Markdown segments are prepared for layout, below.
    final answer = Utf16Sanitizer.repair(
      runId == null
          ? turn.streamingText ?? ''
          : !rowsReady
          ? ''
          : ref.watch(
                  runtimeStreamingAnswerProvider((
                    conversationId: conversationId,
                    runId: runId,
                  )),
                ) ??
                '',
    );
    final reasoning = Utf16Sanitizer.prepareForTextLayout(
      turn.reasoningText ?? '',
    );
    final statusRunSyncId = runSyncId ?? turnRun;
    // A run parked on an approval is not thinking; the line says so and
    // leads back to the card, which may be scrolled out of view.
    final awaiting = statusRunSyncId == null
        ? null
        : watchRuntimeAwaitingLabel(ref, l10n, statusRunSyncId);
    void revealDecision() =>
        revealRuntimePendingDecision(context, statusRunSyncId!);
    final hasAnswer = answer.trim().isNotEmpty;
    return Column(
      key: const ValueKey('runtime-v2-streaming-answer'),
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (reasoning.isNotEmpty)
          ThinkingSection(
            thinkingContent: reasoning,
            initiallyExpanded: true,
            isStreaming: true,
          ),
        if (hasAnswer)
          UiAwareMarkdown(
            text: answer,
            isStreaming: true,
            markdownBuilder: (text) => LightweightMarkdown(
              content: linkWorkspaceFileReferences(
                Utf16Sanitizer.prepareForTextLayout(text),
              ),
              onLinkTap: (url, _) => openConversationMessageLink(
                url,
                context: context,
                ref: ref,
                conversationId: conversationId,
              ),
              style: AppTypography.chatBody.copyWith(
                color: context.chroma.textPrimary,
              ),
            ),
          ),
        if (!hasAnswer || awaiting != null)
          Padding(
            padding: const EdgeInsets.only(left: AppSpacing.s),
            // The decision card announces its wait. This shortcut stays a
            // separate button without repeating that announcement.
            child: Semantics(
              container: awaiting != null,
              liveRegion: awaiting == null,
              button: awaiting == null ? null : true,
              onTap: awaiting == null ? null : revealDecision,
              child: awaiting != null
                  ? RuntimeAwaitingStatus(
                      label: awaiting,
                      onTap: revealDecision,
                    )
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        PulseHalo(active: true, color: context.chroma.accent),
                        const SizedBox(width: AppSpacing.s),
                        Flexible(
                          child: Text(
                            l10n.thinking,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              color: context.chroma.textTertiary,
                              fontStyle: FontStyle.italic,
                            ),
                          ),
                        ),
                      ],
                    ),
            ),
          ),
      ],
    );
  }
}
