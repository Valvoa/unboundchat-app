// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_cleanup_service.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';

String _fixtureTimestamp(DateTime value) {
  final millisecondPrecision = DateTime(
    value.year,
    value.month,
    value.day,
    value.hour,
    value.minute,
    value.second,
    value.millisecond,
  );
  return millisecondPrecision.toIso8601String().replaceFirst('T', ' ');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'log_retention_period': LogRetentionPeriod.sevenDays.index,
    });
  });

  test('seven days is the shared settings and cleanup default', () async {
    SharedPreferences.setMockInitialValues({});
    const settings = LogSettings();

    expect(LogRetentionPeriod.defaultPeriod, LogRetentionPeriod.sevenDays);
    expect(settings.retentionPeriod, LogRetentionPeriod.defaultPeriod);

    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-log-cleanup-default-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/app_logs.txt');
    final now = DateTime.now();
    await file.writeAsString(
      '[${_fixtureTimestamp(now.subtract(const Duration(days: 8)))}] '
      'INFO    expired_by_default\n'
      '[${_fixtureTimestamp(now.subtract(const Duration(days: 6)))}] '
      'INFO    retained_by_default\n',
    );
    final logger = AppLogger.forTesting(logFile: file);
    expect(logger.settings.retentionPeriod, settings.retentionPeriod);

    final removed = await LogCleanupService(logger: logger).runCleanup();

    expect(removed, 1);
    final contents = await file.readAsString();
    expect(contents, isNot(contains('expired_by_default')));
    expect(contents, contains('retained_by_default'));
  });

  test(
    'retention cleanup removes expired entries and preserves recent ones',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'unboundchat-log-cleanup-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/app_logs.txt');
      await file.writeAsString(
        '[2000-01-01 00:00:00.000] ERROR   [API]\n'
        '  Error type: StateError\n'
        '[2099-01-01 00:00:00.000] WARNING [SYNC]\n'
        '  Error type: TimeoutException\n',
      );
      final logger = AppLogger.forTesting(logFile: file);
      final cleanup = LogCleanupService(logger: logger);

      final removed = await cleanup.runCleanup();

      final contents = await file.readAsString();
      expect(removed, 1);
      expect(contents, isNot(contains('2000-01-01')));
      expect(contents, contains('2099-01-01'));
      expect(contents, contains('TimeoutException'));
    },
  );

  test('retention cleanup prunes expired entries from a generation', () async {
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-log-cleanup-generation-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final activeFile = File('${directory.path}/app_logs.txt');
    final generation = File('${activeFile.path}.1');
    await activeFile.writeAsString(
      '[2099-01-02 00:00:00.000] INFO    active_recent\n',
    );
    await generation.writeAsString(
      '[2000-01-01 00:00:00.000] INFO    generation_expired\n'
      '[2099-01-01 00:00:00.000] INFO    generation_recent\n',
    );
    final cleanup = LogCleanupService(
      logger: AppLogger.forTesting(logFile: activeFile),
    );

    final removed = await cleanup.runCleanup();

    expect(removed, 1);
    final contents = await generation.readAsString();
    expect(contents, isNot(contains('generation_expired')));
    expect(contents, contains('generation_recent'));
  });

  test('retention cleanup deletes a generation emptied by pruning', () async {
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-log-cleanup-empty-generation-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final activeFile = File('${directory.path}/app_logs.txt');
    final generation = File('${activeFile.path}.1');
    await activeFile.writeAsString(
      '[2099-01-01 00:00:00.000] INFO    active_recent\n',
    );
    await generation.writeAsString(
      '[2000-01-01 00:00:00.000] INFO    generation_expired\n',
    );
    final cleanup = LogCleanupService(
      logger: AppLogger.forTesting(logFile: activeFile),
    );

    final removed = await cleanup.runCleanup();

    expect(removed, 1);
    expect(await generation.exists(), isFalse);
  });

  test('stats aggregate active file and every rotation generation', () async {
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-log-stats-history-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final activeFile = File('${directory.path}/app_logs.txt');
    final generation1 = File('${activeFile.path}.1');
    final generation2 = File('${activeFile.path}.2');
    await generation2.writeAsString(
      '[2024-01-01 01:00:00.000] INFO    [GENERAL]\n'
      '  continuation\n'
      '[2024-01-02 01:00:00.000] WARNING [SYNC]\n',
    );
    await generation1.writeAsString(
      '[2024-02-01 01:00:00.000] ERROR   [API]\n',
    );
    await activeFile.writeAsString(
      '[2024-03-01 01:00:00.000] INFO    [STORAGE]\n'
      '[2024-04-01 01:00:00.000] ERROR   [SYNC]\n',
    );
    final logger = AppLogger.forTesting(logFile: activeFile);
    final cleanup = LogCleanupService(logger: logger);

    final stats = await cleanup.getLogStats();

    final activeSize = await activeFile.length();
    final archivedSize =
        await generation1.length() + await generation2.length();
    expect(stats.fileSize, activeSize + archivedSize);
    expect(stats.entryCount, 5);
    expect(stats.activeFileSize, activeSize);
    expect(stats.activeEntryCount, 2);
    expect(stats.archivedFileSize, archivedSize);
    expect(stats.archivedEntryCount, 3);
    expect(stats.archivedFileCount, 2);
    expect(stats.oldestEntry, DateTime(2024, 1, 1, 1));
    expect(stats.newestEntry, DateTime(2024, 4, 1, 1));
  });

  test('single-file stats have an empty archived breakdown', () async {
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-log-stats-active-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final activeFile = File('${directory.path}/app_logs.txt');
    await activeFile.writeAsString(
      '[2024-05-01 12:30:00.000] INFO    [GENERAL]\n',
    );
    final logger = AppLogger.forTesting(logFile: activeFile);
    final cleanup = LogCleanupService(logger: logger);

    final stats = await cleanup.getLogStats();

    final activeSize = await activeFile.length();
    expect(stats.fileSize, activeSize);
    expect(stats.entryCount, 1);
    expect(stats.activeFileSize, activeSize);
    expect(stats.activeEntryCount, 1);
    expect(stats.archivedFileSize, 0);
    expect(stats.archivedEntryCount, 0);
    expect(stats.archivedFileCount, 0);
    expect(stats.oldestEntry, DateTime(2024, 5, 1, 12, 30));
    expect(stats.newestEntry, DateTime(2024, 5, 1, 12, 30));
  });

  test('stats and cleanup of a multi-MiB history keep exact results', () async {
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-log-cleanup-large-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final activeFile = File('${directory.path}/app_logs.txt');
    final generation = File('${activeFile.path}.1');
    const entriesPerFile = 32000;
    final padding = 'x' * 120;
    final oldBase = DateTime(2000, 1, 1);
    final recentBase = DateTime(2099, 1, 1);
    var removedExpected = 0;

    // Even indexes expire, odd ones stay, so every file ends with a kept
    // entry and its trailing newline survives the rewrite.
    Future<String> writeHistory(File file, int firstIndex) async {
      final written = StringBuffer();
      final kept = StringBuffer();
      for (var i = firstIndex; i < firstIndex + entriesPerFile; i++) {
        final expired = i.isEven;
        final date = (expired ? oldBase : recentBase).add(Duration(seconds: i));
        final entry =
            '[${_fixtureTimestamp(date)}] INFO    entry_$i $padding\n'
            '  continuation_a_$i $padding\n'
            '  continuation_b_$i\n';
        written.write(entry);
        if (expired) {
          removedExpected++;
        } else {
          kept.write(entry);
        }
      }
      await file.writeAsString(written.toString());
      return kept.toString();
    }

    final generationKept = await writeHistory(generation, 0);
    final activeKept = await writeHistory(activeFile, entriesPerFile);
    final totalSize = await generation.length() + await activeFile.length();
    expect(totalSize, greaterThan(20 * 1024 * 1024));
    final cleanup = LogCleanupService(
      logger: AppLogger.forTesting(logFile: activeFile),
    );

    final stats = await cleanup.getLogStats();

    expect(stats.fileSize, totalSize);
    expect(stats.entryCount, 2 * entriesPerFile);
    expect(stats.activeEntryCount, entriesPerFile);
    expect(stats.archivedEntryCount, entriesPerFile);
    expect(stats.archivedFileCount, 1);
    expect(stats.oldestEntry, oldBase);
    expect(
      stats.newestEntry,
      recentBase.add(const Duration(seconds: 2 * entriesPerFile - 1)),
    );

    final removed = await cleanup.runCleanup();

    expect(removed, removedExpected);
    expect(await generation.readAsString(), generationKept);
    expect(await activeFile.readAsString(), activeKept);
  });

  test('reading stats is idempotent and does not modify log files', () async {
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-log-stats-idempotent-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final activeFile = File('${directory.path}/app_logs.txt');
    final generation1 = File('${activeFile.path}.1');
    final generation2 = File('${activeFile.path}.2');
    final files = [activeFile, generation1, generation2];
    await activeFile.writeAsString(
      '[2024-06-03 00:00:00.000] INFO    [GENERAL]\n',
    );
    await generation1.writeAsString(
      '[2024-06-02 00:00:00.000] INFO    [GENERAL]\n',
    );
    await generation2.writeAsString(
      '[2024-06-01 00:00:00.000] INFO    [GENERAL]\n',
    );
    final beforeContents = <String, List<int>>{
      for (final file in files) file.path: await file.readAsBytes(),
    };
    final beforeModified = <String, DateTime>{
      for (final file in files) file.path: await file.lastModified(),
    };
    final logger = AppLogger.forTesting(logFile: activeFile);
    final cleanup = LogCleanupService(logger: logger);

    final first = await cleanup.getLogStats();
    final second = await cleanup.getLogStats();

    expect(second.fileSize, first.fileSize);
    expect(second.entryCount, first.entryCount);
    expect(second.activeFileSize, first.activeFileSize);
    expect(second.activeEntryCount, first.activeEntryCount);
    expect(second.archivedFileSize, first.archivedFileSize);
    expect(second.archivedEntryCount, first.archivedEntryCount);
    expect(second.archivedFileCount, first.archivedFileCount);
    expect(second.oldestEntry, first.oldestEntry);
    expect(second.newestEntry, first.newestEntry);
    for (final file in files) {
      expect(await file.readAsBytes(), beforeContents[file.path]);
      expect(await file.lastModified(), beforeModified[file.path]);
    }
  });
}
