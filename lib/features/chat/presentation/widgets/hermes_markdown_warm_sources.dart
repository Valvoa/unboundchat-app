// SPDX-License-Identifier: MIT
import '../../domain/hermes_tool_activity.dart';

/// Includes the exact prose slices handed to TextBubble by stock tool cards.
///
/// The iterator is consumed by the idle warmer, so classifying a loaded body
/// here cannot add parsing work to a scroll notification or widget build.
Iterable<(int, String)> hermesMarkdownWarmSources(
  Iterable<(int, String)> bodies,
) sync* {
  for (final (id, body) in bodies) {
    yield (id, body);
    final activity = parseHermesToolActivity(body);
    if (activity == null) continue;
    for (final segment
        in activity.segments.whereType<HermesToolProseSegment>()) {
      yield (id, segment.text);
    }
  }
}
