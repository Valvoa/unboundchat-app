// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:unboundchat/core/utils/sensitive_data_redactor.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';

const _oldExportBoundChars = 4 * 1024 * 1024;
const _exportSafetyMarker = 'older retained entries omitted';

/// Reproduction for a reader bug: every export returned the same short, old
/// window while the in-app viewer showed current entries and the status card
/// showed a far larger active file.
///
/// The export path reads generations *and* the active file, so its output can
/// never be smaller than the active file alone. Asserting that relationship
/// directly is what distinguishes a reader bug from a writer bug.
void main() {
  _newestEntriesSurviveExport();
  _exportWorkRunsThroughWorkerRunner();
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('logger_export_repro');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  test(
    'export content includes the active file, not just older generations',
    () async {
      final active = File('${tempDir.path}/app_logs.txt');
      final gen1 = File('${tempDir.path}/app_logs.txt.1');

      await gen1.writeAsString(
        '[2026-01-01 09:00:00.000] INFO    [GENERAL] === App Session Started ===\n'
        '[2026-01-01 09:00:10.000] ERROR   Sync: old generation entry\n',
      );
      await active.writeAsString(
        '[2026-01-01 17:30:00.000] INFO    [GENERAL] === App Session Started ===\n'
        '[2026-01-01 17:30:05.000] DEBUG   Sync: current active entry\n',
      );

      final logger = AppLogger.forTesting(logFile: active);

      final exported = await logger.getLogContent();

      expect(
        exported,
        contains('current active entry'),
        reason: 'the export must carry the active file the viewer renders from',
      );
      expect(exported, contains('old generation entry'));
      expect(
        exported.length,
        greaterThanOrEqualTo(await active.length()),
        reason:
            'export reads generations + active, so it cannot be smaller '
            'than active alone — that was the field symptom',
      );
    },
  );

  test(
    'diagnostic source inventory states whether logging is disabled',
    () async {
      final active = File('${tempDir.path}/app_logs.txt');
      await active.create();
      final logger = AppLogger.forTesting(logFile: active);

      logger.updateSettings(const LogSettings(loggingEnabled: false));
      final disabledInventory = await logger.describeLogSources();
      expect(disabledInventory, contains('Logging: DISABLED'));

      logger.updateSettings(const LogSettings(loggingEnabled: true));
      final enabledInventory = await logger.describeLogSources();
      expect(enabledInventory, contains('Logging: ENABLED'));
      expect(enabledInventory, isNot(contains('Logging: DISABLED')));
    },
  );

  test('full export includes retained history beyond the old bound', () async {
    final active = File('${tempDir.path}/app_logs.txt');
    const oldestEntry = 'oldest_retained_entry';
    const newestEntry = 'newest_retained_entry';
    final filler = List.filled(800, 'safe').join(' ');
    final buffer = StringBuffer(
      '[2026-08-01 00:00:00.000+02:00] INFO    $oldestEntry\n',
    );
    var index = 0;
    while (buffer.length <= _oldExportBoundChars + filler.length) {
      buffer.writeln(
        '[2026-08-01 00:00:01.000+02:00] INFO    filler_$index $filler',
      );
      index++;
    }
    buffer.writeln('[2026-08-02 00:00:00.000+02:00] INFO    $newestEntry');
    await active.writeAsString(buffer.toString());
    final logger = AppLogger.forTesting(logFile: active);

    final exported = await logger.getLogContent();

    expect(
      exported.contains(oldestEntry),
      isTrue,
      reason: 'an unbounded export must include the oldest retained entry',
    );
    expect(exported.contains(newestEntry), isTrue);
    expect(exported.contains(_exportSafetyMarker), isFalse);
  });

  test('full export redacts entries beyond the old bound', () async {
    final active = File('${tempDir.path}/app_logs.txt');
    const credential = 'sk-proj-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
    final filler = List.filled(800, 'safe').join(' ');
    final buffer = StringBuffer();
    var index = 0;
    while (buffer.length <= _oldExportBoundChars + filler.length) {
      buffer.writeln(
        '[2026-08-01 00:00:01.000+02:00] INFO    filler_$index $filler',
      );
      index++;
    }
    buffer.writeln(
      '[2026-08-02 00:00:00.000+02:00] INFO    credential $credential',
    );
    await active.writeAsString(buffer.toString());
    final logger = AppLogger.forTesting(logFile: active);

    final exported = await logger.getLogContent();

    expect(exported, contains('credential sk-[REDACTED]'));
    expect(exported, isNot(contains(credential)));
  });

  test('the pathological export ceiling discloses omitted history', () async {
    final active = File('${tempDir.path}/app_logs.txt');
    const oldestEntry = 'oldest_pathological_entry';
    const newestEntry = 'newest_pathological_entry';
    final buffer = StringBuffer(
      '[2026-08-01 00:00:00.000+02:00] INFO    $oldestEntry\n',
    );
    for (var index = 0; index < 20; index++) {
      buffer.writeln(
        '[2026-08-01 00:00:01.000+02:00] INFO    filler_$index '
        '${List.filled(100, 'safe').join(' ')}',
      );
    }
    buffer.writeln('[2026-08-02 00:00:00.000+02:00] INFO    $newestEntry');
    await active.writeAsString(buffer.toString());
    final logger = AppLogger.forTesting(
      logFile: active,
      maxExportSizeBytes: 1024,
    );

    final exported = await logger.getLogContent();

    expect(exported, contains(_exportSafetyMarker));
    expect(exported, contains(newestEntry));
    expect(exported, isNot(contains(oldestEntry)));
  });

  test('full export header identifies the app, device, and session', () {
    final header = AppLogger.buildExportHeaderForTesting(
      mode: LogExportMode.fullDiagnostic,
      exportedAt: DateTime.utc(2026, 8, 2, 9, 24, 3, 412),
      appVersion: '1.6.2',
      buildNumber: '418',
      platform: 'windows',
      deviceModel: 'Surface Pro',
      osVersion: 'Windows 11 24H2',
      sessionId: 'session-42',
    );

    expect(header, contains('App version: 1.6.2\n'));
    expect(header, contains('Build number: 418\n'));
    expect(header, contains('Platform: windows\n'));
    expect(header, contains('Device model: Surface Pro\n'));
    expect(header, contains('OS version: Windows 11 24H2\n'));
    expect(header, contains('Session: session-42\n'));
  });

  test('metadata-only export header remains byte-identical', () {
    final header = AppLogger.buildExportHeaderForTesting(
      mode: LogExportMode.metadataOnly,
      exportedAt: DateTime.utc(2026, 8, 2, 9, 24, 3, 412),
      appVersion: 'must-not-appear',
      buildNumber: 'must-not-appear',
      platform: 'must-not-appear',
      deviceModel: 'must-not-appear',
      osVersion: 'must-not-appear',
      sessionId: 'must-not-appear',
    );

    expect(
      header,
      '=== UnboundChat Diagnostic Metadata ===\n'
      'Exported: 2026-08-02T09:24:03.412Z\n'
      'Contents: metadata only - timestamps, levels, categories and error types.\n'
      '=======================================\n\n',
    );
  });
}

