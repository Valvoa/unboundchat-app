// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

import '../../bench/_harness/bench_task.dart';
import '../../bench/_harness/fake_notifications.dart';
import '../../bench/tasks/device_parity_tasks.dart';

void main() {
  test('device parity has 28 distinct, machine-scored tasks', () {
    expect(deviceParityTasks, hasLength(28));
    expect(deviceParityTasks.map((task) => task.id).toSet(), hasLength(28));
    expect(
      deviceParityTasks.every(
        (task) =>
            task.family == BenchFamily.deviceParity &&
            task.checks.isNotEmpty &&
            task.judgeCriteria.isNotEmpty,
      ),
      isTrue,
    );
    expect(deviceParityTasks.where((task) => task.requiresBrowser).length, 12);
  });

  test('reminder scorer checks the Zagreb wall clock and next day', () async {
    tz_data.initializeTimeZones();
    final zone = tz.getLocation('Europe/Zagreb');
    final now = tz.TZDateTime.from(DateTime.now(), zone);
    final tomorrow = tz.TZDateTime(zone, now.year, now.month, now.day + 1, 9);
    BenchObservation observation(tz.TZDateTime time) => BenchObservation(
      answer: '',
      iterations: 0,
      artifacts: const [],
      tokenLedger: const [],
      runRecall: (_) async => '',
      notifications: [
        BenchScheduledNotification(
          title: 'Review the draft',
          body: '',
          time: time,
        ),
      ],
    );
    const check = ReminderAtLocalTime('Review the draft', 9, 0);
    expect((await check.evaluate(observation(tomorrow))).passed, isTrue);
    expect(
      (await check.evaluate(
        observation(tomorrow.add(const Duration(hours: 1))),
      )).passed,
      isFalse,
    );
  });

  test('task scorer checks the saved due instant in Zagreb', () async {
    tz_data.initializeTimeZones();
    final zone = tz.getLocation('Europe/Zagreb');
    final now = tz.TZDateTime.now(zone);
    final tomorrow = tz.TZDateTime(zone, now.year, now.month, now.day + 1, 17);
    BenchObservation observation(tz.TZDateTime time) => BenchObservation(
      answer: '',
      iterations: 0,
      artifacts: const [],
      tokenLedger: const [],
      runRecall: (_) async => '',
      tasks: [
        {'title': 'Send the invoice', 'due_at': time.toUtc().toIso8601String()},
      ],
    );
    const check = TaskDueAtLocalTime('Send the invoice', 17, 0);
    expect((await check.evaluate(observation(tomorrow))).passed, isTrue);
    expect(
      (await check.evaluate(
        observation(tomorrow.add(const Duration(hours: 1))),
      )).passed,
      isFalse,
    );
  });
}
