// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../agent/data/providers/agent_chat_settings_provider.dart';
import '../../../agent/domain/agent_chat_settings.dart';
import '../../../../l10n/app_localizations.dart';
import '../../domain/ui_blocks/ui_block_invalid.dart';
import '../../domain/ui_blocks/ui_blocks_plain_text.dart';

import '../../../../core/config/spacing.dart';
import '../../domain/ui_blocks/ui_message_segments.dart';
import '../../domain/ui_blocks/ui_block_state.dart';
import 'ui_blocks/ui_block_view.dart';
import 'ui_blocks/ui_block_skeleton.dart';

/// Shares fence parsing and stable block state across saved and live answers.
class UiAwareMarkdown extends ConsumerStatefulWidget {
  const UiAwareMarkdown({
    super.key,
    required this.text,
    required this.markdownBuilder,
    this.selectionOwnedByAncestor = false,
    this.onUiBlockSend,
    this.messageId,
    this.isStreaming = false,
  });
  final int? messageId;
  final String text;
  final bool isStreaming;
  final Widget Function(String markdown) markdownBuilder;

  /// Hermes supplies a message/history region; local cards own live regions.
  final bool selectionOwnedByAncestor;
  final Future<bool> Function(String text)? onUiBlockSend;

  @override
  ConsumerState<UiAwareMarkdown> createState() => _UiAwareMarkdownState();
}

class _UiAwareMarkdownState extends ConsumerState<UiAwareMarkdown> {
  (String, bool)? _input;
  (String, bool, VisualsLevel)? _loggedPolicy;
  List<UiMessageSegment> _segments = const [];
  // Keep indentation on nonblank lines (including ordinary code blocks).
  static final _blankEdges = RegExp(r'^(?:[^\S\n]*\n)+|(?:\n[^\S\n]*)+$');

  @override
  Widget build(BuildContext context) {
    if (_input != (widget.text, widget.isStreaming)) {
      _input = (widget.text, widget.isStreaming);
      _segments = splitUiSegments(widget.text, isStreaming: widget.isStreaming);
      if (_segments.any((segment) => segment is UiIncompleteBlockSegment)) {
        AppLogger.instance.event(
          LogEvents.chatBlockValidationDegraded,
          fields: {
            if (widget.messageId != null)
              'messageId': LogValue.number(widget.messageId!),
            'reason': LogValue.token('incomplete_fence'),
            'isStreaming': LogValue.flag(widget.isStreaming),
            'errorCode': LogValue.errorCode(AppErrorCode.chatPreviewInvalid),
            'errorRuntimeType': LogValue.errorType(const FormatException()),
          },
        );
      }
    }
    final policy = ref.watch(
      agentChatSettingsProvider.select((settings) => settings.visualsLevel),
    );
    // Fewer has an explicit one-card contract. Other modes keep the existing
    // renderer; their prompt guidance does not disable authored visuals.
    final limit = policy == VisualsLevel.less ? 1 : null;
    final count = _segments
        .where(
          (segment) =>
              segment is UiBlockSegment ||
              segment is UiPendingBlockSegment ||
              segment is UiIncompleteBlockSegment,
        )
        .length;
    if (_loggedPolicy != (widget.text, widget.isStreaming, policy)) {
      _loggedPolicy = (widget.text, widget.isStreaming, policy);
      AppLogger.instance.event(
        limit != null && count > limit
            ? LogEvents.chatVisualPolicyDegraded
            : LogEvents.chatVisualPolicyObserved,
        fields: {
          'policy': LogValue.name(policy),
          'isStreaming': LogValue.flag(widget.isStreaming),
          'blockCount': LogValue.count(count),
          'renderedCount': LogValue.count(
            limit == null ? count : count.clamp(0, limit),
          ),
          if (limit != null) 'limit': LogValue.count(limit),
          if (limit != null && count > limit) ...{
            'errorCode': LogValue.errorCode(AppErrorCode.chatPreviewInvalid),
            'errorRuntimeType': LogValue.errorType(StateError('visual_limit')),
          },
        },
      );
    }
    if (_segments.length == 1 && _segments.single is UiMarkdownSegment) {
      return widget.markdownBuilder(widget.text);
    }
    final children = <Widget>[];
    var blockIndex = 0;
    for (final segment in _segments) {
      final Widget child;
      switch (segment) {
        case UiMarkdownSegment(:final markdown):
          if (markdown.trim().isEmpty) continue;
          child = widget.markdownBuilder(markdown.replaceAll(_blankEdges, ''));
        case UiBlockSegment(:final block, :final source, :final fenceLanguage):
          final index = blockIndex++;
          if (limit != null && index >= limit && block is! UiBlockInvalid) {
            final l10n = AppLocalizations.of(context)!;
            // Reuse Copy's complete text projection; never drop the answer.
            child = widget.markdownBuilder(
              uiBlocksToPlainText(
                '```$fenceLanguage\n$source\n```',
                prosLabel: l10n.uiBlockPros,
                consLabel: l10n.uiBlockCons,
              ),
            );
            break;
          }
          final stateKey = UiBlockState.key(index, source);
          final view = UiBlockView(
            key: ValueKey('${widget.messageId}:$stateKey'),
            messageId: widget.messageId,
            stateKey: stateKey,
            block: block,
            sourceLanguage: fenceLanguage,
            onSend: widget.onUiBlockSend,
          );
          // Retire selection with its source, just as the block's draft state
          // retires. A streaming replacement must not keep old selection handles.
          child = widget.selectionOwnedByAncestor
              ? view
              : SelectionArea(key: view.key, child: view);
        case UiPendingBlockSegment():
          if (limit != null && blockIndex >= limit) continue;
          child = UiBlockSkeleton(key: ValueKey('ui-block-${blockIndex++}'));
        case UiIncompleteBlockSegment(:final source):
          blockIndex++;
          child = widget.markdownBuilder(source);
      }
      if (children.isNotEmpty) {
        children.add(const SizedBox(height: AppSpacing.m));
      }
      children.add(child);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }
}
