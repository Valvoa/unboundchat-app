// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../api/openrouter/openrouter_client.dart';

/// Hermes' rough four characters per token, with per-message wire overhead.
class TokenEstimator {
  const TokenEstimator({this.charsPerToken = 4});
  final int charsPerToken;

  int message(SessionMessage row) {
    final chars =
        row.text.length +
        row.toolCalls.fold<int>(
          0,
          (sum, call) =>
              sum + call.name.length + call.argumentsJson.length + 16,
        ) +
        row.content.whereType<SessionImagePart>().length * 1000 +
        (row.providerReplay == null ? 0 : row.providerReplay.toString().length);
    return (chars / charsPerToken).ceil() + 4;
  }

  int messages(Iterable<SessionMessage> rows) =>
      rows.fold(0, (sum, row) => sum + message(row));

  /// Estimates the actual serialized request, including tools and images.
  int request(List<ChatMessage> rows, List<Map<String, Object?>> tools) {
    final chars =
        rows.fold<int>(
          0,
          (sum, row) =>
              sum +
              row.content.length +
              (row.toolCalls == null ? 0 : jsonEncode(row.toolCalls).length) +
              (row.providerReplay == null
                  ? 0
                  : jsonEncode(row.providerReplay).length) +
              row.images.length * 1000,
        ) +
        jsonEncode(tools).length;
    return (chars / charsPerToken).ceil() + rows.length * 4;
  }

  int anchored({
    required int providerTokens,
    required List<SessionMessage> active,
    required int? lastModelSeq,
  }) {
    if (lastModelSeq == null) return messages(active);
    return providerTokens +
        messages(active.where((row) => row.seq > lastModelSeq));
  }
}
