// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/animation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/processed_markdown_cache.dart';

void main() {
  test('revisiting any of 300 rows shares preparation across instances', () {
    var calls = 0;
    final cache = ProcessedMarkdownCache(
      process: (text) {
        calls++;
        return text.toUpperCase();
      },
    );
    for (var round = 0; round < 2; round++) {
      for (var id = 0; id < 300; id++) {
        expect(cache.get(id, 'row $id'), 'ROW $id');
      }
    }
    expect(calls, 300);
    expect(cache.length, 300);
    cache.get(1, 'edited');
    expect(calls, 301);
    expect(cache.get(1, 'row 1'), 'ROW 1');
    expect(calls, 301);
  });

  test('access promotes an entry; the least recent row is evicted', () {
    var calls = 0;
    final cache = ProcessedMarkdownCache(
      maxEntries: 2,
      process: (s) {
        calls++;
        return s;
      },
    );
    cache.get(1, 'a');
    cache.get(2, 'b');
    cache.get(1, 'a');
    cache.get(3, 'c');
    cache.get(1, 'a');
    expect(calls, 3);
    cache.get(2, 'b');
    expect(calls, 4);
    expect(cache.length, 2);
  });

  test('byte cap includes source and result; oversized rows do not evict', () {
    final cache = ProcessedMarkdownCache(maxBytes: 212, process: (s) => s);
    cache.get(1, 'a');
    cache.get(2, 'bb');
    expect(cache.bytes, 204);
    cache.get(3, List.filled(1000, 'x').join());
    expect(cache.length, 2);
    expect(cache.bytes, 204);
    cache.get(4, 'ccc');
    expect(cache.length, 2);
    expect(cache.bytes, 104 + 108);
    cache.clear();
    expect(cache.bytes, 0);
    expect(cache.length, 0);
  });

  testWidgets('warming yields to frames and active animations', (tester) async {
    var calls = 0;
    final cache = ProcessedMarkdownCache(
      process: (s) {
        calls++;
        return s;
      },
    );
    final warmer = MarkdownPageWarmer(cache: cache);
    final animation = AnimationController(
      vsync: tester,
      duration: const Duration(seconds: 1),
    );
    try {
      warmer.replace([for (var id = 0; id < 6; id++) (id, 'row $id')]);
      expect(tester.binding.hasScheduledFrame, isTrue);
      unawaited(animation.repeat());
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      expect(calls, 0, reason: 'active animation has priority over warming');
      animation.stop();
      await tester.pumpAndSettle();
      expect(calls, 6);
    } finally {
      animation.dispose();
      warmer.dispose();
      await tester.pump(Duration.zero);
    }
  });

  testWidgets('idle warming primes the same strings and drops replaced work', (
    tester,
  ) async {
    var calls = 0;
    final cache = ProcessedMarkdownCache(
      process: (s) {
        calls++;
        return s;
      },
    );
    final warmer = MarkdownPageWarmer(cache: cache);
    warmer.replace([(99, 'old page')]);
    warmer.replace([(1, '**reply**'), (2, 'second')]);
    await tester.pumpAndSettle();
    expect(calls, 2);
    cache.get(1, '**reply**');
    cache.get(2, 'second');
    expect(calls, 2);
    warmer.replace([(3, 'disposed page')]);
    warmer.dispose();
    await tester.pumpAndSettle();
    expect(calls, 2);
  });
}
