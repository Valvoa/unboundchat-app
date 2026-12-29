// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:unboundchat/core/storage/owned_file_lock.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

Future<bool> _probe(String path) => Isolate.run(() async {
  final owner = await OwnedFileLock.tryAcquire(File(path));
  if (owner == null) return false;
  await owner.close();
  return true;
});

void main() {
  test(
    'history lock excludes isolates and processes across rotation',
    () async {
      final directory = await Directory.current.createTemp('build/history-os-');
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/app_logs.txt');
      await file.writeAsString('old history');
      final logger = AppLogger.forTesting(logFile: file);
      final lockPath = '${file.path}.lock';
      await logger.runSerializedLogHistoryOperation((active, _) async {
        expect(await _probe(lockPath), isFalse);
        await active.rename('${active.path}.1');
        await active.create();
        expect(await _probe(lockPath), isFalse);
        final child = await Process.run('dart', [
          'test/fixtures/owned_file_lock_child.dart',
          'probe',
          lockPath,
        ]);
        expect(child.exitCode, 73, reason: child.stderr.toString());
      });
      expect(await _probe(lockPath), isTrue);
    },
  );

  test('lock failure remains visible in exported diagnostics', () async {
    final directory = await Directory.current.createTemp(
      'build/history-error-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/app_logs.txt');
    await file.create();
    await Directory('${file.path}.lock').create();
    final logger = AppLogger.forTesting(logFile: file);
    final events = <String>[];
    logger.installSessionSink(events.add);
    logger.event(LogEvents.storageDiagnosticLogsClearOk);
    await logger.waitForPendingWrites();
    expect(
      events,
      contains(
        allOf(
          contains('event=storage.log_cleanup.degraded'),
          contains('errorType=FileSystemException'),
          contains('errorCode='),
        ),
      ),
    );
    events.clear();
    await expectLater(
      logger.getLogContent(),
      throwsA(isA<FileSystemException>()),
    );
    await logger.waitForPendingWrites();
    expect(
      events,
      contains(
        allOf(
          contains('event=storage.log_cleanup.degraded'),
          contains('errorType=FileSystemException'),
          contains('errorCode='),
        ),
      ),
    );
    await Directory('${file.path}.lock').delete();
    expect(
      await logger.getLogContent(),
      contains('event=storage.log_cleanup.degraded'),
    );
  });

  test(
    'independent loggers cannot mutate a history during a snapshot',
    () async {
      final directory = await Directory.current.createTemp(
        'build/history-lock-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/app_logs.txt');
      await file.writeAsString('retained diagnostic');
      final reader = AppLogger.forTesting(logFile: file);
      final writer = AppLogger.forTesting(logFile: file);
      final entered = Completer<void>();
      final release = Completer<void>();
      final snapshot = reader.runSerializedLogHistoryOperation((
        active,
        _,
      ) async {
        entered.complete();
        await release.future;
        return active.readAsString();
      });
      await entered.future;
      var cleared = false;
      final clear = writer.clearLogs().then((_) => cleared = true);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final overlapped = cleared;
      release.complete();
      final content = await snapshot;
      await clear;
      await writer.waitForPendingWrites();
      expect(overlapped, isFalse);
      expect(content, 'retained diagnostic');
    },
  );

  // A stalled synchronous close on the exit isolate would stop the drain's
  // own deadline timer; the process end frees a lock left to a worker.
  test(
    'exit drain releases the history lock off the exit isolate',
    () async {
      final directory = await Directory.current.createTemp(
        'build/history-exit-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/app_logs.txt');
      await file.create();
      final logger = AppLogger.forTesting(logFile: file);
      AppLogger.instanceForTesting = logger;
      addTearDown(() => AppLogger.instanceForTesting = null);
      await logger.runSerializedLogFileOperation((_) async {});
      var callerIsolateCloses = 0;
      OwnedFileLock.onCallerIsolateCloseForTesting = () =>
          callerIsolateCloses++;
      addTearDown(() => OwnedFileLock.onCallerIsolateCloseForTesting = null);

      logger.event(LogEvents.storageDiagnosticLogsClearOk);
      await SentryService.drainLocalLogsForExit();
      await logger.waitForPendingWrites();

      expect(callerIsolateCloses, 0);
      expect(
        await file.readAsString(),
        contains('event=${LogEvents.storageDiagnosticLogsClearOk.id}'),
      );
      expect(await _probe('${file.path}.lock'), isTrue);
    },
    skip: Platform.isWindows ? 'Unix descriptor release only' : false,
  );

  test('append refreshes active size after another logger appends', () async {
    final directory = await Directory.current.createTemp('build/history-size-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/app_logs.txt');
    await file.create();
    final writer = AppLogger.forTesting(logFile: file, maxLogSizeBytes: 1001);
    await writer.runSerializedLogFileOperation((_) async {});
    final other = AppLogger.forTesting(logFile: file);
    await other.runSerializedLogFileOperation(
      (active) => active.writeAsString('x' * 1000),
    );
    writer.event(LogEvents.storageDiagnosticLogsClearOk);
    await writer.waitForPendingWrites();
    expect(await File('${file.path}.1').readAsString(), 'x' * 1000);
  });
}
