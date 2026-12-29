// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/utils/log_ref.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_cleanup_service.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';

final _timestampPattern = RegExp(
  r'\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}(?:[+-]\d{2}:\d{2})?',
);

String _normalizeTimestamps(String value) {
  return value.replaceAll(_timestampPattern, '<timestamp>');
}

DateTime _parseEmittedTimestamp(String value) {
  return DateTime.parse(value.replaceFirst(' ', 'T'));
}

class _StackProducers with _StackProducerMixin {
  _StackProducers() : trace = StackTrace.current;
  _StackProducers.named() : trace = StackTrace.current;
  _StackProducers.inClosure() {
    trace = (() => StackTrace.current)();
  }
  _StackProducers._stored(this.trace);

  factory _StackProducers.fromFactory() =>
      _StackProducers._stored(StackTrace.current);

  late StackTrace trace;

  StackTrace get captured => StackTrace.current;

  set capture(bool _) => trace = StackTrace.current;

  StackTrace operator [](int _) => StackTrace.current;

  static StackTrace staticMethod() => StackTrace.current;
}

mixin _StackProducerMixin {
  StackTrace mixinMethod() => StackTrace.current;
}

extension on _StackProducers {
  StackTrace extensionMethod() => StackTrace.current;
}

Future<StackTrace> _captureAfterAwait() async {
  await Future<void>.value();
  return StackTrace.current;
}

Future<StackTrace> _captureInTimer() {
  final result = Completer<StackTrace>();
  Timer.run(() => result.complete(StackTrace.current));
  return result.future;
}

