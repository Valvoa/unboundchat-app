// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:developer' as developer;

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/performance/ui_work_context.dart';
import 'package:unboundchat/features/chat/data/conversation_list_metrics.dart';

void main() {
  tearDown(UiWorkContext.reset);

  test(
    'query wait is visible but never charged as synchronous frame work',
    () async {
      final start = developer.Timeline.now;
      final ready = Completer<void>();
      final query = UiWorkContext.measureAsync(
        UiWorkKind.transcriptQuery,
        () => ready.future,
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      ready.complete();
      await query;
      final fields = UiWorkContext.fields(
        start: start,
        end: developer.Timeline.now,
      );
      expect(fields['uiWorkCount']!.encoded, '0');
      expect(fields['queryWaitMs']!.encoded, isNot('0'));
    },
  );

  test('Home read reports query wait apart from synchronous row mapping', () {
    final start = developer.Timeline.now - 50000;
    ConversationListMetrics().record(
      query: const Duration(milliseconds: 30),
      preview: Duration.zero,
      mapping: const Duration(milliseconds: 2),
      rows: 20,
      computed: 20,
    );
    final fields = UiWorkContext.fields(
      start: start,
      end: developer.Timeline.now,
    );
    expect(fields['uiWork1Ms']!.encoded, '2');
    expect(fields['queryWaitMs']!.encoded, '30');
    expect(fields['uiWork1Rows']!.encoded, '20');
  });

  test('matches delayed frames and excludes later work', () {
    UiWorkContext.route('chat');
    final start = developer.Timeline.now;
    UiWorkContext.record(
      UiWorkKind.listProjection,
      start: start + 1000,
      end: start + 31000,
    );
    UiWorkContext.record(
      UiWorkKind.transcriptQuery,
      start: start + 31000,
      end: start + 51000,
    );
    UiWorkContext.record(
      UiWorkKind.syncApply,
      start: start + 100000,
      end: start + 150000,
    );
    final fields = UiWorkContext.fields(
      start: start + 20000,
      end: start + 60000,
    );
    expect(fields['topRouteKind']!.encoded, 'chat');
    expect(fields['uiWork1']!.encoded, 'list_projection');
    expect(fields['uiWork1Ms']!.encoded, '30');
    expect(fields['uiWork2']!.encoded, 'transcript_query');
    expect(fields['uiWork2Ms']!.encoded, '20');
    expect(fields['uiWorkCount']!.encoded, '2');
  });

  test('ring and log fields stay bounded under a long burst', () {
    for (var i = 0; i < 10000; i++) {
      UiWorkContext.record(UiWorkKind.attachmentCycle, start: i, end: i + 1);
    }
    final fields = UiWorkContext.fields(start: 0, end: 20000);
    expect(fields['uiWorkCount']!.encoded, '${UiWorkContext.capacity}');
    expect(
      fields['droppedSpanCount']!.encoded,
      '${10000 - UiWorkContext.capacity}',
    );
    expect(fields['frameStartUs']!.encoded, '0');
    expect(fields['frameEndUs']!.encoded, '20000');
    expect(fields['uiWork1']!.encoded, 'attachment_cycle');
  });

  test('old and future operations never blame a quiet frame', () {
    UiWorkContext.record(UiWorkKind.hermesLiveEvent, start: 0, end: 500);
    UiWorkContext.record(UiWorkKind.syncApply, start: 100000, end: 101000);
    final fields = UiWorkContext.fields(start: 50000, end: 60000);
    expect(fields['uiWorkCount']!.encoded, '0');
    expect(fields['uiWork1']!.encoded, 'none');
    expect(fields['topRouteKind']!.encoded, 'unknown');
  });
}