void _newestEntriesSurviveExport() {
  test(
    'an export larger than the redactor input bound keeps the NEWEST entries',
    () async {
      // Regression guard for an export that ended mid-entry at a
      // "[truncated N chars]" marker. SensitiveDataRedactor.redact is bounded
      // to 64 KiB and keeps the FIRST 64 KiB of a larger input, so redacting
      // the whole file at once shipped the OLDEST entries and dropped
      // everything after them, including the failure the export should show.
      final directory = await Directory.systemTemp.createTemp(
        'unboundchat-export-newest-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/app_logs.txt');

      final buffer = StringBuffer();
      var index = 0;
      while (buffer.length <= SensitiveDataRedactor.maxInputChars * 2) {
        buffer.writeln('[2026-08-02 12:00:00.000+02:00] INFO    entry_$index');
        index++;
      }
      const oldestEntry = 'entry_0';
      final newestEntry = 'entry_${index - 1}';
      file.writeAsStringSync(buffer.toString());

      final logger = AppLogger.forTesting(logFile: file);
      final content = await logger.getLogContent();

      expect(
        content,
        contains(newestEntry),
        reason: 'the newest entry is the one the report is about',
      );
      expect(
        content,
        isNot(contains('[truncated')),
        reason: 'per-entry redaction must not hit the whole-input bound',
      );
      expect(content, contains(oldestEntry));
    },
  );
}

const _degradedEvent = 'event=storage.log_cleanup.degraded';

// Synthetic values the redactor must remove; assembled at run time so no
// credential-shaped literal sits in the source.
final _workerSentinels = <String>[
  'Bearer ${'workerSentinelBearer'}0123456789abcdef',
  '${'sk-'}workerSentinelKey0123456789abcdef',
  '${'eyJ'}hbGciOiJIUzI1NiJ9.${'eyJ'}zdWIiOiJ3b3JrZXIifQ.c2VudGluZWwwMTIz',
  'worker.sentinel@example.com',
  '3f2b8c1e-9d4a-4c7b-8e6f-1a2b3c4d5e6f',
  r'C:\Users\workersentinel\AppData\Roaming\x',
  '/Users/workersentinel/project/x.dart',
  '/home/workersentinel/project/x.dart',
];
const _forbiddenWorkerFragments = ['workersentinel', 'vmframesentinel'];

String _workerHistoryEntry(int index) {
  final minute = (index ~/ 60 % 60).toString().padLeft(2, '0');
  final second = (index % 60).toString().padLeft(2, '0');
  final timestamp = '[2026-08-01 10:$minute:$second.000+02:00]';
  final sentinel = _workerSentinels[(index ~/ 4) % _workerSentinels.length];
  return switch (index % 4) {
    0 =>
      '$timestamp ERROR   [CHAT] event=chat.send_message.failed '
          'errorCode=unknown_storage',
    1 => '$timestamp INFO    Sync: prose row $index carried $sentinel',
    2 =>
      '$timestamp ERROR   [STORAGE] write $index failed\n'
          '  Error type: FileSystemException\n'
          '  Stack: #0 safeSymbol (/tmp/vmframesentinel/a.dart:12:3)\n'
          '         #1 otherSymbol (/home/workersentinel/b.dart:1:1)',
    _ => '$timestamp WARNING [NETWORK] request $index header $sentinel',
  };
}

