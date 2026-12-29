// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart';
import '../../../helpers/conversation_list_performance_fixture.dart';
import 'package:unboundchat/features/chat/data/conversation_list_preview_cache.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  test(
    'cold batches run outside the calling isolate and reuse results',
    () async {
      final cache = ConversationListPreviewCache();
      var turns = 0;
      final ticker = Stream.periodic(const Duration(milliseconds: 1)).listen((
        _,
      ) {
        turns++;
      });
      addTearDown(ticker.cancel);
      final inputs = [
        for (var id = 1; id <= 540; id++)
          (id: id, messageId: id, raw: '$listPerformanceBody\nSaved $id'),
      ];
      final before = cache.computations;
      await cache.prepare(inputs);
      expect(
        turns,
        greaterThan(0),
        reason: 'Cold rendering must release the UI',
      );
      expect(cache.computations - before, 540);
      for (final input in inputs) {
        expect(
          cache.preview(input.id, input.messageId, input.raw, hermes: false),
          isNotNull,
        );
      }
      await cache.prepare(inputs);
      expect(cache.computations, 540);
      const edited = (id: 1, messageId: 1, raw: '**Edited**');
      await cache.prepare([edited]);
      expect(cache.preview(1, 1, edited.raw, hermes: false), 'Edited');
      expect(cache.computations, 541);
    },
  );

  test(
    'worker failure is logged on the owner and keeps previews reachable',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final cache = ConversationListPreviewCache();
      await cache.prepare([
        (id: 1, messageId: 1, raw: '**Safe prose**'),
      ], run: (_) async => throw StateError('PRIVATE-WORKER-SENTINEL'));
      expect(
        cache.preview(1, 1, '**Safe prose**', hermes: false),
        'Safe prose',
      );
      expect(
        logs,
        contains(
          allOf(
            contains('chat.preview.degraded'),
            contains('errorCode=chat_preview_invalid'),
            contains('errorType=StateError'),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('PRIVATE-WORKER-SENTINEL')));
    },
  );

  test('unchanged rows do not reparse, even when a new watch starts', () {
    final cache = ConversationListPreviewCache();
    final uncached = Stopwatch()..start();
    final expected = [
      for (var id = 1; id <= 540; id++)
        cache.preview(id, id, '$listPerformanceBody\nSaved $id', hermes: false),
    ];
    uncached.stop();
    expect(cache.computations, 540);
    final timer = Stopwatch()..start();
    final cached = [
      for (var id = 1; id <= 540; id++)
        cache.preview(id, id, '$listPerformanceBody\nSaved $id', hermes: false),
    ];
    timer.stop();
    expect(cached, expected);
    expect(cache.computations, 540);
    debugPrint(
      'LIST_PREVIEW uncached_540_us=${uncached.elapsedMicroseconds} cached_540_us=${timer.elapsedMicroseconds}',
    );
    expect(timer.elapsedMilliseconds, lessThan(16));
    cache.preview(1, 541, '**New reply**', hermes: false);
    expect(cache.computations, 541);
  });

  test(
    'in-place streaming edits and replacement IDs invalidate the preview',
    () {
      final cache = ConversationListPreviewCache();
      expect(cache.preview(1, 1, '**One**', hermes: false), 'One');
      expect(cache.preview(1, 1, '**Two**', hermes: false), 'Two');
      expect(cache.preview(1, 2, '**Two**', hermes: false), 'Two');
      expect(cache.computations, 3);
    },
  );

  test('null results are cached and memory is bounded to latest rows', () {
    final cache = ConversationListPreviewCache();
    expect(cache.preview(1, 1, '', hermes: true), isNull);
    expect(cache.preview(1, 1, '', hermes: true), isNull);
    expect(cache.computations, 1);
    for (var id = 2; id <= 1081; id++) {
      cache.preview(id, id, 'Text', hermes: false);
    }
    cache.preview(1, 1, '', hermes: true);
    expect(cache.computations, 1082);
  });
}
