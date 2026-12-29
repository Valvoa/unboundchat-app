// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_diagnostics.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_engine.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_provider.dart';

final _epoch = StateProvider<int>((ref) => 0);

class _Engine extends Fake implements ScheduleEngine {
  bool dead = false;
  int starts = 0;
  int stops = 0;
  int fires = 0;
  final jobs = StreamController<List<CronJobView>>.broadcast();

  @override
  Future<void> start() async {
    if (dead) throw StateError('disposed schedule graph');
    starts++;
  }

  @override
  Future<void> stop() async => stops++;
  @override
  Future<void> runDue({required ScheduleRunTrigger trigger}) async {
    if (dead) throw StateError('disposed schedule graph');
    fires++;
  }

  @override
  Future<Map<String, Object?>> manage(
    CronJobCommand command, {
    required RuntimeTurnScope origin,
  }) async => {};
  @override
  Stream<List<CronJobView>> watchJobs() => jobs.stream;
}

void main() {
  test('initial refused graph does not poison the stable adapter', () async {
    final next = _Engine();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final container = ProviderContainer(
      retry: (count, error) => null,
      overrides: [
        runtimeScheduleGraphProvider.overrideWithValue(
          AsyncError<ScheduleEngine>(
            const LocalDataWorkAdmissionException(),
            StackTrace.current,
          ),
        ),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await next.jobs.close();
    });
    final keep = container.listen(runtimeScheduleEngineProvider, (_, _) {});
    addTearDown(keep.close);
    final engine = await container.read(runtimeScheduleEngineProvider.future);
    await expectLater(
      engine.runDue(trigger: ScheduleRunTrigger.androidWorker),
      throwsA(
        predicate<Object>(
          (error) =>
              scheduleUnderlyingError(error) is LocalDataWorkAdmissionException,
        ),
      ),
    );
    container.updateOverrides([
      runtimeScheduleGraphProvider.overrideWithValue(
        AsyncData<ScheduleEngine>(next),
      ),
    ]);
    await container.pump();
    await engine.runDue(trigger: ScheduleRunTrigger.androidWorker);
    expect(next.fires, 1);
    expect(
      container.read(runtimeScheduleEngineProvider).requireValue,
      same(engine),
    );
    expect(
      logs.where((line) => line.contains('agent.runtime_cron_tick.failed')),
      isEmpty,
    );
  });

  for (final started in [false, true]) {
    test(
      'cached schedule engine follows replacement, started=$started',
      () async {
        final first = _Engine();
        final next = _Engine();
        final container = ProviderContainer(
          retry: (count, error) => null,
          overrides: [
            runtimeScheduleGraphProvider.overrideWith((ref) async {
              final engine = ref.watch(_epoch) == 0 ? first : next;
              ref.onDispose(() => engine.dead = true);
              return engine;
            }),
          ],
        );
        addTearDown(() async {
          container.dispose();
          await first.jobs.close();
          await next.jobs.close();
        });
        // The home shell holds this subscription for background scheduling.
        // Rebuilds must reach the adapter without an explicit graph read.
        final keep = container.listen(runtimeScheduleEngineProvider, (_, _) {});
        addTearDown(keep.close);
        final engine = await container.read(
          runtimeScheduleEngineProvider.future,
        );
        if (started) await engine.start();
        final seen = <List<CronJobView>>[];
        final subscription = engine.watchJobs().listen(seen.add);
        addTearDown(subscription.cancel);
        await Future<void>.delayed(const Duration(milliseconds: 5));
        first.jobs.add([]);
        await Future<void>.delayed(const Duration(milliseconds: 5));
        expect(seen.length, 1);
        container.read(_epoch.notifier).state++;
        await container.pump();
        if (started) {
          for (var i = 0; i < 20 && next.starts == 0; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          expect(
            next.starts,
            1,
            reason: 'Foreground timer must restart without a wake call',
          );
        }
        await engine.runDue(trigger: ScheduleRunTrigger.appResume);
        expect(next.fires, 1);
        expect(first.fires, 0);
        await Future<void>.delayed(const Duration(milliseconds: 5));
        first.jobs.add([]);
        next.jobs.add([]);
        await Future<void>.delayed(const Duration(milliseconds: 5));
        expect(
          seen.length,
          2,
          reason: 'Only the current graph may feed the jobs UI',
        );
        expect(
          container.read(runtimeScheduleEngineProvider).requireValue,
          same(engine),
        );
        if (started) {
          expect(first.stops, 1);
          expect(next.starts, 1);
        } else {
          expect(first.stops, 0);
          expect(next.starts, 0);
        }
        await engine.stop();
        // runDue owns one-shot work even when no foreground timer started.
        // Stop must reach and drain that current graph in either mode.
        expect(next.stops, 1);
      },
    );
  }
}