void main() {
  test('real Dart VM stack producers retain their native frames', () async {
    final directory = await Directory.systemTemp.createTemp('vm-stack-');
    addTearDown(() => directory.delete(recursive: true));
    final instance = _StackProducers();
    final traces = {
      'unnamed-constructor': instance.trace,
      'named-constructor': _StackProducers.named().trace,
      'factory': _StackProducers.fromFactory().trace,
      'constructor-closure': _StackProducers.inClosure().trace,
      'getter': instance.captured,
      'setter': (instance..capture = true).trace,
      'operator': instance[0],
      'static-method': _StackProducers.staticMethod(),
      'mixin-method': instance.mixinMethod(),
      'extension-method': instance.extensionMethod(),
      'after-await': await _captureAfterAwait(),
      'timer-callback': await _captureInTimer(),
    };
    final failures = <String>[];
    final vmFrame = RegExp(r'^#[0-9]+ +', multiLine: true);
    final constructorFrame = RegExp(r'^#[0-9]+ +new ', multiLine: true);
    final receipt = RegExp(r'\.\.\.\(([0-9]+) unrecognised stack lines\)');
    for (final MapEntry(key: producer, value: trace) in traces.entries) {
      final raw = trace.toString();
      expect(vmFrame.hasMatch(raw), isTrue, reason: producer);
      final file = await File('${directory.path}/$producer.txt').create();
      final logger = AppLogger.forTesting(logFile: file);
      logger.event(LogEvents.syncConflictResolveFailed, stackTrace: trace);
      await logger.waitForPendingWrites();
      final disk = await file.readAsString();
      expect(disk, contains('\n  Stack: #'), reason: producer);
      final rejected = receipt.firstMatch(disk);
      if (rejected != null) {
        final constructors = constructorFrame.allMatches(raw).length;
        failures.add(
          '$producer: ${rejected[1]} rejected, $constructors new rows '
          '(first frame: ${raw.split('\n').first})',
        );
      }
    }
    expect(failures, isEmpty);
  });

  test(
    'real VM stack frames survive classification, constructors included',
    () async {
      final directory = await Directory.systemTemp.createTemp('vm-witness-');
      addTearDown(() => directory.delete(recursive: true));
      // A timer callback keeps the real trace within the 32-frame entry cap.
      final captured = Completer<StackTrace>();
      Timer.run(() => captured.complete(_StackProducers.inClosure().trace));
      final trace = await captured.future;
      final frameRow = RegExp(r'^#[0-9]+ ');
      final rawFrames = [
        for (final line in const LineSplitter().convert('$trace'))
          if (frameRow.hasMatch(line.trim())) line.trim(),
      ];
      expect(rawFrames.length, inInclusiveRange(3, 32));
      expect(
        rawFrames,
        contains(matches(r'^#[0-9]+ +new _StackProducers\.inClosure \(')),
      );
      expect(rawFrames, contains(contains('<anonymous closure>')));

      final file = await File('${directory.path}/app_logs.txt').create();
      final logger = AppLogger.forTesting(logFile: file);
      logger.event(LogEvents.syncConflictResolveFailed, stackTrace: trace);
      await logger.waitForPendingWrites();
      final disk = await file.readAsString();
      final rows = disk
          .split('\n  Stack: ')
          .last
          .trimRight()
          .split('\n         ');
      // Redaction may rewrite a user path segment, never the frame number,
      // member or the file name with its source coordinates.
      String identity(String row) =>
          '${row.split(' (').first} @ ${row.split('/').last}';
      expect(rows, everyElement(isNot(startsWith('...('))));
      expect(
        rows.where(frameRow.hasMatch).map(identity).toList(),
        rawFrames.map(identity).toList(),
        reason:
            'Every real VM frame, the generative constructor and its closure '
            'included, keeps its number, member and coordinates in order.',
      );
    },
  );

  test('Windows drive file URI retains the frame with path redaction', () async {
    final directory = await Directory.systemTemp.createTemp('drive-stack-');
    addTearDown(() => directory.delete(recursive: true));
    final file = await File('${directory.path}/app_logs.txt').create();
    final logger = AppLogger.forTesting(logFile: file);

    logger.event(
      LogEvents.syncConflictResolveFailed,
      stackTrace: StackTrace.fromString(
        '#0 Example.run (file:///C:/Users/x/a.dart:3:3)',
      ),
    );
    final queuedBytes = queuedLogBytes(logger);
    await logger.waitForPendingWrites();

    final disk = await file.readAsString();
    expect(
      disk.split('\n').skip(1).join('\n'),
      '  Stack: #0 Example.run (file:///C:/Users/[USER_REDACTED]/a.dart:3:3)\n',
    );
    expect(queuedBytes, utf8.encode(disk).length);
  });

  test('mixed native stack drops prose and keeps whole frames', () async {
    final directory = await Directory.systemTemp.createTemp('native-stack-');
    addTearDown(() => directory.delete(recursive: true));
    final file = await File('${directory.path}/app_logs.txt').create();
    final logger = AppLogger.forTesting(logFile: file);
    const prose = 'invented stack prose';
    const first = '#0 Learner.run.<anonymous closure>';
    const marker = '<asynchronous suspension>';
    const second = '#1 Worker.finish (dart:async/future.dart:9:2)';

    logger.event(
      LogEvents.syncConflictResolveFailed,
      stackTrace: StackTrace.fromString(
        '$first (/home/fixture-user/example.dart:7:3)\n'
        '$prose\n$marker\n$second',
      ),
    );
    logger.event(
      LogEvents.syncEncryptionKeyFailed,
      stackTrace: StackTrace.fromString(prose),
    );
    final queuedBytes = queuedLogBytes(logger);
    await logger.waitForPendingWrites();

    final disk = await file.readAsString();
    expect(queuedBytes, utf8.encode(disk).length);
    final readback = await logger.getLogContent();
    for (final (output, location) in [
      (disk, '/home/[USER_REDACTED]/example.dart:7:3'),
      (readback, '[PATH_REDACTED]'),
    ]) {
      expect(output, isNot(contains(prose)));
      expect(
        output,
        matches(
          '\\[SYNC\\] event=sync\\.conflict_resolve\\.failed[^\\n]*\n'
          '${RegExp.escape('  Stack: $first ($location)\n'
          '         $marker\n'
          '         $second\n'
          '         ...(1 unrecognised stack lines)\n')}',
        ),
      );
      expect(output, contains('[SYNC] event=sync.encryption_key.failed'));
      expect(RegExp(r'\n  Stack: ').allMatches(output), hasLength(1));
    }
  });

  test('stack classification reuses the trimmed end offset', () async {
    final directory = await Directory.systemTemp.createTemp('stack-padding-');
    addTearDown(() => directory.delete(recursive: true));
    final file = await File('${directory.path}/app_logs.txt').create();
    final logger = AppLogger.forTesting(logFile: file);
    logger.event(
      LogEvents.syncConflictResolveFailed,
      stackTrace: StackTrace.fromString(
        '\uFEFFfixture-😀 #10 abs abc \u00A0\t\n'
        '\u00A0fixture-😀 #11 abs abc\t \uFEFF',
      ),
    );
    await logger.waitForPendingWrites();
    final output = await file.readAsString();
    expect(
      output.split('\n  Stack: ').last,
      '#10 abs abc <unknown>\n'
      '         ...(1 unrecognised stack lines)\n',
    );
  });

  test(
    'bare AOT address takes the location marker only when decoded whole',
    () async {
      final directory = await Directory.systemTemp.createTemp('stack-bare-');
      addTearDown(() => directory.delete(recursive: true));
      final file = await File('${directory.path}/app_logs.txt').create();
      final logger = AppLogger.forTesting(logFile: file);
      const mixedCase = '#00 abs 0000ABCD';
      const mixedCaseVirt = '#01 abs 0000abcd virt 00EF';
      const lowercase = '#02 abs 0000abcd unit 3 virt 00ef';
      const budgetPrefix = '#03 abs A';
      final atBudget = '$budgetPrefix${'a' * (512 - budgetPrefix.length)}';
      expect(atBudget.length, 512);
      logger.event(
        LogEvents.syncConflictResolveFailed,
        stackTrace: StackTrace.fromString(
          '$mixedCase \n'
          '$mixedCaseVirt \n'
          '$lowercase \n'
          '$atBudget ',
        ),
      );
      await logger.waitForPendingWrites();
      final output = await file.readAsString();
      expect(
        output.split('\n  Stack: ').last,
        '$mixedCase\n'
        '         $mixedCaseVirt\n'
        '         $lowercase <unknown>\n'
        '         $atBudget\n',
        reason:
            'The decoder reads only a lowercase address whole; any other '
            'bare address keeps its row unchanged, even at the budget.',
      );
    },
  );

  test('direct failed event omits a prose-only stack', () async {
    final directory = await Directory.systemTemp.createTemp('direct-stack-');
    addTearDown(() => directory.delete(recursive: true));
    final file = await File('${directory.path}/app_logs.txt').create();
    final logger = AppLogger.forTesting(logFile: file);

    logger.event(
      LogEvents.syncConflictResolveFailed,
      releaseVisible: true,
      stackTrace: StackTrace.fromString('invented direct stack prose'),
    );
    final queuedBytes = queuedLogBytes(logger);
    await logger.waitForPendingWrites();

    final disk = await file.readAsString();
    expect(queuedBytes, utf8.encode(disk).length);
    for (final output in [disk, await logger.getLogContent()]) {
      expect(
        _normalizeTimestamps(output).trimRight(),
        '[<timestamp>] ERROR   [SYNC] event=sync.conflict_resolve.failed',
      );
    }
  });

  test(
    'native AOT headers and rows survive mixed with unsupported lines',
    () async {
      final directory = await Directory.systemTemp.createTemp('aot-stack-');
      addTearDown(() => directory.delete(recursive: true));
      final file = await File('${directory.path}/app_logs.txt').create();
      final logger = AppLogger.forTesting(logFile: file);
      const nativeLines = [
        '*** *** *** *** *** *** *** *** *** *** *** *** *** *** *** ***',
        'pid: 123, tid: 456, name sample.ui',
        'os: android arch: arm64 comp: yes sim: no',
        "build_id: 'abcdef0123456789'",
        'isolate_dso_base: 123abc, vm_dso_base: 456def',
        'isolate_instructions: 123def, vm_instructions: 456abc',
        '#00 abs 0000000000123abc virt 0000000000000abc '
            '_kDartIsolateSnapshotInstructions+0xabc',
        '#01 abs 0000000000456def _kDartVmSnapshotInstructions+0xdef',
        "loading_unit: 3, build_id: '1234abcd', dso_base: 123, instructions: def",
        '#02 abs 0000000000123def unit 3 virt 0000000000000def <unknown>',
        '#3 Demo|Runner.[] (../src/demo.dart:21)',
        '#4 Demo.<<anonymous closure>_async_body> (file:///tmp/example.dart)',
      ];
      const unsupportedLines = [
        'packages/sample/demo.dart 21:3                         run',
        'at run (https://example.invalid/demo.js:21:3)',
        'run@https://example.invalid/demo.js:21:3',
        '#0 not a symbol (demo.dart:21:3)',
        '#0 Demo.run (demo.dart:21:3) trailing prose',
        '#4 abs 123 virt nope _kDartIsolateSnapshotInstructions+0xabc',
        '#5 abs 123 _kDartVmSnapshotInstructions+0xdef trailing prose',
        'pid: sample, tid: 456, name sample.ui',
        'pid: 123, tid: 456, name sample.ui trailing prose',
        'os: android arch: arm64 comp: maybe sim: no',
        "build_id: 'not-hex'",
        'isolate_dso_base: 123abc, vm_dso_base: nope',
        'isolate_instructions: 123def, vm_instructions: 456abc trailing prose',
      ];

      logger.event(
        LogEvents.syncConflictResolveFailed,
        stackTrace: StackTrace.fromString(
          [
            nativeLines.first,
            ...unsupportedLines,
            '',
            for (final line in nativeLines.skip(1)) '    $line',
          ].join('\n'),
        ),
      );
      await logger.waitForPendingWrites();

      final output = await file.readAsString();
      final stack = output.split('\n  Stack: ').last.trimRight();
      expect(stack.split('\n         '), [
        nativeLines.first,
        '#4 abs 123 <unknown>',
        '#5 abs 123 <unknown>',
        ...nativeLines.skip(1).take(5),
        '#00 abs 0000000000123abc virt 0000000000000abc '
            '[HIGH_ENTROPY_REDACTED]',
        '#01 abs 0000000000456def [HIGH_ENTROPY_REDACTED]',
        ...nativeLines.skip(8),
        '...(11 unrecognised stack lines)',
      ]);
    },
  );

  test(
    'mixed stack bounds frames and counts rejected lines beyond the cap',
    () async {
      final directory = await Directory.systemTemp.createTemp('bounded-stack-');
      addTearDown(() => directory.delete(recursive: true));
      final file = await File('${directory.path}/app_logs.txt').create();
      final logger = AppLogger.forTesting(logFile: file);
      final longFrame = '#0 Demo.${'x' * 600} (example.dart:1:1)';
      final frames = List.generate(
        33,
        (i) => '#${i + 1} Demo.run (example.dart:1:1)',
      );
      logger.event(
        LogEvents.syncConflictResolveFailed,
        stackTrace: StackTrace.fromString(
          [
            'invented first line',
            longFrame,
            ...frames,
            'invented last line',
          ].join('\n'),
        ),
      );
      await logger.waitForPendingWrites();

      final disk = await file.readAsString();
      final stack = disk.split('\n  Stack: ').last.trimRight();
      expect(stack.split('\n         '), [
        '${longFrame.substring(0, 512)} ...(truncated ${longFrame.length - 512} chars)',
        ...frames.take(31),
        '...(2 more frames)',
        '...(2 unrecognised stack lines)',
      ]);
    },
  );

  test(
    'SQL exception payload and forged frames stay out of durable logs',
    () async {
      final directory = await Directory('build').createTemp('sql-redaction-');
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/app_logs.txt');
      await file.create();
      final logger = AppLogger.forTesting(logFile: file);
      logger.event(
        LogEvents.syncConflictResolveFailed,
        error: StateError(
          'SqliteException(787): FOREIGN KEY constraint failed, '
          'Causing statement: INSERT INTO messages (content) VALUES (?), '
          'parameters: PRIVATE_SENTINEL\n'
          '#0 PRIVATE_SENTINEL (still message)\nmore PRIVATE_SENTINEL',
        ),
        stackTrace: StackTrace.fromString(
          '#0 SyncService.pull (package:unboundchat/services/sync.dart:42)',
        ),
        localErrorDetail: true,
      );
      await logger.waitForPendingWrites();
      final emitted = await file.readAsString();
      expect(emitted, contains('event=sync.conflict_resolve.failed'));
      expect(emitted, isNot(contains('PRIVATE_SENTINEL')));
      expect(emitted, contains('Error type: StateError'));
      expect(emitted, isNot(contains('  Error:')));
      expect(emitted, isNot(contains('Causing statement:')));
      expect(emitted, contains('Stack: #0 SyncService.pull'));
    },
  );

  test(
    'agent job exports preserve correlation and diagnosis without content',
    () {
      final lines = <String>[];
      final logger = AppLogger.instance;
      logger.installSessionSink(lines.add);
      addTearDown(logger.clearSessionSink);
      logger.event(
        LogEvents.agentRuntimeLearningJobFailed,
        fields: {
          'jobId': LogValue.count(42),
          'kind': LogValue.token('skill_review'),
          'reason': LogValue.token('model_failed'),
          'errorCode': LogValue.errorCode('agent_learning_review_failed'),
          'elapsedMs': LogValue.elapsed(const Duration(milliseconds: 123)),
          'privateField': LogValue.token('PRIVATE_JOB_CANARY'),
        },
      );
      final line = lines.single;
      expect(line, contains('event=agent.runtime_learning_job.failed'));
      expect(line, contains('jobId=42'));
      expect(line, contains('kind=skill_review'));
      expect(line, contains('reason=model_failed'));
      expect(line, contains('errorCode=agent_learning_review_failed'));
      expect(line, contains('elapsedMs=123'));
      expect(line, isNot(contains('PRIVATE_JOB_CANARY')));
    },
  );

  test('bounded log text caps redaction work before retaining the field', () {
    final input = List.filled(100000, 'A1').join();
    final stopwatch = Stopwatch()..start();

    final output = boundedLogTextForTesting(input, 512);

    stopwatch.stop();
    const suffix = ' ...(truncated 199488 chars)';
    expect(output, endsWith(suffix));
    expect(output.substring(0, output.length - suffix.length), hasLength(512));
    expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
  });

  test('emitted line format round-trips through existing parsers', () async {
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-log-format-contract-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/app_logs.txt');
    await file.create();
    final logger = AppLogger.forTesting(logFile: file);
    logger.updateSettings(const LogSettings(debugEnabled: true));

    logger.debug('debug shape');
    logger.info('info shape', category: LogCategory.storage);
    logger.warning('warning shape', category: LogCategory.chat);
    logger.error(
      'failed request',
      StateError('disk unavailable'),
      StackTrace.fromString(
        '#0 fail (/home/alice/app.dart:1:2)\n'
        '#1 main (package:app/main.dart:3:4)',
      ),
      LogCategory.api,
    );
    logger.event(
      LogEvents.syncPushTimedOut,
      fields: {
        'attempted': LogValue.count(2),
        'ref': LogValue.ref(
          LogRef.uuid('123e4567-e89b-42d3-a456-426614174000'),
        ),
      },
      error: TimeoutException('structured detail is not emitted'),
      localErrorDetail: true,
    );
    logger.info('credential sk-12345678', category: LogCategory.auth);
    await logger.waitForPendingWrites();
    // Historical structured lines are fixtures, not live emitter calls. Their
    // exact assertions below must remain pinned because already-collected
    // support logs still use both legacy shapes.
    await file.writeAsString(
      '[2099-07-29 23:59:59.998] INFO    [RECOVERY] '
      'operation=legacy_guest_import stage=read_database status=observed '
      'elapsedMs=12 count=3\n'
      '[2099-07-29 23:59:59.999] ERROR   [SYNC] '
      'operation=attachment_sync stage=primary_blob_download status=failed '
      'elapsedMs=8000 completed=1 total=2 failed=1 '
      'errorCode=put_timeout\n',
      mode: FileMode.append,
      flush: true,
    );

    final emitted = await file.readAsString();
    expect(
      _normalizeTimestamps(emitted),
      '[<timestamp>] INFO    [GENERAL] event=settings.logging_mode.observed '
      'phase=changed loggingEnabled=true essentialEnabled=true '
      'troubleshootingEnabled=true analyticsEnabled=false debugEnabled=true '
      'retention=seven_days\n'
      '[<timestamp>] DEBUG   debug shape\n'
      '[<timestamp>] INFO    [STORAGE] info shape\n'
      '[<timestamp>] WARNING [CHAT] warning shape\n'
      '[<timestamp>] ERROR   [API] failed request\n'
      '  Error type: StateError\n'
      '  Stack: #0 fail (/home/[USER_REDACTED]/app.dart:1:2)\n'
      '         #1 main (package:app/main.dart:3:4)\n'
      '[<timestamp>] WARNING [SYNC] event=sync.push.timed_out '
      'attempted=2 ref=03c95285d3 errorType=TimeoutException\n'
      '  Error type: TimeoutException\n'
      '[<timestamp>] INFO    [AUTH] credential sk-[REDACTED]\n'
      '[<timestamp>] INFO    [RECOVERY] operation=legacy_guest_import '
      'stage=read_database status=observed elapsedMs=12 count=3\n'
      '[<timestamp>] ERROR   [SYNC] operation=attachment_sync '
      'stage=primary_blob_download status=failed elapsedMs=8000 '
      'completed=1 total=2 failed=1 errorCode=put_timeout\n',
    );

    final emittedTimestamps = _timestampPattern
        .allMatches(emitted)
        .map((match) => match.group(0)!)
        .toList(growable: false);
    expect(emittedTimestamps, hasLength(9));
    expect(
      emittedTimestamps.take(7),
      everyElement(matches(RegExp(r'[+-]\d{2}:\d{2}$'))),
    );
    expect(
      emittedTimestamps.skip(7),
      everyElement(isNot(matches(RegExp(r'[+-]\d{2}:\d{2}$')))),
      reason: 'legacy log files without an offset remain parseable',
    );

    final projected = AppLogger.projectSupportLogMetadata(emitted);
    expect(
      _normalizeTimestamps(projected),
      '[<timestamp>] INFO [GENERAL] event=settings.logging_mode.observed '
      'phase=changed loggingEnabled=true essentialEnabled=true '
      'troubleshootingEnabled=true analyticsEnabled=false debugEnabled=true '
      'retention=seven_days\n'
      '[<timestamp>] DEBUG\n'
      '[<timestamp>] INFO [STORAGE]\n'
      '[<timestamp>] WARNING [CHAT]\n'
      '[<timestamp>] ERROR [API] errorType=StateError\n'
      '[<timestamp>] WARNING [SYNC] event=sync.push.timed_out '
      'attempted=2 ref=03c95285d3 errorType=TimeoutException\n'
      '[<timestamp>] INFO [AUTH]\n'
      '[<timestamp>] INFO [RECOVERY] operation=legacy_guest_import '
      'stage=read_database status=observed elapsedMs=12 count=3\n'
      '[<timestamp>] ERROR [SYNC] operation=attachment_sync '
      'stage=primary_blob_download status=failed elapsedMs=8000 '
      'completed=1 total=2 failed=1 errorCode=put_timeout',
    );

    final stats = await LogCleanupService(logger: logger).getLogStats();
    expect(stats.entryCount, 9);
    expect(stats.oldestEntry, _parseEmittedTimestamp(emittedTimestamps.first));
    expect(stats.newestEntry, _parseEmittedTimestamp(emittedTimestamps.last));
  });

  test(
    'remote-forwarded line appends session after the historical prefix',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'unboundchat-log-session-position-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/app_logs.txt');
      final logger = AppLogger.forTesting(logFile: file, initialized: false);
      await logger.init();

      logger.warning('warning shape', category: LogCategory.chat);
      await logger.waitForPendingWrites();
      final warning = (await file.readAsLines()).singleWhere(
        (line) => line.contains('warning shape'),
      );
      expect(
        _normalizeTimestamps(warning),
        '[<timestamp>] WARNING [CHAT] warning shape '
        'session=${logger.sessionId}',
      );
      expect(
        _normalizeTimestamps(AppLogger.projectSupportLogMetadata(warning)),
        '[<timestamp>] WARNING [CHAT]',
      );
    },
  );

  test(
    'structured format defaults to the errorType field without continuation',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'unboundchat-log-format-default-omission-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/app_logs.txt');
      await file.create();
      final logger = AppLogger.forTesting(logFile: file);

      logger.event(
        LogEvents.syncPushTimedOut,
        error: TimeoutException('structured detail is omitted'),
      );
      await logger.waitForPendingWrites();

      final emitted = await file.readAsString();
      expect(
        _normalizeTimestamps(emitted),
        '[<timestamp>] WARNING [SYNC] event=sync.push.timed_out '
        'errorType=TimeoutException\n',
      );
      expect(emitted, isNot(contains('Error type:')));
      expect(emitted, isNot(contains('Error:')));
      expect(emitted, isNot(contains('structured detail is omitted')));
    },
  );

  test(
    'migrated checkpoint events round-trip with their legacy levels',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'unboundchat-checkpoint-event-contract-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/app_logs.txt');
      await file.create();
      final logger = AppLogger.forTesting(logFile: file);

      logger.event(
        LogEvents.recoveryLegacyGuestImportObserved,
        fields: recoveryCheckpointFields(
          operation: RecoveryDiagnosticOperation.legacyGuestImport,
          stage: 'read_database',
          status: RecoveryDiagnosticStatus.observed,
          elapsed: const Duration(milliseconds: 12),
          count: -3,
        ),
        releaseVisible: true,
      );
      logger.event(
        LogEvents.syncAttachmentSyncFailed,
        fields: syncCheckpointFields(
          stage: 'primary_blob_download',
          status: SyncDiagnosticStatus.failed,
          elapsed: const Duration(milliseconds: 8000),
          completed: -1,
          total: 2,
          failed: 1,
          errorCode: 'put_timeout',
        ),
        releaseVisible: true,
      );
      await logger.waitForPendingWrites();

      final raw = await file.readAsString();
      final emitted = _normalizeTimestamps(raw);
      const expected =
          '[<timestamp>] INFO    [STORAGE] '
          'event=recovery.legacy_guest_import.observed '
          'operation=legacy_guest_import stage=read_database '
          'status=observed elapsedMs=12 count=0\n'
          '[<timestamp>] ERROR   [SYNC] event=sync.attachment_sync.failed '
          'operation=attachment_sync stage=primary_blob_download '
          'status=failed elapsedMs=8000 '
          'completed=0 total=2 failed=1 errorCode=put_timeout\n';
      expect(emitted, expected);
      expect(
        _normalizeTimestamps(AppLogger.projectSupportLogMetadata(raw)),
        expected
            .replaceAll('INFO    ', 'INFO ')
            .replaceAll('ERROR   ', 'ERROR ')
            .trimRight(),
      );
    },
  );

  // The agent session sink is a SECOND byte-exact contract on the same
  // redaction and error-typing path, written to a per-session app.log by the
  // agent-test harness. It was not covered by the golden above: perturbing
  // `Error type:` in this formatter left that test green, which is exactly the
  // shape of break the golden exists to catch. Pinned here so the upcoming
  // error-taxonomy work cannot change one formatter without the other.
  test('agent session metadata format round-trips', () async {
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-agent-session-contract-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/app_logs.txt');
    await file.create();
    final logger = AppLogger.forTesting(logFile: file);
    logger.updateSettings(const LogSettings(debugEnabled: true));

    final sessionLines = <String>[];
    logger.installSessionSink(sessionLines.add);
    addTearDown(logger.clearSessionSink);

    // A known event with allowlisted fields.
    logger.info(
      'Capability start: name=web_search, argKeys=query,limit',
      category: LogCategory.agent,
    );
    // An unknown event collapses to the generic label, and a field outside the
    // allowlist is dropped rather than passed through.
    logger.warning(
      'Something unexpected: name=web_search, secretPayload=leakme',
      category: LogCategory.agent,
    );
    // The error-type continuation, which must stay identical to the one the
    // main file emitter writes.
    logger.error(
      'Capability failed: name=web_search',
      StateError('capability exploded'),
      null,
      LogCategory.agent,
    );

    // Drain before the tearDown removes the temp directory; the sink is
    // synchronous but the file write behind it is not.
    await logger.waitForPendingWrites();

    // chatapp-fv7a: the payload after `": "` begins with a space, so the
    // `(?:^|,\s)`-anchored field pattern used to drop the FIRST pair of every
    // agent-session line — and `name` is conventionally first. The payload is
    // now trimmed, so `name=web_search` survives on every line below; a
    // single-field line keeps its whole payload instead of losing it.
    expect(sessionLines.map(_normalizeTimestamps).toList(), <String>[
      '[<timestamp>] INFO    [AGENT] Capability start: '
          'name=web_search, argKeys=query,limit',
      '[<timestamp>] WARNING [AGENT] Agent event: name=web_search',
      '[<timestamp>] ERROR   [AGENT] Capability failed: name=web_search\n'
          '  Error type: StateError',
    ]);
  });

  test('agent session metadata recognizes structured agent events', () async {
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-structured-agent-session-contract-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/app_logs.txt');
    await file.create();
    final logger = AppLogger.forTesting(logFile: file);
    logger.updateSettings(const LogSettings(debugEnabled: true));

    final sessionLines = <String>[];
    logger.installSessionSink(sessionLines.add);
    addTearDown(logger.clearSessionSink);

    logger.event(
      LogEvents.agentOrchestratorStartDegraded,
      fields: {
        'name': LogValue.token('web_search'),
        'decision': LogValue.token('denied'),
        'privateField': LogValue.token('must_not_project'),
      },
    );
    await logger.waitForPendingWrites();

    expect(sessionLines.map(_normalizeTimestamps).toList(), <String>[
      '[<timestamp>] WARNING [AGENT] Agent event '
          'event=agent.orchestrator_start.degraded '
          'name=web_search decision=denied',
    ]);
  });
}