/// About 256 KiB over generations .3, .2, .1 and the active file.
Future<AppLogger> _workerHistoryLogger() async {
  final directory = await Directory.systemTemp.createTemp(
    'unboundchat-export-worker-',
  );
  addTearDown(() => directory.delete(recursive: true));
  final active = File('${directory.path}/app_logs.txt');
  var index = 0;
  for (final file in [
    File('${active.path}.3'),
    File('${active.path}.2'),
    File('${active.path}.1'),
    active,
  ]) {
    final buffer = StringBuffer();
    while (buffer.length < 64 * 1024) {
      buffer.writeln(_workerHistoryEntry(index));
      index++;
    }
    await file.writeAsString(buffer.toString());
  }
  return AppLogger.forTesting(logFile: active);
}

Future<R> _inlineRunner<R>(FutureOr<R> Function() work) async => work();

void _exportWorkRunsThroughWorkerRunner() {
  test('worker isolate output is byte-identical to inline output', () async {
    addTearDown(resetLogExportWorkRunnerForTesting);
    final logger = await _workerHistoryLogger();
    Future<List<String>> exports() async => [
      await logger.getLogContent(),
      await logger.getLogContent(tailChars: 4000),
      await logger.getSupportLogContent(),
    ];

    final viaIsolate = await exports();
    logExportWorkRunnerForTesting = _inlineRunner;
    final inline = await exports();

    expect(viaIsolate, inline);
    expect(viaIsolate[0], contains('event=chat.send_message.failed'));
    expect(viaIsolate[2], contains('event=chat.send_message.failed'));
    for (final output in viaIsolate) {
      for (final secret in [
        ..._workerSentinels,
        ..._forbiddenWorkerFragments,
      ]) {
        expect(output, isNot(contains(secret)));
      }
    }
  });

  test('export redaction and projection go through the runner', () async {
    addTearDown(resetLogExportWorkRunnerForTesting);
    final logger = await _workerHistoryLogger();
    var calls = 0;
    logExportWorkRunnerForTesting = <R>(FutureOr<R> Function() work) async {
      calls++;
      return work();
    };

    await logger.getLogContent();
    expect(calls, 1);
    calls = 0;
    await logger.getLogContent(tailChars: 4000);
    expect(calls, 1);
    calls = 0;
    await logger.getSupportLogContent();
    expect(calls, 2);
  });

  test('a redaction worker failure reaches the caller and the event', () async {
    addTearDown(resetLogExportWorkRunnerForTesting);
    final logger = await _workerHistoryLogger();
    final events = <String>[];
    logger.installSessionSink(events.add);
    addTearDown(logger.clearSessionSink);
    var calls = 0;
    logExportWorkRunnerForTesting = <R>(FutureOr<R> Function() work) async {
      if (++calls == 1) throw StateError('synthetic');
      return work();
    };

    await expectLater(
      logger.getLogContent(),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', 'synthetic'),
      ),
    );
    await logger.waitForPendingWrites();
    expect(events.where((line) => line.contains(_degradedEvent)), hasLength(1));

    resetLogExportWorkRunnerForTesting();
    expect(await logger.getLogContent(), contains('prose row'));
  });

  test(
    'a projection worker failure reaches the export without the event',
    () async {
      addTearDown(resetLogExportWorkRunnerForTesting);
      final logger = await _workerHistoryLogger();
      final events = <String>[];
      logger.installSessionSink(events.add);
      addTearDown(logger.clearSessionSink);
      LogExportWorkRunner failSecondCall() {
        var calls = 0;
        return <R>(FutureOr<R> Function() work) async {
          if (++calls == 2) throw StateError('synthetic');
          return work();
        };
      }

      final synthetic = throwsA(
        isA<StateError>().having((e) => e.message, 'message', 'synthetic'),
      );

      logExportWorkRunnerForTesting = failSecondCall();
      await expectLater(logger.getSupportLogContent(), synthetic);
      resetLogExportWorkRunnerForTesting();
      expect(await logger.getSupportLogContent(), isNotEmpty);

      logExportWorkRunnerForTesting = failSecondCall();
      await expectLater(
        logger.exportLogsWithOutcome(mode: LogExportMode.metadataOnly),
        synthetic,
      );
      resetLogExportWorkRunnerForTesting();
      expect(
        await logger.getSupportLogContent(),
        contains('event=chat.send_message.failed'),
      );

      await logger.waitForPendingWrites();
      expect(events.where((line) => line.contains(_degradedEvent)), isEmpty);
    },
  );
}
