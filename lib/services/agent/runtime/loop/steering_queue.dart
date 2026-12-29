// SPDX-License-Identifier: MIT
import '../contracts/turn_types.dart';

/// A turn owns one queue. The facade persists the chat row before pushing it.
class SteeringQueueImpl implements SteeringQueue {
  bool _active = true;
  final List<PendingSteer> _pending = [];

  @override
  bool push(
    String text, {
    required int chatMessageId,
    bool plainWebSearch = false,
  }) {
    if (!_active) return false;
    _pending.add(
      PendingSteer(
        text: text,
        chatMessageId: chatMessageId,
        at: DateTime.now(),
        plainWebSearch: plainWebSearch,
      ),
    );
    return true;
  }

  @override
  List<PendingSteer> drain() {
    final result = List<PendingSteer>.unmodifiable(_pending);
    _pending.clear();
    return result;
  }

  @override
  bool get isEmpty => _pending.isEmpty;

  void close() => _active = false;
}
