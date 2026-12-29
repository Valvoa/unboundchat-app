// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'hosted_test.dart'
    show hostedWakeFetchTiming, waitForHostedWakeFetch, hostedWakeFailureCode;

void main() {
  Map<String, int> fetch({
    int started = 1025,
    int completed = 1050,
    int after = 3,
    int through = 4,
  }) => {
    'startedMs': started,
    'completedMs': completed,
    'after': after,
    'through': through,
  };

  Map<String, dynamic>? timing(Iterable<Map> fetches) =>
      hostedWakeFetchTiming(fetches, sequence: 4, publishedMs: 1000);

  test('measures a fetch started after this publication', () {
    expect(timing([fetch()]), {
      'fetchRequestStartMs': 1025,
      'fetchStartMs': 1025,
      'fetchCompletedMs': 1050,
      'publishToFetchMs': 25,
    });
  });

  test('matches a publication committed while its fetch was in flight', () {
    // A prior entry allows the next publish while an ACK-triggered fetch is
    // in flight. Its reply includes seq 4 despite starting before publication.
    expect(timing([fetch(started: 990)]), {
      'fetchRequestStartMs': 990,
      'fetchStartMs': 1000,
      'fetchCompletedMs': 1050,
      'publishToFetchMs': 0,
    });
  });

  test('one coalesced batch can evidence each included publication', () {
    final batch = fetch(started: 990, after: 2, through: 5);
    for (final sequence in [3, 4, 5]) {
      final sample = hostedWakeFetchTiming(
        [batch],
        sequence: sequence,
        publishedMs: 1000 + sequence,
      );
      expect(sample, isNotNull);
      expect(sample!['fetchRequestStartMs'], 990);
      expect(sample['publishToFetchMs'], 0);
    }
  });

  test('a late completed observation is pending until it covers the seq', () {
    final observations = <Map>[
      fetch(through: 3),
      {'startedMs': 1030, 'after': 3},
    ];
    expect(timing(observations), isNull);
    observations[1] = fetch(started: 1030);
    expect(timing(observations)!['fetchRequestStartMs'], 1030);
  });

  test('missing or unrelated batches cannot stand in for delivery', () {
    expect(timing([]), isNull);
    expect(timing([fetch(through: 3), fetch(after: 4, through: 5)]), isNull);
    expect(timing([fetch(started: 980, completed: 999)]), isNull);
    expect(timing([fetch(started: 1060)]), isNull);
  });

  test('a range without fetch completion is still pending', () {
    expect(
      timing([
        {'startedMs': 1025, 'after': 3, 'through': 4},
      ]),
      isNull,
    );
  });

  test('keeps the first covering fetch when a later batch overlaps it', () {
    final observations = [fetch(), fetch(started: 1070, completed: 1090)];
    expect(timing(observations)!['fetchRequestStartMs'], 1025);
    expect(observations.first, fetch());
  });

  test('waits for a new snapshot of the specific completed fetch', () async {
    var reads = 0;
    final readingCompletion = Completer<void>();
    final completion = Completer<Iterable<Map>>();
    final pending = waitForHostedWakeFetch(
      readFetches: () async {
        reads++;
        if (reads == 1) return [fetch(through: 3)];
        readingCompletion.complete();
        return completion.future;
      },
      waitFor: (predicate) async {
        expect(await predicate(), isFalse);
        expect(await predicate(), isTrue);
      },
      sequence: 4,
      publishedMs: 1000,
    );
    var finished = false;
    final observed = pending.then((value) {
      finished = true;
      return value;
    });
    await readingCompletion.future;
    expect(finished, isFalse);
    completion.complete([fetch(started: 990)]);
    expect((await observed)['fetchRequestStartMs'], 990);
    expect(reads, 2);
  });

  test(
    'missing fetch preserves the harness timeout and unknown code',
    () async {
      final timeout = TimeoutException('hosted_observation_unknown');
      await expectLater(
        waitForHostedWakeFetch(
          readFetches: () async => [fetch(through: 3)],
          waitFor: (predicate) async {
            expect(await predicate(), isFalse);
            throw timeout;
          },
          sequence: 4,
          publishedMs: 1000,
        ),
        throwsA(same(timeout)),
      );
      expect(
        hostedWakeFailureCode(timeout, 'fetch'),
        'hosted_wake_fetch_observation_unknown',
      );
    },
  );

  test('missing delivery and assertion failures retain distinct codes', () {
    expect(
      hostedWakeFailureCode(TimeoutException('private'), 'delivery'),
      'hosted_wake_delivery_unknown',
    );
    expect(
      hostedWakeFailureCode(StateError('private'), 'delivery'),
      'hosted_assertion_failed',
    );
    expect(
      hostedWakeFailureCode(TimeoutException('private'), null),
      'hosted_assertion_failed',
    );
  });
}
