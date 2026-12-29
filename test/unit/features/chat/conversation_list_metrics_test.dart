// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/data/conversation_list_metrics.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  test('timings are sampled and bounded, with counts and percentiles', () {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final metrics = ConversationListMetrics();
    for (var i = 1; i <= 60; i++) {
      metrics.record(
        query: const Duration(microseconds: 1000),
        preview: const Duration(microseconds: 100),
        mapping: const Duration(microseconds: 500),
        rows: 540,
        computed: 1,
      );
    }
    expect(logs, hasLength(2));
    expect(logs.last, contains('emissions=60 rows=540 computed=1'));
    expect(logs.last, contains('queryUs=1000 previewUs=100 mappingUs=500'));
    expect(logs.last, contains('p50Us=1500 p95Us=1500'));
  });
}
