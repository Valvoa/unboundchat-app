// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:path_provider/path_provider.dart'
    show MissingPlatformDirectoryException;
import 'package:unboundchat/core/storage/owned_file_lock.dart';
import 'package:timezone/timezone.dart';
import 'package:dio/dio.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_schedule_job_repository.dart';
import 'package:unboundchat/services/agent/runtime/schedule/current_schedule_engine.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_diagnostics.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_platform.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_parser.dart';

import '../../../../../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final (error, code) in <(Object, String)>[
    (
      SqliteException(extendedResultCode: 5, message: 'private SQL'),
      'agent_cron_sqlite_busy',
    ),
    (
      SqliteException(extendedResultCode: 6, message: 'private SQL'),
      'agent_cron_sqlite_locked',
    ),
    (
      SqliteException(extendedResultCode: 8, message: 'private SQL'),
      'agent_cron_sqlite_read_only',
    ),
    (
      SqliteException(extendedResultCode: 14, message: 'private path'),
      'agent_cron_sqlite_cannot_open',
    ),
    (
      SqliteException(extendedResultCode: 13, message: 'private SQL'),
      'agent_cron_sqlite_full',
    ),
    (
      SqliteException(extendedResultCode: 10, message: 'private path'),
      'agent_cron_sqlite_io',
    ),
    (
      SqliteException(extendedResultCode: 11, message: 'private SQL'),
      'agent_cron_sqlite_corrupt',
    ),
    (
      SqliteException(extendedResultCode: 19, message: 'private SQL'),
      'agent_cron_sqlite_constraint',
    ),
    (
      SqliteException(extendedResultCode: 1, message: 'private SQL'),
      'agent_cron_sqlite_failed',
    ),
    (
      const FileSystemException('private path'),
      'agent_cron_file_system_failed',
    ),
    (
      const ProcessException('private executable', ['private arguments']),
      'agent_cron_process_launch_failed',
    ),
    (
      MissingPlatformDirectoryException('private directory'),
      'agent_cron_storage_directory_unavailable',
    ),
    (
      OwnedFileLockSettlementUnknown(5),
      'agent_cron_file_lock_settlement_unknown',
    ),
    (StateError('private state'), 'operation_invalid_state'),
    (const FormatException('private JSON'), 'operation_invalid_format'),
    (ArgumentError('private value'), 'operation_invalid_argument'),
    (
      PlatformException(code: 'private native code'),
      'agent_cron_platform_failed',
    ),
    (MissingPluginException('private channel'), 'platform_plugin_missing'),
    (LocationNotFoundException('private zone'), 'agent_cron_timezone_invalid'),
    (TimeZoneInitException('private zone'), 'agent_cron_timezone_unavailable'),
    (UnsupportedError('private feature'), 'agent_cron_unsupported'),
    (const ScheduleTimeZoneUnavailable(), 'agent_cron_timezone_unavailable'),
    (
      SqliteException(extendedResultCode: 517, message: 'private SQL'),
      'agent_cron_sqlite_busy',
    ),
    for (final suffix in ['unavailable', 'invalid', 'dst_disabled'])
      (
        PlatformException(
          code: 'schedule_timezone_$suffix',
          message: 'private zone',
        ),
        'agent_cron_timezone_$suffix',
      ),
    (
      CodeNativeCleanupDebt(
        owner: Object(),
        actualRetirement: Future<void>.value(),
      ),
      'agent_cron_native_cleanup_unproved',
    ),
    (
      DioException(
        requestOptions: RequestOptions(path: 'private URL'),
        type: DioExceptionType.connectionError,
        error: const FileSystemException('private path'),
      ),
      'agent_cron_file_system_failed',
    ),
    (
      DioException(
        requestOptions: RequestOptions(path: 'private URL'),
        type: DioExceptionType.unknown,
        error: SqliteException(extendedResultCode: 5, message: 'private SQL'),
      ),
      'agent_cron_sqlite_busy',
    ),
    (Exception('private unknown'), 'agent_cron_failure_unclassified'),
  ]) {
    test('wrapped cause logs only $code', () async {
      final lines = <String>[];
      final previous = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) lines.add(message);
      };
      addTearDown(() => debugPrint = previous);
      final adapter = CurrentScheduleEngine(
        () => schedulePhase('graph_dependencies', () async => throw error),
        admitOrigin: (_) {},
      );
      addTearDown(adapter.dispose);
      await expectLater(adapter.refresh(), throwsA(anything));
      final line = lines.singleWhere(
        (line) => line.contains('event=agent.runtime_cron_tick.failed'),
      );
      expect(line, contains('errorCode=$code'));
      if (code != 'agent_cron_failure_unclassified') {
        expect(line, isNot(contains('reason=unclassified_exception')));
      }
      expect(line, isNot(contains('private')));
    });
  }

  for (final reply in <Object?>[
    'Europe/Zagreb',
    null,
    'Private/Unknown',
    PlatformException(code: 'private failure'),
  ]) {
    test(
      'Windows resolves its native IANA zone: ${reply.runtimeType}',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final calls = <String>[];
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(SchedulePlatform.channel, (
          call,
        ) async {
          calls.add(call.method);
          if (reply is Exception) throw reply;
          return reply;
        });
        addTearDown(
          () => messenger.setMockMethodCallHandler(
            SchedulePlatform.channel,
            null,
          ),
        );
        final platform = SchedulePlatform(
          AgentScheduleJobRepository(db),
          platform: TargetPlatform.windows,
          environment: const {'TZ': 'Private/Unknown'},
          wakeTitle: () => 'Synthetic title',
          wakeBody: () => 'Synthetic body',
        );
        if (reply == 'Europe/Zagreb') {
          expect(await platform.timeZone(), reply);
          expect(
            logs,
            contains(contains('event=agent.runtime_schedule_zone.observed')),
          );
          expect(logs, contains(contains('phase=windows_system_iana')));
          expect(logs.join(), isNot(contains('Europe/Zagreb')));
        } else {
          await expectLater(platform.timeZone(), throwsA(anything));
        }
        expect(calls, ['timeZone']);
        await platform.register();
        await platform.unregister();
        expect(calls, ['timeZone']);
      },
    );
  }

  for (final (nativeCode, expected) in [
    (2, 'agent_cron_file_not_found'),
    (3, 'agent_cron_file_not_found'),
    (5, 'agent_cron_file_access_denied'),
    (32, 'agent_cron_file_locked'),
    (33, 'agent_cron_file_locked'),
    (39, 'agent_cron_file_full'),
    (112, 'agent_cron_file_full'),
    (999, 'agent_cron_file_system_failed'),
  ]) {
    test('Store virtualized path Win32 error $nativeCode is $expected', () {
      const path =
          r'C:\Users\private\AppData\Local\Packages\private\LocalCache\Roaming\UnboundChat\data\private.sqlite';
      final error = FileSystemException(
        'private content',
        path,
        OSError('private OS text', nativeCode),
      );
      expect(scheduleFileErrorCode(error, windows: true), expected);
      expect(
        scheduleFileErrorCode(error, windows: true),
        isNot(contains('private')),
      );
    });
  }

  test('Win32 access denial and POSIX I/O errno are distinct', () {
    const error = FileSystemException(
      'private',
      'private',
      OSError('private', 5),
    );
    expect(
      scheduleFileErrorCode(error, windows: false),
      'agent_cron_file_system_failed',
    );
    expect(
      scheduleFileErrorCode(error, windows: true),
      'agent_cron_file_access_denied',
    );
  });

  for (final expression in [
    'every 288230376151711744m',
    'every 6405119470038039d',
    'in 288230376151711744m',
  ]) {
    test(
      'unrepresentable duration is refused before clock arithmetic: $expression',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final adapter = CurrentScheduleEngine(() async {
          parseSchedule(expression, timeZone: 'UTC', now: DateTime.utc(2026));
          throw StateError('Invalid duration was accepted');
        }, admitOrigin: (_) {});
        addTearDown(adapter.dispose);
        await expectLater(adapter.refresh(), throwsFormatException);
        expect(
          logs,
          contains(contains('event=agent.runtime_cron_tick.failed')),
        );
        expect(logs, contains(contains('errorCode=operation_invalid_format')));
        expect(logs.join(), isNot(contains(expression)));
      },
    );
  }

  test(
    'type contract failure logs a stable code through the adapter',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final adapter = CurrentScheduleEngine(() async {
        final dynamic number = int.parse('42');
        final String value = number;
        throw StateError(value);
      }, admitOrigin: (_) {});
      addTearDown(adapter.dispose);
      await expectLater(adapter.refresh(), throwsA(isA<TypeError>()));
      expect(logs, contains(contains('errorCode=agent_cron_type_error')));
    },
  );

  test('cancelled native file admission logs cancellation', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final adapter = CurrentScheduleEngine(() async {
      throw const OwnedFileLockCancelled();
    }, admitOrigin: (_) {});
    addTearDown(adapter.dispose);
    await expectLater(
      adapter.refresh(),
      throwsA(isA<OwnedFileLockCancelled>()),
    );
    expect(logs, contains(contains('event=agent.runtime_cron_tick.cancelled')));
    expect(logs, contains(contains('errorCode=agent_run_cancelled')));
  });

  test('provider transport timeout retains unknown tick outcome', () {
    final error = DioException(
      requestOptions: RequestOptions(path: 'private'),
      type: DioExceptionType.receiveTimeout,
      error: const FileSystemException('private path'),
    );
    expect(
      scheduleTickErrorEvent(error).id,
      'agent.runtime_cron_tick.timed_out',
    );
    expect(scheduleErrorCode(error), 'provider_timeout');
  });

  test('transport timeout retains unknown tick outcome', () {
    expect(
      scheduleTickErrorEvent(TimeoutException('private')).id,
      'agent.runtime_cron_tick.timed_out',
    );
  });
}
