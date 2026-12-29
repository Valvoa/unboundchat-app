// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/hermes_message_projection_cache.dart';

void main() {
  test(
    're-emissions and opens reuse exact sources; edits replace one entry',
    () {
      final cache = HermesMessageProjectionCache();
      final sources = List.generate(200, (i) => 'Reply $i **text**');
      final first = [
        for (var i = 0; i < sources.length; i++) cache.get(i, sources[i]),
      ];
      for (var open = 0; open < 3; open++) {
        for (var i = 0; i < sources.length; i++) {
          expect(cache.get(i, sources[i]), same(first[i]));
        }
      }
      expect(cache.computations, 200);
      expect(cache.get(50, 'edited').body, 'edited');
      expect(cache.computations, 201);
      expect(cache.get(51, sources[51]), same(first[51]));
    },
  );

  test('cron and silent buttons keep the same display body and actions', () {
    final cache = HermesMessageProjectionCache();
    final projection = cache.get(
      1,
      'Cronjob Response: Reminder\n(job_id: job)\n-------------\n\n'
      'Body\n```buttons\n[{"text":"Yes","send":"/answer","silent":true}]\n```',
    );
    expect(projection.cron!.jobName, 'Reminder');
    expect(projection.body, 'Body');
    expect(projection.buttons!.rows.single.single.silent, isTrue);
    expect(projection.buttons!.rows.single.single.send, '/answer');
  });

  test(
    'entry and byte limits bound retention and oversize rows still work',
    () {
      final cache = HermesMessageProjectionCache(maxEntries: 2, maxBytes: 1024);
      cache.get(1, 'one');
      cache.get(2, 'two');
      cache.get(3, 'three');
      expect(cache.length, 2);
      cache.get(1, 'one');
      expect(cache.computations, 4);
      expect(cache.get(4, 'large' * 1000).body, 'large' * 1000);
      expect(cache.length, 2);
      expect(cache.bytes, lessThanOrEqualTo(1024));
      cache.clear();
      expect(cache.length, 0);
      expect(cache.bytes, 0);
    },
  );
}
