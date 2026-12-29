// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart' show compute;

import '../domain/hermes_preview_body.dart';
import '../domain/math_preview_text.dart';

/// Latest preview only, bounded to avoid retaining transcripts through search.
/// Content is part of the key: streaming writers need not advance updatedAt.
typedef PreviewInput = ({int id, int? messageId, String raw});
typedef PreviewResult = ({String? text, Object? error});

/// Schedules a batch; widget fixtures can keep it within their fake-time zone.
typedef PreviewRunner =
    Future<List<PreviewResult>> Function(List<PreviewInput>);

/// Shared pure renderer for the worker and deterministic widget fixtures.
List<PreviewResult> renderConversationListPreviews(List<PreviewInput> inputs) =>
    [for (final input in inputs) _renderPreview(input.raw)];

PreviewResult _renderPreview(String raw) {
  Object? failure;
  final text = chatPreviewText(raw, reportFailure: (error) => failure = error);
  return (text: text, error: failure);
}

final class ConversationListPreviewCache {
  final _entries =
      <int, ({int? messageId, String raw, bool hermes, String? text})>{};

  /// Parse only cache misses in a worker. The batch contains local text only;
  /// no database handle, plugin, logger or authority crosses into the isolate.
  Future<void> prepare(List<PreviewInput> inputs, {PreviewRunner? run}) async {
    final missing = inputs.where((input) {
      final entry = _entries[input.id];
      return entry == null ||
          entry.hermes ||
          entry.messageId != input.messageId ||
          entry.raw != input.raw;
    }).toList();
    if (missing.isEmpty) return;
    late final List<PreviewResult> results;
    try {
      results = await (run != null
          ? run(missing)
          : compute(
              renderConversationListPreviews,
              missing,
              debugLabel: 'list_previews',
            ));
      // log-hygiene: ignore reportChatPreviewFailure emits chat.preview.degraded on this owner isolate before fallback.
    } catch (error) {
      // A worker failure keeps saved chats reachable through the same existing
      // parser/fallback path, with a diagnostic on the owning UI isolate.
      reportChatPreviewFailure(error);
      for (final input in missing) {
        preview(input.id, input.messageId, input.raw, hermes: false);
      }
      return;
    }
    for (var i = 0; i < missing.length; i++) {
      final input = missing[i];
      final result = results[i];
      if (result.error case final error?) reportChatPreviewFailure(error);
      _entries[input.id] = (
        messageId: input.messageId,
        raw: input.raw,
        hermes: false,
        text: result.text,
      );
      if (_entries.length > 1080) _entries.remove(_entries.keys.first);
      computations++;
    }
  }

  String? preview(int id, int? messageId, String raw, {required bool hermes}) {
    final cached = _entries.remove(id);
    if (cached != null &&
        cached.messageId == messageId &&
        cached.raw == raw &&
        cached.hermes == hermes) {
      _entries[id] = cached;
      return cached.text;
    }
    var content = raw;
    if (hermes) {
      content = hermesPreviewBody(content);
    }
    final text = chatPreviewText(content);
    _entries[id] = (messageId: messageId, raw: raw, hermes: hermes, text: text);
    if (_entries.length > 1080) _entries.remove(_entries.keys.first);
    computations++;
    return text;
  }

  /// Counts actual parsing, including null previews; used by performance tests.
  int computations = 0;
}
