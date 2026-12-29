// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../features/chat/domain/repositories/message_repository.dart';

/// Accumulates tool calls across the iterations of one agentic loop and
/// owns the two `Messages.toolCalls` JSON writes:
///
/// 1. **Per-iteration**: during a tool-call iteration the freshly emitted
///    `pendingToolCalls` are written onto the currently-streaming
///    assistant message so the UI can render the in-flight tool calls
///    even before the model produces its final answer. (After the model
///    streams its real answer, the orchestrator creates a NEW assistant
///    message — see [persistPendingForIteration] below.)
/// 2. **Final**: once the agentic loop finishes (model emits
///    `finish_reason='stop'` or the iteration cap is hit), every tool
///    call across every iteration is written as one JSON list onto the
///    *final visible* assistant message so a single `ToolCallBubble`
///    can render the whole sequence.
///
/// `StreamingSession` keeps `pendingToolCalls` as a transient
/// per-chunk field (the chunk listener writes it). When the orchestrator
/// commits an iteration into the agentic loop, it calls
/// [recordIteration] with the just-emitted calls — that both persists
/// the per-iteration JSON and folds the calls into the cumulative list.
///
/// See `docs/tool_execution.md` for the agentic-tool-call loop contract.
class ToolCallAggregator {
  /// All tool calls emitted across every loop iteration, in order.
  /// Written as a JSON list onto the final visible assistant message
  /// when [persistAccumulated] runs.
  final List<Map<String, dynamic>> _all = [];

  /// Number of tool calls accumulated so far. Useful for diagnostic
  /// logging at end-of-stream.
  int get count => _all.length;

  /// Whether any tool calls have been recorded for this stream.
  bool get isNotEmpty => _all.isNotEmpty;

  /// Append an iteration's tool calls to the cumulative list AND write
  /// them as the per-iteration JSON on the currently-streaming assistant
  /// message. The orchestrator calls this at the moment it detects the
  /// model emitted `finish_reason='tool_calls'` and is about to execute
  /// tools + start a re-stream.
  Future<void> recordIteration({
    required List<Map<String, dynamic>> calls,
    required MessageRepository repo,
    required int messageId,
  }) async {
    _all.addAll(calls);
    final json = jsonEncode(calls);
    await repo.updateToolCalls(messageId, json);
  }

  /// Persist the accumulated list onto [messageId] (the final visible
  /// assistant message). No-op when no tool calls were recorded.
  Future<void> persistAccumulated({
    required MessageRepository repo,
    required int messageId,
  }) async {
    if (_all.isEmpty) return;
    await repo.updateToolCalls(messageId, jsonEncode(_all));
  }
}
