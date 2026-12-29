// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../features/models/data/repositories/model_repository.dart';
import '../api/openrouter_service.dart';

/// Fraction of the context window available to the prepared input.
const chatContextBudgetRatio = 0.75;

/// Finite fallback when the catalog has no context window.
const chatContextDefaultLength = 128000;

/// Generic image allowance for callers without model metadata.
const chatContextImageTokens = 512;

/// Reserves headroom for completion and provider accounting differences.
int chatContextTokenBudget(UnifiedModel model) =>
    ((model.contextLength ?? chatContextDefaultLength) * chatContextBudgetRatio)
        .floor();

/// Bounds encoded attachment transport independently of context capacity.
/// Mirrors the history builder's 100 MiB decoded attachment ceiling, allowing
/// base64 expansion but never unlimited payloads from direct callers.
const chatContextMaxEncodedAttachmentBytes = ((100 * 1024 * 1024 + 2) ~/ 3) * 4;

/// Admission estimates, not billing usage. Providers resize or tile images;
/// compressed file size has no meaningful relationship to visual tokens.
/// Reserve several thousand tokens for known image families and a larger
/// allowance for unknown/self-hosted models. Actual usage remains authoritative.
int _imageTokens(UnifiedModel? model) {
  if (model == null) return chatContextImageTokens;
  final id = model.id.toLowerCase();
  return switch (model.provider) {
    ApiProviderType.google => 8192,
    ApiProviderType.openAi || ApiProviderType.chatGpt => 4096,
    ApiProviderType.selfHosted => 16384,
    ApiProviderType.openRouter =>
      id.startsWith('google/gemini')
          ? 8192
          : id.startsWith('anthropic/claude') ||
                id.startsWith('openai/gpt-4') ||
                id.startsWith('openai/gpt-5')
          ? 4096
          : 16384,
  };
}

/// Estimates model context independently of the encoded transport size.
/// File and audio estimates retain their existing conservative treatment.
int chatContextEstimateTokens(ChatMessage message, {UnifiedModel? model}) {
  final toolCalls = message.toolCalls;
  return (message.content.length / 4).ceil() +
      message.images.length * _imageTokens(model) +
      message.audioFiles.fold<int>(
        0,
        (total, audio) => total + (audio.base64Data.length / 4).ceil(),
      ) +
      (toolCalls != null && toolCalls.isNotEmpty
          ? (jsonEncode(toolCalls).length / 4).ceil()
          : 0) +
      message.files.fold<int>(
        0,
        (total, file) => total + (file.base64Data.length / 4).ceil(),
      );
}

/// The retained request messages and the amount removed from its estimate.
final class ChatContextBudgetOutcome {
  /// Keeps original message instances in their original order.
  const ChatContextBudgetOutcome({
    required this.messages,
    required this.droppedMessages,
    required this.estimatedTokensFreed,
    required this.fits,
  });

  /// The original list when no messages were dropped.
  final List<ChatMessage> messages;

  /// Number of removed messages, including any leading orphans.
  final int droppedMessages;

  /// Estimated tokens belonging to the removed messages.
  final int estimatedTokensFreed;

  /// Whether the retained request, including tools, fits the budget.
  final bool fits;
}

/// Drops oldest whole user turns until the estimate fits [budgetTokens].
///
/// A turn includes its user message and everything up to the next user message,
/// so tool calls and their results stay together. System messages and the last
/// turn survive; callers must refuse dispatch when [ChatContextBudgetOutcome.fits]
/// is false. Empty input stays empty; input without user turns is left unchanged.
///
/// Include the actual system message in [messages] and pass the request's tool
/// schemas as [tools]. The builder runs this after reading attachments, so this
/// bounds request size, not peak heap.
ChatContextBudgetOutcome applyChatContextTokenBudget(
  List<ChatMessage> messages, {
  required int budgetTokens,
  List<Map<String, dynamic>>? tools,
  UnifiedModel? model,
}) {
  final costs = messages
      .map((message) => chatContextEstimateTokens(message, model: model))
      .toList();
  final byteCosts = messages
      .map(
        (message) =>
            message.images.fold<int>(
              0,
              (sum, image) => sum + image.base64Data.length,
            ) +
            message.audioFiles.fold<int>(
              0,
              (sum, audio) => sum + audio.base64Data.length,
            ) +
            message.files.fold<int>(
              0,
              (sum, file) => sum + file.base64Data.length,
            ),
      )
      .toList();
  var remainingBytes = byteCosts.fold<int>(0, (sum, bytes) => sum + bytes);
  var remainingTokens =
      costs.fold<int>(0, (total, cost) => total + cost) +
      (tools == null || tools.isEmpty
          ? 0
          : (jsonEncode(tools).length / 4).ceil());
  final turnStarts = <int>[
    for (var i = 0; i < messages.length; i++)
      if (messages[i].role == 'user') i,
  ];
  final removed = List<bool>.filled(messages.length, false);
  var droppedMessages = 0;
  var estimatedTokensFreed = 0;

  void drop(int index) {
    removed[index] = true;
    droppedMessages++;
    estimatedTokensFreed += costs[index];
    remainingTokens -= costs[index];
    remainingBytes -= byteCosts[index];
  }

  for (
    var turn = 0;
    turn + 1 < turnStarts.length &&
        (remainingTokens > budgetTokens ||
            remainingBytes > chatContextMaxEncodedAttachmentBytes);
    turn++
  ) {
    for (var i = turnStarts[turn]; i < turnStarts[turn + 1]; i++) {
      if (messages[i].role != 'system') drop(i);
    }
  }

  if (droppedMessages > 0) {
    // Match count trimming's orphan safety net, looking past protected systems.
    final leading = <int>[
      for (var i = 0; i < messages.length; i++)
        if (!removed[i] && messages[i].role != 'system') i,
    ];
    var first = 0;
    while (first < leading.length && messages[leading[first]].role == 'tool') {
      drop(leading[first++]);
    }
    if (first < leading.length) {
      final message = messages[leading[first]];
      if (message.role == 'assistant' &&
          message.toolCalls != null &&
          (first + 1 == leading.length ||
              messages[leading[first + 1]].role != 'tool')) {
        drop(leading[first]);
      }
    }
  }

  return ChatContextBudgetOutcome(
    messages: droppedMessages == 0
        ? messages
        : [
            for (var i = 0; i < messages.length; i++)
              if (!removed[i]) messages[i],
          ],
    droppedMessages: droppedMessages,
    estimatedTokensFreed: estimatedTokensFreed,
    fits:
        remainingTokens <= budgetTokens &&
        remainingBytes <= chatContextMaxEncodedAttachmentBytes,
  );
}
