// SPDX-License-Identifier: MIT
import 'perf_fixtures.dart';

/// Limits use the September 2026 local measurements in perf_baseline_test.
/// Count limits catch extra work; wall time has wide room for loaded hosts.
void checkPerfBudget(PerfFixture fixture, List<Map<String, Object>> records) {
  final cold = records[0]['queries']! as Map<String, int>;
  final mount = records[1]['queries']! as Map<String, int>;
  final tick = records[2]['queries']! as Map<String, int>;
  final mountBuilds = records[1]['builds']! as Map<String, Map<String, int>>;
  final tickBuilds = records[2]['builds']! as Map<String, Map<String, int>>;
  final timing = records[2]['timing']! as Map<String, Object>;

  void within(String name, int actual, int limit) {
    if (actual > limit) {
      throw StateError('$name: $actual exceeds budget $limit');
    }
  }

  // Cold listeners: one history, one preview per conversation, one
  // attachment read per message in the viewed conversation.
  within(
    'cold SELECTs',
    cold['selects']!,
    fixture.conversations + fixture.messagesPerConversation + 4,
  );
  within(
    'cold returned rows',
    cold['rowsRead']!,
    fixture.conversations +
        fixture.messagesPerConversation +
        fixture.messagesPerConversation ~/ 2 * fixture.attachmentsPerUser +
        4,
  );
  // Mount reads one history and only the visible attachment metadata.
  within('mount SELECTs', mount['selects']!, 50);
  within(
    'mount returned rows',
    mount['rowsRead']!,
    fixture.messagesPerConversation +
        fixture.messagesPerConversation ~/ 2 * fixture.attachmentsPerUser +
        10,
  );
  within(
    'mount bubble builds',
    mountBuilds['AnimatedMessageBubble']!['mount']!,
    50,
  );
  within('tick SELECTs', tick['selects']!, 0);
  within(
    'old bubble rebuilds',
    tickBuilds['AnimatedMessageBubble']!['update']!,
    0,
  );
  within('history rebuilds', tickBuilds['ChatMessageList']!['update']!, 0);
  within('tick frame maximum us', timing['afterTickMaxUs']! as int, 1000000);
  within('file bytes copied', records[2]['fileBytesCopied']! as int, 0);
}
