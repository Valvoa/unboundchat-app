// SPDX-License-Identifier: MIT
/// Reserves a graph before asynchronous turn bootstrap or permission resume.
Future<T> acquireRuntimeGraphStart<T>({
  required int conversationId,
  required Future<T> Function() resolve,
  required bool Function(T) isReleased,
  required bool Function(T, int) isStarting,
  required Future<void> Function(T, int) waitForStart,
  required void Function(T, int) beginStart,
  required void Function(T, int) endStart,
}) async {
  while (true) {
    final graph = await resolve();
    if (isStarting(graph, conversationId)) {
      await waitForStart(graph, conversationId);
      continue;
    }
    beginStart(graph, conversationId);
    // Resolution crosses a microtask boundary. A replacement may have released
    // the idle graph before this caller could reserve it.
    if (isReleased(graph)) {
      endStart(graph, conversationId);
      continue;
    }
    return graph;
  }
}
