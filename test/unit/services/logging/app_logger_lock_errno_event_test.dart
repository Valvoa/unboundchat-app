// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/storage/owned_file_lock.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'differing lock errno readings become one content-free storage event',
    () async {
      SharedPreferences.setMockInitialValues({});
      final root = await Directory.systemTemp.createTemp('lock-errno-log-');
      addTearDown(() => root.delete(recursive: true));
      final logFile = File('${root.path}/app_logs.txt')..createSync();
      final logger = AppLogger.forTesting(logFile: logFile);
      AppLogger.instanceForTesting = logger;
      addTearDown(() => AppLogger.instanceForTesting = null);
      OwnedFileLock.errnoReadingsReporter = null;
      addTearDown(() => OwnedFileLock.errnoReadingsReporter = null);
      final lines = <String>[];
      logger.installSessionSink(lines.add);
      addTearDown(logger.clearSessionSink);

      await logger.start();
      final installed = OwnedFileLock.errnoReadingsReporter;
      expect(installed, isNotNull);
      // A second start, as headless and foreground starts may both run,
      // keeps the one reporter.
      await logger.start();
      expect(identical(OwnedFileLock.errnoReadingsReporter, installed), isTrue);

      final lockFile = File('${root.path}/synthetic-secret-name.lock');
      final holder = (await OwnedFileLock.tryAcquire(lockFile))!;
      addTearDown(holder.close);
      // Only the worker isolate's first reading is replaced; the flock calls
      // and the warm retry's reading are real. The reporter is a static set
      // on this isolate only, so a logged line proves the readings crossed
      // back from the worker and were reported here.
      OwnedFileLock.errnoReadingForTesting = (attempt, reading) =>
          attempt == 0 ? 5 : reading;
      addTearDown(() => OwnedFileLock.errnoReadingForTesting = null);

      expect(await OwnedFileLock.tryAcquire(lockFile), isNull);
      final events = lines
          .where((l) => l.contains('event=storage.owned_file_lock_errno'))
          .toList();
      expect(events, hasLength(1));
      expect(
        events.single,
        allOf(
          contains('firstErrno=5'),
          contains('secondErrno=11'),
          contains('platform=linux'),
          contains('runtime=jit'),
          isNot(contains('synthetic-secret-name')),
          isNot(contains(root.path)),
        ),
      );
    },
    skip: Platform.isLinux ? false : 'Linux errno values',
  );
}
