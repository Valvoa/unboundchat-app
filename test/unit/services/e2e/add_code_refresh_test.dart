// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/add_code_refresh.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_evidence_reader.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  test('short observations do not spend the idle allowance early', () {
    var time = 0;
    final budget = AddCodeStatusBudget(boot: 'paced', now: () => time);
    final record = <String, dynamic>{'statusReads': 0};
    var reads = 0;
    for (; time < 600000; time += 5000) {
      if (budget.take(
        record,
        'owner',
        idle: true,
        idleInterval: const Duration(seconds: 25),
      )) {
        reads++;
      }
    }
    expect(reads, 24);
    expect(budget.take(record, 'owner'), isTrue);
    expect(record['statusReads'], lessThan(30));
  });

  testWidgets(
    'r7 pending retrieval has one bounded fast burst and immediate notices',
    (tester) async {
      final started = tester.binding.clock.now();
      final times = <int>[];
      late AddCodeRefresh refresh;
      refresh = AddCodeRefresh(
        queuedReadDelays: trustedAddAutoPendingReadDelays,
        refresh: () async {
          times.add(
            tester.binding.clock.now().difference(started).inMilliseconds,
          );
          refresh.retryQueued();
        },
      );
      addTearDown(refresh.close);
      refresh.start();
      refresh.retryQueued();
      for (var ms = 0; ms < 9000; ms += 250) {
        await tester.pump(const Duration(milliseconds: 250));
      }
      expect(times, [250, 750, 1750, 3750, 8750]);
      refresh.notice();
      await tester.pump();
      expect(times.last, 9000);
      refresh.queuedReadComplete();
      await tester.pump(const Duration(seconds: 1));
      expect(times.last, 9000);
      refresh.close();
    },
  );

  testWidgets(
    'foreground observation timer keeps the short cadence after the burst',
    (tester) async {
      final times = <int>[];
      final started = tester.binding.clock.now();
      final refresh = AddCodeRefresh(
        side: 'owner',
        refresh: () async =>
            times.add(tester.binding.clock.now().difference(started).inSeconds),
      );
      addTearDown(refresh.close);
      refresh.setForeground(true);
      refresh.expectPeer();
      for (var second = 0; second < 121; second++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(times.length, greaterThan(20));
      for (var i = 1; i < times.length; i++) {
        expect(times[i] - times[i - 1], lessThanOrEqualTo(5));
      }
      refresh.close();
    },
  );

  testWidgets(
    'ticket retrieval uses 1/2/3/5 offsets once then normal cadence',
    (tester) async {
      final started = tester.binding.clock.now();
      final times = <int>[];
      late AddCodeRefresh refresh;
      refresh = AddCodeRefresh(
        refresh: () async {
          times.add(tester.binding.clock.now().difference(started).inSeconds);
          refresh.expectTicket();
        },
      );
      refresh.start();
      refresh.expectTicket();
      for (var second = 0; second < 56; second++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(times, [1, 2, 3, 5, 30, 55]);
      refresh.ticketComplete();
      refresh.close();
    },
  );

  test('ticket quota survives manual refresh, minute rollover and restart', () {
    var time = 0;
    final record = <String, dynamic>{'ticketReads': 0};
    final budget = AddCodeTicketBudget(boot: 'first', now: () => time);
    for (var minute = 0; minute < 5; minute++) {
      for (var i = 0; i < 6; i++) {
        expect(budget.take(record), isTrue);
      }
      expect(budget.take(record), isFalse);
      time += 60000;
    }
    expect(record['ticketReads'], 30);
    expect(budget.take(record), isFalse);
    final restarted = AddCodeTicketBudget(boot: 'second', now: () => time);
    expect(restarted.take(record), isFalse);
    final pending = <String, dynamic>{'ticketReads': 0};
    for (var i = 0; i < 6; i++) {
      budget.take(pending);
    }
    time += 60000;
    expect(restarted.take(pending), isFalse);
    time += 59999;
    expect(restarted.take(pending), isFalse);
    time++;
    expect(restarted.take(pending), isTrue);
  });

  testWidgets('idle fallback is logged as an enabled reader', (tester) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    var calls = 0;
    final refresh = AddCodeRefresh(refresh: () async => calls++);
    addTearDown(refresh.close);
    refresh.start();
    expect(
      logs.join(),
      allOf(
        contains('enabled=true'),
        contains('waitingFor=idle_fallback'),
        contains('pollIntervalMs=25000'),
      ),
    );
    await tester.pump(const Duration(seconds: 25));
    expect(calls, 1);
    await tester.pump(const Duration(seconds: 25));
    expect(calls, 2);
    refresh.close();
  });

  testWidgets('a refused queued retry retains the ordinary fallback', (
    tester,
  ) async {
    var calls = 0;
    final refresh = AddCodeRefresh(refresh: () async => calls++);
    refresh.expectPeer(fallback: const Duration(seconds: 5));
    refresh.retryQueued();
    await tester.pump(const Duration(seconds: 1));
    expect(calls, 1);
    // A refused request or exhausted allowance returns without retryQueued().
    // It must not retire observation of expiry or later restored capacity.
    await tester.pump(const Duration(seconds: 5));
    expect(calls, 2);
    refresh.close();
  });

  testWidgets('a queued response retires the interrupted burst', (
    tester,
  ) async {
    var calls = 0;
    late AddCodeRefresh refresh;
    refresh = AddCodeRefresh(
      refresh: () async {
        calls++;
        refresh.queuedReadComplete();
      },
    );
    refresh.expectPeer(fallback: const Duration(seconds: 5));
    refresh.retryQueued();
    for (var second = 0; second < 11; second++) {
      await tester.pump(const Duration(seconds: 1));
      expect(
        calls,
        second < 5
            ? 1
            : second < 10
            ? 2
            : 3,
      );
    }
    refresh.close();
  });

  testWidgets('queued retrieval coalesces and backs off within five seconds', (
    tester,
  ) async {
    final started = tester.binding.clock.now();
    final times = <int>[];
    late AddCodeRefresh refresh;
    refresh = AddCodeRefresh(
      refresh: () async {
        times.add(tester.binding.clock.now().difference(started).inSeconds);
        refresh.retryQueued();
      },
    );
    refresh.expectPeer(fallback: const Duration(seconds: 5));
    refresh.retryQueued();
    for (var second = 0; second < 8; second++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(times, [1, 3, 6]);
    refresh.close();
  });

  testWidgets('active receipt waits fall back every five seconds', (
    tester,
  ) async {
    final started = tester.binding.clock.now();
    final times = <int>[];
    final refresh = AddCodeRefresh(
      refresh: () async =>
          times.add(tester.binding.clock.now().difference(started).inSeconds),
    );
    refresh.expectPeer(fallback: const Duration(seconds: 5));
    for (var second = 0; second < 18; second++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(times, [1, 2, 3, 5, 8, 13, 18]);
    refresh.close();
  });

  testWidgets('queued retrieval coalesces and retires with its response', (
    tester,
  ) async {
    var calls = 0;
    final refresh = AddCodeRefresh(refresh: () async => calls++);
    refresh.retryQueued();
    refresh.retryQueued();
    await tester.pump(const Duration(seconds: 1));
    expect(calls, 1);
    refresh.retryQueued();
    refresh.queuedReadComplete();
    await tester.pump(const Duration(seconds: 1));
    expect(calls, 1);
    refresh.retryQueued();
    refresh.close();
    await tester.pump(const Duration(seconds: 1));
    expect(calls, 1);
  });

  testWidgets(
    'local waits use absolute Fibonacci offsets then the old cadence',
    (tester) async {
      final started = tester.binding.clock.now();
      final times = <int>[];
      final refresh = AddCodeRefresh(
        refresh: () async =>
            times.add(tester.binding.clock.now().difference(started).inSeconds),
      );
      refresh.expectPeer();
      for (var second = 0; second < 34; second++) {
        await tester.pump(const Duration(seconds: 1));
      }
      expect(times, [1, 2, 3, 5, 8, 33]);
      refresh.close();
    },
  );

  testWidgets('notices coalesce during a read and never run concurrently', (
    tester,
  ) async {
    var calls = 0;
    final waits = <Completer<void>>[];
    final refresh = AddCodeRefresh(
      refresh: () {
        calls++;
        final done = Completer<void>();
        waits.add(done);
        return done.future;
      },
    );
    refresh.notice();
    refresh.notice();
    await tester.pump();
    expect(calls, 1);
    for (var i = 0; i < 100; i++) {
      refresh.notice();
    }
    await tester.pump();
    expect(calls, 1);
    waits.first.complete();
    await tester.pump();
    expect(calls, 2);
    waits.last.complete();
    await tester.pump();
    expect(calls, 2);
    refresh.close();
  });

  test(
    'the sliding budget never reaches 64 across both sides and recovery',
    () {
      var time = 0;
      final budget = AddCodeStatusBudget(boot: 'first', now: () => time);
      final a = <String, dynamic>{'statusReads': 0};
      final b = <String, dynamic>{'statusReads': 0};
      var reads = 0;
      for (var i = 0; i < 100; i++) {
        if (budget.take(a, 'owner')) reads++;
        if (budget.take(b, 'joiner')) reads++;
      }
      expect(reads, 60);
      time = 599999;
      expect(budget.take(a, 'owner'), isFalse);
      expect(budget.take(b, 'joiner'), isFalse);
      time = 600000;
      expect(budget.take(a, 'owner'), isTrue);
      final restarted = AddCodeStatusBudget(boot: 'second', now: () => time);
      for (var i = 0; i < 100; i++) {
        restarted.take(a, 'owner');
      }
      expect(a['statusReads'], 30);
      time = 599999;
      expect(restarted.take(a, 'owner'), isFalse);
    },
  );
  test('idle checks preserve reads for late peer transitions', () {
    final budget = AddCodeStatusBudget(boot: 'reserve', now: () => 0);
    final record = <String, dynamic>{'statusReads': 0};
    for (var i = 0; i < 24; i++) {
      expect(budget.take(record, 'owner', idle: true), isTrue);
    }
    expect(budget.take(record, 'owner', idle: true), isFalse);
    for (var i = 0; i < 6; i++) {
      expect(budget.take(record, 'owner'), isTrue);
    }
    expect(budget.take(record, 'owner'), isFalse);
  });

  test(
    'delivery hints are scoped and exact retries consume no extra reads',
    () async {
      var calls = 0;
      final sub = AddCodeDelivery.watch(
        'binding',
        'pair',
      ).listen((_) => calls++);
      AddCodeDelivery.delivered('other-binding', 'pair', 'one');
      AddCodeDelivery.delivered('binding', 'other-pair', 'one');
      AddCodeDelivery.delivered('binding', 'pair', 'one');
      AddCodeDelivery.delivered('binding', 'pair', 'one');
      AddCodeDelivery.delivered('binding', 'pair', 'two');
      await Future<void>.delayed(Duration.zero);
      expect(calls, 2);
      await sub.cancel();
    },
  );
  test(
    'socket hints cannot wake another endpoint in the same process',
    () async {
      var owner = 0, joiner = 0;
      final a = AddCodeDelivery.watch(
        'binding',
        'pair',
        recipient: 'owner',
      ).listen((_) => owner++);
      final b = AddCodeDelivery.watch(
        'binding',
        'pair',
        recipient: 'joiner',
      ).listen((_) => joiner++);
      AddCodeDelivery.delivered('binding', 'pair', 'one', recipient: 'owner');
      // The gateway reports the same envelope after the socket has queued it.
      AddCodeDelivery.delivered('binding', 'pair', 'one');
      await Future<void>.delayed(Duration.zero);
      expect(owner, 1);
      expect(joiner, 0);
      AddCodeDelivery.delivered('binding', 'pair', 'two', recipient: 'joiner');
      await Future<void>.delayed(Duration.zero);
      expect(owner, 1);
      expect(joiner, 1);
      await a.cancel();
      await b.cancel();
    },
  );

  test(
    'an unaccounted older attempt reserves its unknown reads for one window',
    () {
      var time = 0;
      final budget = AddCodeStatusBudget(boot: 'upgrade', now: () => time);
      final record = <String, dynamic>{};
      expect(budget.take(record, 'owner'), isFalse);
      time = 599999;
      expect(budget.take(record, 'owner'), isFalse);
      time = 600000;
      expect(budget.take(record, 'owner'), isTrue);
    },
  );
}
