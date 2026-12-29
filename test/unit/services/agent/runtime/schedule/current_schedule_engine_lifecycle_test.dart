// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/schedule/current_schedule_engine.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_engine.dart';

class _Graph extends Fake implements ScheduleEngine {
  int starts = 0;
  int stops = 0;
  Future<void>? starting;
  Object? startError;
  Object? stopError;
  final entered = Completer<void>();

  @override
  Future<void> start() async {
    starts++;
    if (!entered.isCompleted) entered.complete();
    await starting;
    if (startError case final error?) throw error;
  }

  @override
  Future<void> stop() async {
    stops++;
    if (stopError case final error?) throw error;
  }

  @override
  Stream<List<CronJobView>> watchJobs() => Stream.value(const []);
}

void main() {
  test('replacement keeps the prior graph when its drain fails', () async {
    final first = _Graph();
    final next = _Graph();
    var resolved = first;
    final current = CurrentScheduleEngine(
      () async => resolved,
      admitOrigin: (_) {},
    );
    addTearDown(current.dispose);
    await current.start();
    first.stopError = StateError('Synthetic unresolved cleanup');
    resolved = next;
    try {
      await expectLater(current.refresh(), throwsStateError);
      await expectLater(current.refresh(), throwsStateError);
      expect(first.stops, 2);
      expect(next.starts, 0);
    } finally {
      first.stopError = null;
    }
  });

  test('Stop during first scan resolution is a normal cancellation', () async {
    final graph = _Graph();
    final entered = Completer<void>();
    final release = Completer<ScheduleEngine>();
    var reads = 0;
    final current = CurrentScheduleEngine(() async {
      if (reads++ == 0) {
        entered.complete();
        return release.future;
      }
      return graph;
    }, admitOrigin: (_) {});
    addTearDown(current.dispose);
    final scan = expectLater(
      current.runDue(trigger: ScheduleRunTrigger.androidWorker),
      throwsA(isA<AgentRunCancelledException>()),
    );
    await entered.future;
    await current.stop();
    await scan;
    release.complete(graph);
    await current.start();
    expect(graph.starts, 1);
  });

  test(
    'startup failure survives a second error while draining the graph',
    () async {
      final graph = _Graph()
        ..startError = const FormatException('private startup')
        ..stopError = StateError('private drain');
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final current = CurrentScheduleEngine(
        () async => graph,
        admitOrigin: (_) {},
      );
      addTearDown(current.dispose);
      try {
        await expectLater(current.start(), throwsStateError);
        expect(logs, contains(contains('errorCode=operation_invalid_format')));
        expect(logs, contains(contains('errorCode=operation_invalid_state')));
        expect(logs.join(), isNot(contains('private')));
      } finally {
        graph.stopError = null;
      }
    },
  );

  test('failed foreground start can be retried by the next start', () async {
    final graph = _Graph()
      ..startError = StateError('Synthetic startup failure');
    final current = CurrentScheduleEngine(
      () async => graph,
      admitOrigin: (_) {},
    );
    addTearDown(current.dispose);
    await expectLater(current.start(), throwsStateError);
    graph.startError = null;
    await current.start();
    expect(graph.starts, 2);
  });

  test(
    'superseded cold graph is cancelled and next trigger can start',
    () async {
      const identity = LocalDataIdentity.guest();
      final barrier = LocalDataWorkAdmissionBarrier(identity);
      final generation = barrier.graphGeneration;
      final entered = Completer<void>();
      final released = Completer<void>();
      final graph = _Graph();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var reads = 0;
      final current = CurrentScheduleEngine(() async {
        if (reads++ == 0) {
          entered.complete();
          await released.future;
          barrier.requireGeneration(identity, generation);
        }
        return graph;
      }, admitOrigin: (_) {});
      addTearDown(current.dispose);
      final starting = expectLater(
        current.start(),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      await entered.future;
      await barrier.closeAndWait();
      barrier.open(identity);
      released.complete();
      await starting;
      expect(
        logs.where((line) => line.contains('agent.runtime_cron_tick.failed')),
        isEmpty,
      );
      expect(
        logs.where(
          (line) => line.contains('agent.runtime_cron_tick.cancelled'),
        ),
        hasLength(1),
      );
      await current.start();
      expect(graph.starts, 1);
    },
  );

  for (final lateFailure in [false, true]) {
    test(
      'Stop fences held reconstruction with late ${lateFailure ? 'error' : 'success'}',
      () async {
        final original = _Graph();
        final replacement = _Graph();
        final entered = Completer<void>();
        final release = Completer<ScheduleEngine>();
        var reads = 0;
        final current = CurrentScheduleEngine(() async {
          if (reads++ == 0) return original;
          entered.complete();
          return release.future;
        }, admitOrigin: (_) {});
        await current.start();
        final refresh = current.refresh();
        // Observe the original pending refresh even if its superseded read fails.
        final observedRefresh = refresh.then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) {},
        );
        await entered.future.timeout(const Duration(seconds: 2));
        final stopping = current.stop();
        try {
          await stopping.timeout(const Duration(milliseconds: 300));
          expect(original.stops, 1);
          expect(replacement.starts, 0);
        } finally {
          if (lateFailure) {
            release.completeError(StateError('Synthetic late graph failure'));
          } else {
            release.complete(replacement);
          }
          await observedRefresh;
          await stopping;
          current.dispose();
        }
        expect(replacement.starts, 0);
      },
    );
  }

  test('Stop reaches the installed graph while native start is held', () async {
    final release = Completer<void>();
    final graph = _Graph()..starting = release.future;
    final current = CurrentScheduleEngine(
      () async => graph,
      admitOrigin: (_) {},
    );
    final starting = current.start();
    await graph.entered.future.timeout(const Duration(seconds: 2));
    final stopping = current.stop();
    try {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(graph.stops, 1);
      var settled = false;
      unawaited(stopping.then((_) => settled = true));
      expect(settled, isFalse);
    } finally {
      release.complete();
      await starting;
      await stopping;
      current.dispose();
    }
  });
}
