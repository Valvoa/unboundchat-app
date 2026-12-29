// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../features/chat/domain/repositories/message_repository.dart';

/// Accumulates reasoning / "thinking" content as it arrives in
/// streaming chunks.
///
/// Models that support extended thinking (reasoning_details, reasoning,
/// reasoning_content fields) emit their internal reasoning trace as a
/// separate stream alongside the assistant's visible reply. This class
/// owns the running buffer, broadcasts updates to UI listeners, tracks
/// whether the in-memory state diverges from the persisted DB row, and
/// provides a `flush(...)` helper the batch timer calls every 500 ms.
///
/// The chunk handler pushes deltas via [append]; consumers read the
/// running text via [content] or subscribe to [stream] for live updates.
/// At iteration boundaries the orchestrator calls [reset] to start the
/// next tool loop with an empty buffer.
///
/// See `docs/tool_execution.md` for where reasoning fits in the chat
/// streaming flow.
class ReasoningAggregator {
  String _content = '';
  bool _dirty = false;
  int _revision = 0;
  Future<bool>? _pending;
  final StreamController<String> _controller =
      StreamController<String>.broadcast();

  /// The current accumulated reasoning text.
  String get content => _content;

  /// Whether the in-memory [content] has unflushed changes pending a DB
  /// write. The batch timer reads this; [flush] resets it.
  bool get isDirty => _dirty;

  /// Broadcast stream of the running [content] string. Emits the full
  /// accumulated value after every append (not just the diff) to match
  /// the pre-extraction behavior of `_thinkingController`.
  Stream<String> get stream => _controller.stream;

  /// Append a streamed chunk to the running buffer. No-op on empty
  /// input. Marks the aggregator dirty and broadcasts the new full
  /// content.
  void append(String diff) {
    if (diff.isEmpty || _controller.isClosed) return;
    _content = _content + diff;
    _controller.add(_content);
    _dirty = true;
    _revision++;
  }

  /// Reset the buffer at an iteration boundary. Clears [content] and
  /// the dirty flag but leaves the broadcast stream open for further
  /// listeners.
  void reset() {
    _content = '';
    _dirty = false;
    _revision++;
  }

  /// Flush the buffer to the DB row backing this assistant message.
  /// No-op when not dirty. Clears the dirty flag on successful write.
  Future<bool> flush(MessageRepository repo, int messageId) async {
    if (!_dirty) return true;
    final previous = _pending;
    if (previous != null) {
      await previous;
      return flush(repo, messageId);
    }
    final revision = _revision;
    final pending = repo.updateThinkingContent(messageId, _content);
    _pending = pending;
    try {
      final saved = await pending;
      if (saved && revision == _revision) _dirty = false;
      return saved;
    } finally {
      _pending = null;
    }
  }

  /// Close the broadcast stream. Called from `StreamingSession.dispose`.
  void dispose() {
    if (_controller.isClosed) return;
    _controller.close();
  }
}
