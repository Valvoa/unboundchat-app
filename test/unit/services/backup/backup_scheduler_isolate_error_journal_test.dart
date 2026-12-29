// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/backup/backup_scheduler.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

final class _FakeMobileBackupWorkManager implements MobileBackupWorkManager {
  var initializeCount = 0;

  @override
  Future<void> initialize() async {
    initializeCount++;
  }

  @override
  Future<void> registerPeriodicTask({
    required String uniqueName,
    required Duration frequency,
    required Duration initialDelay,
    required String preferenceKey,
    required bool wifiOnly,
  }) async {}

  @override
  Future<void> cancelByUniqueName(String uniqueName) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() {
    AppLogger.instance.clearSessionSink();
  });

  for (final timeout in [false, true]) {
    test(
      'worker diagnostics survive the journal and export; timeout=$timeout',
      () async {
        final prefs = await SharedPreferences.getInstance();
        await BackupIsolateErrorJournal(prefs).append(
          taskName: 'dispatcher_observer',
          phase: BackupIsolateErrorPhase.dispatcherUncaught,
          error: timeout
              ? TimeoutException('private-failure-content')
              : StateError('private-failure-content'),
        );
        expect(
          prefs.getString(BackupIsolateErrorJournal.preferenceKey),
          isNot(contains('private-failure-content')),
        );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        await MobileBackupScheduler(
          workManager: _FakeMobileBackupWorkManager(),
        ).initialize();
        final expectedEvent = timeout
            ? 'backup.async_operation.timed_out'
            : 'backup.isolate_task.failed';
        final events = lines
            .where((line) => line.contains('event=$expectedEvent'))
            .toList();
        expect(events, hasLength(1));
        expect(events.single, contains('taskName=dispatcher_observer'));
        expect(events.single, contains('messageOmitted=true'));
        expect(events.single, isNot(contains(' message=')));
        expect(
          events.single,
          contains(timeout ? 'errorCode=timeout' : 'errorCode=unknown_backup'),
        );
        expect(lines.join(), isNot(contains('private-failure-content')));
      },
    );
  }

  test('journal caps at 20 entries and drops the oldest records', () async {
    final prefs = await SharedPreferences.getInstance();
    final journal = BackupIsolateErrorJournal(prefs);
    final start = DateTime.utc(2026, 7, 30);

    for (var index = 0; index < 23; index++) {
      await journal.append(
        taskName: 'task-$index',
        phase: BackupIsolateErrorPhase.taskFailed,
        error: StateError('failure-$index'),
        occurredAt: start.add(Duration(minutes: index)),
      );
    }

    final raw = prefs.getString(BackupIsolateErrorJournal.preferenceKey);
    final entries = jsonDecode(raw!) as List<dynamic>;
    expect(entries, hasLength(BackupIsolateErrorJournal.maxEntries));
    expect((entries.first as Map<String, dynamic>)['task'], 'task-3');
    expect((entries.last as Map<String, dynamic>)['task'], 'task-22');
  });

  test(
    'journal stores runtime type and code without exception prose',
    () async {
      final prefs = await SharedPreferences.getInstance();
      final journal = BackupIsolateErrorJournal(prefs);
      final longMessage =
          'Bearer abcdefghijklmnopqrstuvwxyz0123456789\n'
          'failed at /home/fake-person/private.txt for fake@example.com '
          '${'detail ' * 80}';

      await journal.append(
        taskName: 'backup\nworker',
        phase: BackupIsolateErrorPhase.dispatcherUncaught,
        error: StateError(longMessage),
        occurredAt: DateTime.utc(2026, 7, 30, 12),
      );

      final entries =
          jsonDecode(prefs.getString(BackupIsolateErrorJournal.preferenceKey)!)
              as List<dynamic>;
      final entry = entries.single as Map<String, dynamic>;
      expect(entry, isNot(contains('message')));
      expect(entry['errorRuntimeType'], 'StateError');
      expect(entry['errorCode'], 'unknown_backup');
      final raw = jsonEncode(entry);
      for (final content in [
        'Bearer',
        'abcdefghijklmnopqrstuvwxyz0123456789',
        '/home/fake-person/private.txt',
        'fake@example.com',
        'failed at',
        'detail',
      ]) {
        expect(raw, isNot(contains(content)));
      }
      expect(entry['task'], 'backup worker');
    },
  );

  test('take reports corrupt JSON and clears it before throwing', () async {
    SharedPreferences.setMockInitialValues({
      BackupIsolateErrorJournal.preferenceKey: '{not-json',
    });
    final prefs = await SharedPreferences.getInstance();

    await expectLater(
      BackupIsolateErrorJournal(prefs).take(),
      throwsA(
        isA<BackupIsolateJournalFormatException>().having(
          (error) => error.reason,
          'reason',
          BackupIsolateJournalFailureReason.invalidJson,
        ),
      ),
    );
    expect(prefs.containsKey(BackupIsolateErrorJournal.preferenceKey), isFalse);
  });

  test(
    'rewriting a legacy journal drops its retained exception prose',
    () async {
      SharedPreferences.setMockInitialValues({
        BackupIsolateErrorJournal.preferenceKey: jsonEncode([
          {
            'timestamp': DateTime.utc(2026, 7, 30).toIso8601String(),
            'task': 'backup',
            'phase': 'task_failed',
            'errorType': 'unknown_backup',
            'message': 'failed at /home/fake/private.txt for fake@example.com',
          },
        ]),
      });
      final prefs = await SharedPreferences.getInstance();
      final journal = BackupIsolateErrorJournal(prefs);
      await journal.append(
        taskName: 'backup',
        phase: BackupIsolateErrorPhase.taskFailed,
        error: TimeoutException('private timeout prose'),
      );
      final raw = prefs.getString(BackupIsolateErrorJournal.preferenceKey)!;
      for (final content in [
        'message',
        '/home/fake',
        'fake@example.com',
        'prose',
      ]) {
        expect(raw, isNot(contains(content)));
      }
      final records = await journal.take();
      expect(records, hasLength(2));
      expect(records.first.errorCode, 'unknown_backup');
      expect(records.first.errorRuntimeType, 'ApplicationError');
      expect(records.last.errorCode, 'timeout');
      expect(records.last.errorRuntimeType, 'TimeoutException');
    },
  );

  test('mobile initialization drains records into structured events', () async {
    final prefs = await SharedPreferences.getInstance();
    final occurredAt = DateTime.utc(2026, 7, 30, 12, 34, 56);
    await BackupIsolateErrorJournal(prefs).append(
      taskName: 'unboundchat_scheduled_backup',
      phase: BackupIsolateErrorPhase.taskFailed,
      error: StateError('disk unavailable'),
      occurredAt: occurredAt,
    );
    final emittedLines = <String>[];
    AppLogger.instance.installSessionSink(emittedLines.add);
    final workManager = _FakeMobileBackupWorkManager();

    await MobileBackupScheduler(workManager: workManager).initialize();

    expect(workManager.initializeCount, 1);
    expect(prefs.containsKey(BackupIsolateErrorJournal.preferenceKey), isFalse);
    final eventLines = emittedLines
        .where((line) => line.contains('event=backup.isolate_task.failed'))
        .toList();
    expect(eventLines, hasLength(1));
    expect(
      eventLines.single,
      contains('taskName=unboundchat_scheduled_backup'),
    );
    expect(eventLines.single, contains('phase=task_failed'));
    expect(eventLines.single, contains('isolateErrorType=unknown_backup'));
    expect(eventLines.single, contains('messageOmitted=true'));
    expect(eventLines.single, isNot(contains('disk_unavailable')));
    expect(eventLines.single, isNot(contains(' message=')));
    expect(
      eventLines.single,
      contains('occurredAtEpochMs=${occurredAt.millisecondsSinceEpoch}'),
    );

    await MobileBackupScheduler(
      workManager: _FakeMobileBackupWorkManager(),
    ).initialize();
    expect(
      emittedLines.where(
        (line) => line.contains('event=backup.isolate_task.failed'),
      ),
      hasLength(1),
    );
  });

  test(
    'mobile initialization logs one degraded event for corruption',
    () async {
      SharedPreferences.setMockInitialValues({
        BackupIsolateErrorJournal.preferenceKey: '{not-json',
      });
      final prefs = await SharedPreferences.getInstance();
      final emittedLines = <String>[];
      AppLogger.instance.installSessionSink(emittedLines.add);

      await MobileBackupScheduler(
        workManager: _FakeMobileBackupWorkManager(),
      ).initialize();

      expect(
        prefs.containsKey(BackupIsolateErrorJournal.preferenceKey),
        isFalse,
      );
      final eventLines = emittedLines
          .where(
            (line) =>
                line.contains('event=backup.isolate_error_journal.degraded'),
          )
          .toList();
      expect(eventLines, hasLength(1));
      expect(eventLines.single, contains('parseFailureReason=invalid_json'));
    },
  );
}
