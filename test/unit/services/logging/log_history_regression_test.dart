// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_cleanup_service.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late File active;
  late AppLogger logger;

  setUp(() async {
    directory = await Directory('build').createTemp('log-history-');
    active = File('${directory.path}/app_logs.txt');
    await active.create();
    logger = AppLogger.forTesting(logFile: active);
    SharedPreferences.setMockInitialValues({
      AnalyticsService.enabledPreferenceKey: true,
      'analytics_enabled_explicit': true,
    });
    final previous = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {};
    addTearDown(() => debugPrint = previous);
  });
  tearDown(() async {
    await logger.waitForPendingWrites();
    await directory.delete(recursive: true);
  });

  test('clear removes all archived history and keeps its receipt', () async {
    for (var i = 1; i <= 3; i++) {
      await File('${active.path}.$i').writeAsString(
        '[2026-01-01 00:00:00.000] INFO [STORAGE] '
        'event=storage.log_cleanup.degraded count=$i\n',
      );
    }
    await logger.clearLogs();
    logger.event(LogEvents.performanceAppSessionStarted);
    await logger.waitForPendingWrites();
    for (var i = 1; i <= 3; i++) {
      expect(await File('${active.path}.$i').exists(), isFalse);
    }
    final exported = await logger.getSupportLogContent();
    expect(exported, contains('event=storage.diagnostic_logs_clear.ok'));
    expect(exported, contains('event=performance.app_session.started'));
    expect(exported, isNot(contains('event=storage.log_cleanup.degraded')));
  });

  test('blocked write batches cannot cross clear submission', () async {
    final release = Completer<void>();
    final entered = Completer<void>();
    final blocked = logger.runSerializedLogFileOperation((_) async {
      entered.complete();
      await release.future;
    });
    await entered.future;
    logger.event(LogEvents.performanceAppSessionStarted);
    final clear = logger.clearLogs();
    logger.event(LogEvents.chatSendMessageFailed);
    release.complete();
    await blocked;
    await clear;
    await logger.waitForPendingWrites();
    final content = await logger.getSupportLogContent();
    expect(content, isNot(contains('event=performance.app_session.started')));
    expect(content, contains('event=chat.send_message.failed'));
    expect(content, contains('event=storage.diagnostic_logs_clear.ok'));
  });

  test(
    'long structured events retain identity code and omission count',
    () async {
      logger.event(
        LogEvents.chatSendMessageFailed,
        fields: {
          for (var i = 0; i < 10; i++) 'field$i': LogValue.token('a' * 60),
          'errorCode': LogValue.errorCode('unknown_storage'),
        },
        error: StateError('PRIVATE_CONTENT_SENTINEL'),
      );
      await logger.waitForPendingWrites();
      final projected = await logger.getSupportLogContent();
      expect(projected, contains('event=chat.send_message.failed'));
      expect(projected, contains('errorCode=unknown_storage'));
      expect(projected, contains('errorType=StateError'));
      expect(projected, matches(RegExp(r'fieldsDropped=[1-9][0-9]*')));
      expect(projected, isNot(contains('PRIVATE_CONTENT_SENTINEL')));
      expect(projected, isNot(contains('(truncated')));
    },
  );

  test('damaged UTF8 cannot prevent retention in later files', () async {
    await File('${active.path}.3').writeAsBytes([
      ...utf8.encode('[2000-01-01 00:00:00.000] INFO expired\n'),
      0xe2,
      0x82,
    ]);
    await active.writeAsString(
      '[2000-01-01 00:00:00.000] INFO expired_active\n'
      '[2099-01-01 00:00:00.000] INFO retained\n  valid_continuation\n',
    );
    final remote = <String>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, params) async {
        remote.add(name);
        return 'recorded';
      },
    );
    await analytics.initialize();
    remote.clear();
    logger.installRemoteSink(analytics);
    final removed = await LogCleanupService(logger: logger).runCleanup();
    await logger.waitForPendingWrites();
    expect(remote, isEmpty);
    expect(removed, 2);
    expect(await File('${active.path}.3').exists(), isFalse);
    final content = await active.readAsString();
    expect(content, contains('valid_continuation'));
    expect(content, isNot(contains('expired_active')));
    expect(content, contains('event=storage.log_cleanup.degraded'));
    expect(content, contains('errorType=FormatException'));
    expect(content, contains('errorCode='));
  });

  test(
    'a failed generation does not block later retention or hide failure',
    () async {
      // A directory in a generation slot makes reading fail deterministically,
      // including when tests run with elevated filesystem permissions.
      await Directory('${active.path}.3').create();
      await active.writeAsString('[2000-01-01 00:00:00.000] INFO expired\n');
      final removed = await LogCleanupService(logger: logger).runCleanup();
      await logger.waitForPendingWrites();
      expect(removed, 1);
      final content = await active.readAsString();
      expect(content, isNot(contains('expired')));
      expect(content, contains('event=storage.log_cleanup.degraded'));
      expect(content, contains('errorType=FileSystemException'));
      expect(content, contains('errorCode='));
    },
  );

  test('native AOT addresses survive persistence and full export', () async {
    final exported = File('${directory.path}/export.txt');
    final picker = FilePickerPlatform.instance;
    FilePickerPlatform.instance = _ExportPicker(exported.path);
    addTearDown(() => FilePickerPlatform.instance = picker);

    const snapshotPc = '#07 abs 00000123abcd unit 3 virt 0000000000001abc';
    const opaquePc = '#08 abs 00000123abce virt 0000000000001abd';
    const prefixedPc = '#09 abs 00000123abcf unit 3 virt 0000000000001abe';
    const pathCanary = 'invented-install-user';
    const opaqueTail = 'invented opaque suffix';
    const trailingProse = 'invented text after library';
    const unrelatedPrefix = 'invented logging prefix';
    const unrelatedPath = '/opt/Invented Prefix (Test)/snapshot.so';
    const prose = 'invented standalone stack prose';
    logger.event(
      LogEvents.chatSendMessageFailed,
      stackTrace: StackTrace.fromString(
        '$snapshotPc C:\\Users\\$pathCanary\\Program Files (Fixture)\\app.dll\n'
        '$opaquePc $opaqueTail\n'
        '$unrelatedPrefix $prefixedPc $unrelatedPath\n'
        '#10 abs 00000123abd0 /opt/Fixture Build (Test)/app.so $trailingProse\n'
        '$prose',
      ),
    );
    await logger.waitForPendingWrites();
    final disk = await active.readAsString();
    expect(disk, contains('$snapshotPc '));
    expect(
      disk,
      contains(
        '$snapshotPc C:\\Users\\[USER_REDACTED]\\Program Files (Fixture)\\app.dll\n',
      ),
    );

    expect(
      await logger.exportLogsWithOutcome(mode: LogExportMode.fullDiagnostic),
      isTrue,
    );
    final fullExport = await exported.readAsString();
    expect(fullExport, contains('$snapshotPc [PATH_REDACTED]\n'));
    expect(fullExport, isNot(contains('Program Files (Fixture)')));

    for (final output in [disk, fullExport]) {
      expect(output, contains('event=chat.send_message.failed'));
      expect(output, contains('$opaquePc <unknown>\n'));
      expect(output, contains('$prefixedPc <unknown>\n'));
      expect(output, contains('#10 abs 00000123abd0 <unknown>\n'));
      expect(output, contains('...(1 unrecognised stack lines)'));
      for (final unrelated in [
        pathCanary,
        opaqueTail,
        unrelatedPrefix,
        unrelatedPath,
        trailingProse,
        prose,
      ]) {
        expect(output, isNot(contains(unrelated)));
      }
    }
  });

  test(
    'mixed-case AOT addresses survive snapshot path classification',
    () async {
      final exported = File('${directory.path}/export.txt');
      final picker = FilePickerPlatform.instance;
      FilePickerPlatform.instance = _ExportPicker(exported.path);
      addTearDown(() => FilePickerPlatform.instance = picker);

      const absolute = '#20 abs 12aBcD unit 3 virt 1abc';
      const virtual = '#21 abs 12abcd unit 3 virt 1aBc';
      const oversizedPrefix = '#22 abs 12abcd unit 3 virt ';
      final oversized =
          '$oversizedPrefix${'A' * (513 - oversizedPrefix.length)}';
      const fixturePath =
          r'C:\Users\fixture-install\Program Files (Fixture)\app.dll';
      const localPath =
          r'C:\Users\[USER_REDACTED]\Program Files (Fixture)\app.dll';

      logger.event(
        LogEvents.chatSendMessageFailed,
        stackTrace: StackTrace.fromString(
          '$absolute $fixturePath\n'
          '$virtual $fixturePath\n'
          '$oversized $fixturePath',
        ),
      );
      await logger.waitForPendingWrites();
      final disk = await active.readAsString();
      expect(
        disk.split('\n  Stack: ').last,
        '$absolute $localPath\n'
        '         $virtual $localPath\n'
        '         ...(1 unrecognised stack lines)\n',
        reason:
            'W7 mixed-case address: retain both complete located addresses '
            'and reject the over-budget address with its virtual field intact.',
      );
      expect(
        await logger.exportLogsWithOutcome(mode: LogExportMode.fullDiagnostic),
        isTrue,
      );
      final fullExport = await exported.readAsString();
      expect(
        fullExport,
        contains(
          '  Stack: $absolute [PATH_REDACTED]\n'
          '         $virtual [PATH_REDACTED]\n'
          '         ...(1 unrecognised stack lines)\n',
        ),
      );
      expect(fullExport, isNot(contains('Program Files (Fixture)')));
    },
  );

  test('recognised VM frames take precedence over decoder fallback', () async {
    const vmFrame =
        '#0 Fixture.run '
        '(/home/fixture-vm-user/step #12 abs abc worker.dart:7:3)';
    logger.event(
      LogEvents.chatSendMessageFailed,
      stackTrace: StackTrace.fromString(
        '$vmFrame\n'
        'fixture prefix #13 abs abc unit 3 virt def unchecked text',
      ),
    );
    await logger.waitForPendingWrites();
    final disk = await active.readAsString();
    expect(
      disk.split('\n  Stack: ').last,
      '#0 Fixture.run '
      '(/home/[USER_REDACTED]/step #12 abs abc worker.dart:7:3)\n'
      '         #13 abs abc unit 3 virt def <unknown>\n',
      reason:
          'W7 VM frame identity: redact and retain the whole VM frame '
          'even when its location contains a decoder-shaped substring.',
    );
  });

  test('full export drops a spaced VM frame location whole', () async {
    final exported = File('${directory.path}/export.txt');
    final picker = FilePickerPlatform.instance;
    FilePickerPlatform.instance = _ExportPicker(exported.path);
    addTearDown(() => FilePickerPlatform.instance = picker);

    logger.event(
      LogEvents.chatSendMessageFailed,
      stackTrace: StackTrace.fromString(
        '#0 Fixture.run (/home/u/step private note.dart:7:3)',
      ),
    );
    await logger.waitForPendingWrites();
    final disk = await active.readAsString();
    expect(
      disk.split('\n  Stack: ').last,
      '#0 Fixture.run (/home/[USER_REDACTED]/step private note.dart:7:3)\n',
      reason: 'The local log keeps the VM frame with only the user masked.',
    );

    expect(
      await logger.exportLogsWithOutcome(mode: LogExportMode.fullDiagnostic),
      isTrue,
    );
    final fullExport = await exported.readAsString();
    for (final fragment in ['note.dart', 'private', 'step']) {
      expect(fullExport, isNot(contains(fragment)), reason: fragment);
    }
    expect(fullExport, contains('  Stack: #0 Fixture.run ([PATH_REDACTED])\n'));
  });

  // Logs hand-built stack rows, then returns the local stack and full export.
  Future<({String disk, String fullExport})> exportStack(
    List<String> rows,
  ) async {
    final exported = File('${directory.path}/export.txt');
    final picker = FilePickerPlatform.instance;
    FilePickerPlatform.instance = _ExportPicker(exported.path);
    addTearDown(() => FilePickerPlatform.instance = picker);
    logger.event(
      LogEvents.chatSendMessageFailed,
      stackTrace: StackTrace.fromString(rows.join('\n')),
    );
    await logger.waitForPendingWrites();
    final disk = await active.readAsString();
    expect(disk, contains('event=chat.send_message.failed'));
    expect(
      await logger.exportLogsWithOutcome(mode: LogExportMode.fullDiagnostic),
      isTrue,
    );
    final fullExport = await exported.readAsString();
    expect(fullExport, contains('event=chat.send_message.failed'));
    return (disk: disk.split('\n  Stack: ').last, fullExport: fullExport);
  }

  test('full export drops a VM location across a line separator', () async {
    const rows = [
      '#0 Fixture.run (/opt/fixture/step\u2028private-tail.dart:7:3)',
      '#1 Fixture.walk (/opt/fixture/step\u2029private-tail.dart:8)',
    ];
    final (:disk, :fullExport) = await exportStack(rows);
    expect(disk, '${rows.join('\n         ')}\n');
    expect(fullExport, isNot(contains('private-tail')));
    expect(
      fullExport,
      contains(
        '  Stack: #0 Fixture.run ([PATH_REDACTED])\n'
        '         #1 Fixture.walk ([PATH_REDACTED])\n',
      ),
    );
  });

  test('full export drops a partial prefix left by the write cut', () async {
    // The 512-character write cut lands right after the kept location chars.
    String cutAfter(int index, String location, int kept) {
      final head = '#$index Fixture.';
      return '$head${'x' * (512 - head.length - 2 - kept)} ($location)';
    }

    final rows = [
      cutAfter(0, r'C:\fixture\private-step.dart:7:3', 1),
      cutAfter(1, r'C:\fixture\private-step.dart:7:3', 2),
      cutAfter(2, './fixture/private-step.dart:7:3', 1),
      cutAfter(3, '../fixture/private-step.dart:7:3', 2),
    ];
    String receipt(String row) => ' ...(truncated ${row.length - 512} chars)';
    final (:disk, :fullExport) = await exportStack(rows);
    final written = [
      for (final row in rows) '${row.substring(0, 512)}${receipt(row)}',
    ];
    expect(disk, '${written.join('\n         ')}\n');
    expect(written.map((row) => row.split(' (').last.split(' ').first), [
      'C',
      'C:',
      '.',
      '..',
    ]);
    final expected = [
      for (final row in rows)
        '${row.substring(0, row.indexOf(' (') + 2)}'
            '[PATH_REDACTED]${receipt(row)}',
    ];
    expect(fullExport, contains('  Stack: ${expected.join('\n         ')}\n'));
  });

  test('full export drops a path after a colon in a VM member', () async {
    const rows = [
      '#0 Fixture::/opt/private-member (/opt/fixture/step.dart:7:3)',
      '#1 Fixture:C:/opt/private-member (package:fixture/step.dart:8:1)',
      '#2 Fixture::../private-member (package:fixture/step.dart:9)',
    ];
    final (:disk, :fullExport) = await exportStack(rows);
    expect(disk, '${rows.join('\n         ')}\n');
    expect(fullExport, isNot(contains('private-member')));
    expect(
      fullExport,
      contains(
        '  Stack: #0 Fixture::[PATH_REDACTED] ([PATH_REDACTED])\n'
        '         #1 Fixture:[PATH_REDACTED] ([PATH_REDACTED])\n'
        '         #2 Fixture::[PATH_REDACTED] ([PATH_REDACTED])\n',
      ),
    );
  });

  test('full export drops a member path cut by the write limit', () async {
    // The 512-character write cut lands three characters before the member's
    // end, so the truncation receipt follows the kept member text directly.
    String cutInside(int index, String member) {
      final head = '#$index Fixture.';
      return '$head${'x' * (515 - head.length - member.length)}$member'
          ' (/opt/fixture/step.dart:7:3)';
    }

    final rows = [
      cutInside(0, '::/opt/private-member'),
      cutInside(1, ':C:/opt/private-member'),
      cutInside(2, '::../private-member'),
      cutInside(3, '::~/private-member'),
      cutInside(4, '::/opt/private-member.<anonymous closure>'),
    ];
    String receipt(String row) => ' ...(truncated ${row.length - 512} chars)';
    final (:disk, :fullExport) = await exportStack(rows);
    final written = [
      for (final row in rows) '${row.substring(0, 512)}${receipt(row)}',
    ];
    expect(disk, '${written.join('\n         ')}\n');
    expect(written.map((row) => row.substring(row.indexOf(':'), 512)), [
      '::/opt/private-mem',
      ':C:/opt/private-mem',
      '::../private-mem',
      '::~/private-mem',
      '::/opt/private-member.<anonymous closu',
    ]);
    expect(fullExport, isNot(contains('private-me')));
    final kept = [
      '::[PATH_REDACTED]',
      ':[PATH_REDACTED]',
      '::[PATH_REDACTED]',
      '::[PATH_REDACTED]',
      '::[PATH_REDACTED] closu',
    ];
    final expected = [
      for (final (index, row) in rows.indexed)
        '${row.substring(0, row.indexOf(':'))}${kept[index]}${receipt(row)}',
    ];
    expect(fullExport, contains('  Stack: ${expected.join('\n         ')}\n'));
  });

  test('native stack classification limits trimmed UTF-16 rows', () async {
    const prefix = '#0 Demo.run (/fixture/';
    const suffix = '😀.dart:1:1)';
    final exact =
        '$prefix${'x' * (4096 - prefix.length - suffix.length)}$suffix';
    final oversized = exact.replaceFirst('#0', '#10');
    expect(exact.length, 4096);
    expect(oversized.length, 4097);
    expect(oversized.runes.length, 4096);

    logger.event(
      LogEvents.chatSendMessageFailed,
      stackTrace: StackTrace.fromString(' \t$exact \t\n   \n\t$oversized  '),
    );
    await logger.waitForPendingWrites();
    final disk = await active.readAsString();
    expect(disk, contains('event=chat.send_message.failed'));
    final stack = disk.split('\n  Stack: ').last.trimRight();
    expect(stack.split('\n         '), [
      '${exact.substring(0, 512)} ...(truncated 3584 chars)',
      '...(1 unrecognised stack lines)',
    ]);
  });

  test('native AOT rows reject addresses that cannot fit whole', () async {
    const budget = 512;
    const unknown = ' <unknown>';
    const fields = ' unit 3 virt aaa';
    String address(String prefix, int length, {String suffix = fields}) =>
        '$prefix${'a' * (length - prefix.length - suffix.length)}$suffix';

    final fallback = address('#01 abs ', budget - unknown.length);
    final oversizedFallback = address('#02 abs ', budget + 1);
    final oversizedMarker = address('#03 abs ', budget - unknown.length + 1);
    final addressOnly = address('#04 abs A', budget);
    final oversizedAddressOnly = address('#05 abs A', budget + 1);
    final longPath = '/opt/Fixture Build (Test)/${'x' * 700}.so';
    final located = address('#06 abs ', budget);
    final oversizedLocated = address('#07 abs ', budget + 1);
    final oversizedUppercaseVirt = address(
      '#08 abs 123 unit 3 virt A',
      budget + 1,
      suffix: '',
    );
    final oversizedUppercaseLocated = address('#09 abs A', budget + 1);
    final rows = [
      'prefix $fallback opaque location',
      '$oversizedFallback opaque location',
      '$oversizedMarker ',
      '  $addressOnly',
      oversizedAddressOnly,
      '$located $longPath',
      '$oversizedLocated $longPath',
      '$oversizedUppercaseVirt /opt/app.so',
      '$oversizedUppercaseLocated /opt/app.so',
    ];
    expect(rows[1].length, greaterThan(budget));
    expect(rows[1].length, lessThan(4096));
    logger.event(
      LogEvents.chatSendMessageFailed,
      stackTrace: StackTrace.fromString(rows.join('\n')),
    );
    logger.event(
      LogEvents.syncConflictResolveFailed,
      stackTrace: StackTrace.fromString(rows[1]),
    );
    await logger.waitForPendingWrites();

    final disk = await active.readAsString();
    expect(
      disk,
      isNot(contains('$oversizedFallback$unknown')),
      reason: 'The opaque fallback must fit with its location marker.',
    );
    final lines = disk.trimRight().split('\n');
    expect(lines.first, endsWith('event=chat.send_message.failed'));
    expect(lines.last, endsWith('event=sync.conflict_resolve.failed'));
    expect(lines.sublist(1, lines.length - 1).map((line) => line.trimLeft()), [
      'Stack: $fallback$unknown',
      addressOnly,
      '$located ...(truncated ${longPath.length + 1} chars)',
      '...(6 unrecognised stack lines)',
    ]);
  });

  test('large malformed stack rows do not displace the failure', () async {
    logger.event(
      LogEvents.chatSendMessageFailed,
      fields: {'errorCode': LogValue.errorCode('unknown_storage')},
      stackTrace: StackTrace.fromString(
        List.generate(32, (i) => '#$i ${'q' * 5000}').join('\n'),
      ),
    );
    await logger.waitForPendingWrites();
    final content = await logger.getLogContent();
    expect(utf8.encode(content).length, lessThan(64 * 1024));
    expect(content, contains('event=chat.send_message.failed'));
    expect(content, contains('errorCode=unknown_storage'));
    expect(content, isNot(contains('Stack:')));
    expect(content, isNot(contains('q' * 512)));
  });

  test('append failure has a structured local sink receipt', () async {
    await active.delete();
    await Directory(active.path).create();
    final lines = <String>[];
    logger.installSessionSink(lines.add);
    logger.event(LogEvents.chatSendMessageFailed);
    await logger.waitForPendingWrites();
    final failures = lines.where((line) => line.contains('phase=append'));
    expect(failures, hasLength(1));
    expect(failures.single, contains('event=storage.log_cleanup.degraded'));
    expect(failures.single, contains('errorType=FileSystemException'));
    expect(failures.single, contains('errorCode='));
    expect(await logger.getSupportLogContent(), contains('phase=append'));
    await Directory(active.path).delete();
    await active.create();
    logger.event(LogEvents.performanceAppSessionStarted);
    await logger.waitForPendingWrites();
    expect(await active.readAsString(), contains('phase=append'));
    await logger.clearLogs();
    await logger.waitForPendingWrites();
    expect(
      await logger.getSupportLogContent(),
      isNot(contains('phase=append')),
    );
  });

  test(
    'a blocked diagnostic burst bounds segments and discloses omissions',
    () async {
      logger = AppLogger.forTesting(
        logFile: active,
        maxLogSizeBytes: 128 * 1024,
      );
      final release = Completer<void>();
      final entered = Completer<void>();
      final blocked = logger.runSerializedLogFileOperation((_) async {
        entered.complete();
        await release.future;
      });
      await entered.future;
      for (var i = 0; i < 4000; i++) {
        logger.event(
          LogEvents.performanceAppSessionStarted,
          fields: {
            'index': LogValue.count(i),
            'phase': LogValue.token('a' * 60),
            'state': LogValue.token('b' * 60),
            'origin': LogValue.token('c' * 60),
            'reason': LogValue.token('d' * 60),
          },
        );
      }
      logger.event(
        LogEvents.chatSendMessageFailed,
        fields: {'index': LogValue.count(4000)},
      );
      release.complete();
      await blocked;
      await logger.waitForPendingWrites();
      final history = await logger.getSupportLogContent();
      expect(history, contains('entriesDropped='));
      expect(history, contains('event=chat.send_message.failed index=4000'));
      for (final file in [
        active,
        for (var i = 1; i <= 3; i++) File('${active.path}.$i'),
      ]) {
        if (await file.exists()) {
          expect(await file.length(), lessThanOrEqualTo(128 * 1024));
        }
      }
      final indices = RegExp(
        r'index=(\d+)',
      ).allMatches(history).map((m) => int.parse(m[1]!)).toList();
      expect(indices, orderedEquals([...indices]..sort()));
    },
  );
  test(
    'terminal-only overflow accounts for failures and retains newest',
    () async {
      final release = Completer<void>();
      final blocked = logger.runSerializedLogFileOperation(
        (_) => release.future,
      );
      for (var i = 0; i < 4000; i++) {
        logger.event(
          LogEvents.chatSendMessageFailed,
          fields: {
            'index': LogValue.count(i),
            'phase': LogValue.token('a' * 60),
            'state': LogValue.token('b' * 60),
            'origin': LogValue.token('c' * 60),
            'reason': LogValue.token('d' * 60),
          },
        );
      }
      release.complete();
      await blocked;
      await logger.waitForPendingWrites();
      final content = await logger.getSupportLogContent();
      expect(content, contains('event=chat.send_message.failed index=3999'));
      final omitted = RegExp(
        r'terminalEntriesDropped=([1-9][0-9]*)',
      ).firstMatch(content);
      expect(omitted, isNotNull);
      final retained = RegExp(
        r'event=chat\.send_message\.failed index=',
      ).allMatches(content).length;
      expect(retained + int.parse(omitted![1]!), 4000);
      expect(await active.length(), lessThanOrEqualTo(1024 * 1024 + 1024));
    },
  );
}

class _ExportPicker extends FilePickerPlatform {
  _ExportPicker(this.destination);

  final String destination;

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async => destination;
}
