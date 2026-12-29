// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';

String _fixtureTimestamp(DateTime value) {
  // Offset-free local wall time is ambiguous during the autumn clock change.
  // Seed the same explicit-offset format that the production logger writes.
  final millisecondPrecision = DateTime.fromMillisecondsSinceEpoch(
    value.millisecondsSinceEpoch,
    isUtc: true,
  );
  return millisecondPrecision
      .toIso8601String()
      .replaceFirst('T', ' ')
      .replaceFirst('Z', '+00:00');
}

/// Positive half of the logging contract: an entry must carry enough detail to
/// diagnose the failure it describes.
///
/// This file is the direct counterweight to commit `b38eb612`
/// ("security: harden sensitive diagnostics"), which stripped the message and
/// stack trace from every sink. That change was pinned by tests asserting the
/// *absence* of diagnostic content, so the regression was invisible: a sync
/// failure could not be diagnosed from an exported log because every message
/// body was blank.
///
/// The privacy guarantee now lives in `app_logger_leak_canary_test.dart`,
/// which proves secrets never reach a sink. The two files must be read
/// together — neither alone expresses the contract.
void main() {
  Future<AppLogger> loggerInTempDir() async {
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-diagnostics-log-',
    );
    addTearDown(() async {
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });
    final file = File('${directory.path}/app_logs.txt');
    await file.create();
    return AppLogger.forTesting(logFile: file);
  }

  test('defaults keep every subsystem at info and retain for seven days', () {
    const settings = LogSettings();

    expect(settings.loggingEnabled, isTrue);
    expect(settings.essentialEnabled, isTrue);
    expect(settings.retentionPeriod, LogRetentionPeriod.sevenDays);

    // The regression this guards: `essential` used to map to
    // {LogCategory.general} alone, so a stock install discarded sync, api,
    // chat, backup and agent entries below error level.
    for (final category in LogCategory.values) {
      expect(
        settings.shouldLog(category, LogLevel.info),
        isTrue,
        reason: '$category must be logged at info by default',
      );
      expect(
        settings.shouldLog(category, LogLevel.warning),
        isTrue,
        reason: '$category must be logged at warning by default',
      );
      expect(
        settings.shouldLog(category, LogLevel.error),
        isTrue,
        reason: '$category must be logged at error by default',
      );
    }

    // Troubleshooting is local by default; other debug groups stay off.
    expect(settings.shouldLog(LogCategory.sync, LogLevel.debug), isTrue);
    expect(settings.shouldLog(null, LogLevel.debug), isFalse);
  });

  test('disabled logging retains errors from every category only', () {
    const settings = LogSettings(loggingEnabled: false);
    final categories = <LogCategory?>[null, ...LogCategory.values];

    for (final category in categories) {
      expect(
        settings.shouldLog(category, LogLevel.error),
        isTrue,
        reason: '$category errors must survive the master logging toggle',
      );
      expect(settings.shouldLog(category, LogLevel.warning), isFalse);
      expect(settings.shouldLog(category, LogLevel.info), isFalse);
      expect(settings.shouldLog(category, LogLevel.debug), isFalse);
    }
  });

  test('an error entry carries the log message, error type, and stack', () {
    final lines = <String>[];
    final logger = AppLogger.instance;
    logger.installSessionSink(lines.add);
    addTearDown(logger.clearSessionSink);

    logger.error(
      'Sync: pull failed op=pull_conversations attempt=2 applied=31 failed=19',
      StateError('Failed to pull conversations: type=HW category=schema'),
      StackTrace.fromString(
        '#0 SyncPipeline._applyBatch (package:unboundchat/x.dart:412:7)\n'
        '#1 SyncService.pull (package:unboundchat/y.dart:188:12)',
      ),
      LogCategory.sync,
    );

    final output = lines.join('\n');
    expect(output, contains('[SYNC]'));
    expect(output, contains('Sync: pull failed'));
    expect(output, contains('op=pull_conversations'));
    expect(output, contains('attempt=2'));
    expect(output, contains('applied=31'));
    expect(output, contains('failed=19'));
    expect(output, contains('Error type: StateError'));
    expect(output, isNot(contains('  Error:')));
    expect(output, isNot(contains('Failed to pull conversations')));
    expect(output, contains('Stack:'));
    expect(output, contains('SyncPipeline._applyBatch'));
    expect(output, contains('412:7'));
  });

  test('a warning entry keeps its message and error type', () {
    final lines = <String>[];
    final logger = AppLogger.instance;
    logger.installSessionSink(lines.add);
    addTearDown(logger.clearSessionSink);

    logger.warning(
      'TTS: native callback error engine=android voice=default',
      error: ArgumentError('unsupported sample rate 96000'),
      category: LogCategory.api,
    );

    final output = lines.join('\n');
    expect(output, contains('[API]'));
    expect(output, contains('TTS: native callback error'));
    expect(output, contains('engine=android'));
    expect(output, contains('Error type: ArgumentError'));
    expect(output, isNot(contains('unsupported sample rate 96000')));
  });

  test('entries reach the durable file, not just the session sink', () async {
    final logger = await loggerInTempDir();

    logger.error(
      'Backup: upload rejected stage=commit attempt=3',
      const FileSystemException('quota exceeded'),
    );
    await logger.waitForPendingWrites();

    final contents = await File(
      (await logger.getLogFilePath())!,
    ).readAsString();
    expect(contents, contains('Backup: upload rejected'));
    expect(contents, contains('stage=commit'));
    expect(contents, contains('Error type: FileSystemException'));
    expect(contents, isNot(contains('quota exceeded')));
  });

  test('long log messages are bounded and error text is omitted', () async {
    final logger = await loggerInTempDir();
    final huge = List.filled(4000, 'A').join();

    logger.error('overflow $huge', StateError(huge));
    await logger.waitForPendingWrites();

    final contents = await File(
      (await logger.getLogFilePath())!,
    ).readAsString();
    // The leading, diagnostically useful part survives...
    expect(contents, contains('overflow AAAA'));
    // ...and the rest is accounted for rather than silently lost.
    expect(contents, contains('(truncated'));
    expect(contents.length, lessThan(4000));
    expect(contents, contains('Error type: StateError'));
    expect(contents, isNot(contains('  Error:')));
  });

  test('a multi-line message cannot forge a second log entry', () async {
    final logger = await loggerInTempDir();

    logger.info(
      'legit start\n[2026-07-25 12:00:00.000] ERROR   [SYNC] forged entry',
    );
    await logger.waitForPendingWrites();

    final contents = await File(
      (await logger.getLogFilePath())!,
    ).readAsString();
    // Exactly one entry prefix, despite the embedded newline + timestamp.
    expect(RegExp(r'^\[', multiLine: true).allMatches(contents).length, 1);
  });

  test('stack frames are capped so one error cannot flood the file', () async {
    final logger = await loggerInTempDir();
    final deep = List.generate(
      500,
      (i) => '#$i Frame$i (package:unboundchat/f$i.dart:$i:1)',
    ).join('\n');

    logger.error(
      'deep recursion',
      StateError('boom'),
      StackTrace.fromString(deep),
    );
    await logger.waitForPendingWrites();

    final contents = await File(
      (await logger.getLogFilePath())!,
    ).readAsString();
    expect(contents, contains('#0 Frame0'));
    expect(contents, contains('more frames)'));
    expect(contents, isNot(contains('#499 Frame499')));
  });

  test('the metadata-only projection still strips every free-text channel', () {
    const secret = 'PRIVATE_SUPPORT_LOG_CONTENT';
    const path = '/home/private-user/project/lib/private.dart';
    const content =
        '[2026-07-19 12:00:00.000] ERROR   [API] $secret\n'
        '  Error type: StateError\n'
        '  Error: $secret\n'
        '  Stack: #0 privateFunction ($path:10:2)\n'
        '[2026-07-19 12:00:01.000] INFO    [CHAT] $secret\n'
        'malformed $secret';

    final projected = AppLogger.projectSupportLogMetadata(content);

    // Byte-identical to the pre-existing contract: this is what a user who
    // chooses "Metadata only" still gets, unchanged by the new detail.
    expect(
      projected,
      '[2026-07-19 12:00:00.000] ERROR [API] errorType=StateError\n'
      '[2026-07-19 12:00:01.000] INFO [CHAT]',
    );
    expect(projected, isNot(contains(secret)));
    expect(projected, isNot(contains(path)));
  });

  test('recovery diagnostics keep their bounded schema', () async {
    final logger = await loggerInTempDir();

    logger.event(
      LogEvents.recoveryLegacyGuestImportFailed,
      fields: recoveryCheckpointFields(
        operation: RecoveryDiagnosticOperation.legacyGuestImport,
        stage: 'replacingDatabaseFile',
        status: RecoveryDiagnosticStatus.failed,
        elapsed: const Duration(milliseconds: 12345),
        count: 5000,
        error: StateError('PRIVATE_RECOVERY_ERROR'),
      ),
      releaseVisible: true,
    );
    await logger.waitForPendingWrites();
    await File((await logger.getLogFilePath())!).writeAsString(
      '[2026-07-29 00:00:00.000] ERROR   [RECOVERY] '
      'operation=legacy_guest_import stage=replacing_database_file '
      'status=failed elapsedMs=12345 count=5000 errorCode=StateError\n',
      mode: FileMode.append,
      flush: true,
    );

    final contents = await File(
      (await logger.getLogFilePath())!,
    ).readAsString();
    expect(
      contents,
      contains(
        '[STORAGE] event=recovery.legacy_guest_import.failed '
        'operation=legacy_guest_import stage=replacing_database_file '
        'status=failed '
        'elapsedMs=12345 count=5000 errorCode=unknown_recovery',
      ),
    );
    expect(
      contents,
      contains(
        '[RECOVERY] operation=legacy_guest_import '
        'stage=replacing_database_file status=failed '
        'elapsedMs=12345 count=5000 errorCode=StateError',
      ),
    );
    // These are enum-bounded callers; they never carried free text and still
    // do not, even though the general path now does.
    expect(contents, isNot(contains('PRIVATE_RECOVERY_ERROR')));
  });

  test('sync diagnostics keep their bounded schema', () async {
    final logger = await loggerInTempDir();

    logger.event(
      LogEvents.syncAttachmentSyncFailed,
      fields: syncCheckpointFields(
        stage: 'primary_blob_download',
        status: SyncDiagnosticStatus.failed,
        elapsed: const Duration(milliseconds: 20001),
        completed: 1,
        total: 5,
        failed: 1,
        error: StateError('PRIVATE_ATTACHMENT_PATH'),
        errorCode: 'put_send_timeout',
      ),
      releaseVisible: true,
    );
    await logger.waitForPendingWrites();
    await File((await logger.getLogFilePath())!).writeAsString(
      '[2026-07-29 00:00:00.000] ERROR   [SYNC] '
      'operation=attachment_sync stage=primary_blob_download status=failed '
      'elapsedMs=20001 completed=1 total=5 failed=1 '
      'errorCode=put_send_timeout\n',
      mode: FileMode.append,
      flush: true,
    );

    final contents = await File(
      (await logger.getLogFilePath())!,
    ).readAsString();
    expect(
      contents,
      contains(
        '[SYNC] event=sync.attachment_sync.failed '
        'operation=attachment_sync stage=primary_blob_download status=failed '
        'elapsedMs=20001 completed=1 total=5 failed=1 '
        'errorCode=put_send_timeout',
      ),
    );
    expect(
      contents,
      contains(
        '[SYNC] operation=attachment_sync '
        'stage=primary_blob_download status=failed '
        'elapsedMs=20001 completed=1 total=5 failed=1 '
        'errorCode=put_send_timeout',
      ),
    );
    expect(contents, isNot(contains('PRIVATE_ATTACHMENT_PATH')));
  });

  test('clear is serialized with pending and subsequent writes', () async {
    final logger = await loggerInTempDir();

    logger.error('event before clear', StateError('before'));
    final clear = logger.clearLogs();
    logger.error('event after clear', ArgumentError('after'));

    await clear;
    await logger.waitForPendingWrites();

    final contents = await File(
      (await logger.getLogFilePath())!,
    ).readAsString();
    expect(contents, isNot(contains('event before clear')));
    expect(contents, contains('event after clear'));
    expect(contents, contains('ArgumentError'));
  });

  group('generational rotation', () {
    test('rolls into .1 instead of destroying the oldest half', () async {
      final directory = await Directory.systemTemp.createTemp(
        'unboundchat-rotation-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/app_logs.txt');
      await file.create();
      // Sized so 20 entries span two segments: one roll, nothing evicted.
      // (With a tighter cap the oldest entries age out of the generation
      // budget legitimately — that is bounded growth working, not data loss.)
      final logger = AppLogger.forTesting(logFile: file, maxLogSizeBytes: 1200);
      final padding = List.filled(80, 'x').join();

      for (var index = 0; index < 20; index++) {
        logger.error('bounded event $index $padding');
        await logger.waitForPendingWrites();
      }

      // The history that truncate-in-place would have destroyed still exists.
      expect(await File('${file.path}.1').exists(), isTrue);

      // Critically: the *earliest* events survive, which is exactly what
      // keeping-only-the-newest-half discarded. A failure's first symptom is
      // usually older than the error that finally surfaces it.
      //
      // Asserted through getLogContent() because that is what the viewer and
      // the export actually read — it must span every generation, or rotation
      // would still hide history from the user reporting the bug.
      final everything = await logger.getLogContent();
      expect(everything, contains('bounded event 0'));
      expect(everything, contains('bounded event 19'));
    });

    test('keeps at most the configured number of generations', () async {
      final directory = await Directory.systemTemp.createTemp(
        'unboundchat-rotation-cap-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/app_logs.txt');
      await file.create();
      final logger = AppLogger.forTesting(logFile: file, maxLogSizeBytes: 256);
      final padding = List.filled(80, 'x').join();

      for (var index = 0; index < 40; index++) {
        logger.error('rollover $index $padding');
        await logger.waitForPendingWrites();
      }

      expect(await File('${file.path}.1').exists(), isTrue);
      expect(await File('${file.path}.2').exists(), isTrue);
      expect(await File('${file.path}.3').exists(), isTrue);
      // Growth is bounded: three generations plus the active file, which at
      // the 5 MiB segment size is the 20 MiB total budget. No fourth
      // generation is ever retained.
      expect(await File('${file.path}.4').exists(), isFalse);
    });

    test(
      'dropping in-window data emits the degraded cleanup event with age',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'unboundchat-rotation-degraded-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final file = File('${directory.path}/app_logs.txt');
        final droppedAt = DateTime.now().subtract(const Duration(minutes: 5));
        // Seed the OLDEST generation — the one rotation deletes. With three
        // generations that is .3; seeding .2 would merely have it renamed and
        // nothing would be evicted, so the test would pass while asserting
        // nothing.
        await File('${file.path}.3').writeAsString(
          '[${_fixtureTimestamp(droppedAt)}] INFO    dropped_recent_entry\n',
        );
        await File('${file.path}.2').writeAsString(
          '[${_fixtureTimestamp(DateTime.now())}] INFO    generation_two\n',
        );
        await File('${file.path}.1').writeAsString(
          '[${_fixtureTimestamp(DateTime.now())}] INFO    generation_one\n',
        );
        await file.writeAsString(
          '[${_fixtureTimestamp(DateTime.now())}] INFO    active_entry '
          '${List.filled(512, 'x').join()}\n',
        );
        final logger = AppLogger.forTesting(
          logFile: file,
          maxLogSizeBytes: 256,
          initialized: false,
        );
        await logger.init();

        logger.error('trigger the size backstop');
        await logger.waitForPendingWrites();
        final history = await logger.getLogContent();

        final match = RegExp(
          r'event=storage\.log_cleanup\.degraded ageMs=(\d+)',
        ).firstMatch(history);
        expect(
          match,
          isNotNull,
          reason: 'deleting recent history must not remain silent',
        );
        final ageMs = int.parse(match!.group(1)!);
        expect(ageMs, greaterThan(const Duration(minutes: 4).inMilliseconds));
        expect(ageMs, lessThan(const Duration(minutes: 6).inMilliseconds));
      },
    );
  });
}
