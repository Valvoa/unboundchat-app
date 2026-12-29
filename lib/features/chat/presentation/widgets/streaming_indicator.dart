// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/spacing.dart';
import '../../../../core/utils/utf16_sanitizer.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../shared/widgets/open_rail/wait_indicator.dart';

import 'streaming/streaming_tail.dart';
import 'thinking_section.dart';
import 'message_bubble.dart' show AssistantSenderRow;

/// In-flight streaming bubble rendered while a response is being received.
///
/// Shows three layered indicators:
/// - The model name above the content (matches assistant message style).
/// - A [ThinkingSection] when reasoning content is streaming in.
/// - The content text with a trailing [StreamingCursor]; when empty,
///   a [PulseHalo] + status text ("Thinking…" / "Generating…" / a tool
///   preprocessing label) takes its place.
///
/// Streaming UI fields stay constructor props on purpose. The widget is
/// presentational; `chat_message_list`'s `_StreamingBubbleHost` is the
/// `ConsumerWidget` that watches a narrow selector off
/// `chatStreamingControllerProvider` and feeds these four values in.
/// Keeping the `ref.watch` in the host confines rebuilds to changes in
/// those four fields and lets tests render the bubble without a
/// provider container.
class StreamingIndicator extends StatelessWidget {
  const StreamingIndicator({
    super.key,
    required this.streamingContent,
    required this.streamingThinkingContent,
    this.thinkingStartedAt,
    this.streamingModelId,
    this.preprocessingLabel,
    this.waitLabel,
    this.thinkingEndedAt,
    this.waitIndicatorKey,
  });

  final String streamingContent;
  final String streamingThinkingContent;
  final DateTime? thinkingStartedAt;
  final String? streamingModelId;
  final String? preprocessingLabel;
  final String? waitLabel;
  final DateTime? thinkingEndedAt;
  final Key? waitIndicatorKey;

  @override
  Widget build(BuildContext context) {
    final displayContent = Utf16Sanitizer.prepareForTextLayout(
      streamingContent,
    );
    final displayThinkingContent = Utf16Sanitizer.prepareForTextLayout(
      streamingThinkingContent,
    );

    return Align(
      alignment: AlignmentDirectional.topStart,
      child: Container(
        width: double.infinity,
        margin: const EdgeInsetsDirectional.only(
          end: AppSpacing.s,
          top: AppSpacing.xs,
          bottom: AppSpacing.xs,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (streamingModelId != null)
              AssistantSenderRow(modelId: streamingModelId),
            if (streamingThinkingContent.isNotEmpty)
              ThinkingSection(
                thinkingContent: displayThinkingContent,
                initiallyExpanded: true,
                isStreaming: thinkingEndedAt == null,
                startedAt: thinkingStartedAt,
                duration: thinkingStartedAt != null && thinkingEndedAt != null
                    ? thinkingEndedAt!.difference(thinkingStartedAt!)
                    : null,
              ),
            displayContent.isEmpty
                ? PixelHopIndicator(
                    key: waitIndicatorKey,
                    label:
                        preprocessingLabel ??
                        waitLabel ??
                        AppLocalizations.of(context)!.thinking,
                  )
                : Padding(
                    // SelectableText in the persisted bubble reserves a small
                    // caret edge in RTL; keep the streamed glyphs on that edge.
                    padding: EdgeInsetsDirectional.only(
                      top: 4,
                      start: Directionality.of(context) == TextDirection.rtl
                          ? 3
                          : 0,
                    ),
                    child: StreamingTail(content: displayContent),
                  ),
          ],
        ),
      ),
    );
  }
}

/// Human-readable model label derived from an OpenRouter model id.
///
/// Strips provider prefix (`anthropic/`), variant suffix (`:free`,
/// `:nitro`), and known suffixes like `-exp`, `-latest`. Capitalises
/// each remaining word. Exported so any other surface that displays a
/// streaming model name can reuse the formatter.
String formatStreamingModelName(String modelId) {
  String name = modelId;
  if (modelId.contains('/')) {
    name = modelId.split('/').last;
  }
  if (name.contains(':')) {
    name = name.split(':').first;
  }
  name = name
      .replaceAll('-exp', '')
      .replaceAll('-preview', ' Preview')
      .replaceAll('-latest', '');
  return name
      .split('-')
      .map(
        (part) => part.isNotEmpty
            ? '${part[0].toUpperCase()}${part.substring(1)}'
            : '',
      )
      .join(' ')
      .trim();
}
