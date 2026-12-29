// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_schedule_job_repository.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_platform.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_parser.dart';

import '../../../../../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Android arms the earliest five-minute due time, not a periodic poll',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final now = DateTime.utc(2026, 10, 24, 9, 20);
      final jobs = AgentScheduleJobRepository(db, clock: () => now);
      for (final minutes in [20, 5, 2]) {
        await jobs.create(
          prompt: 'private scheduled prompt',
          scheduleExpr: 'every 5m',
          scheduleKind: 'interval',
          timeZone: 'UTC',
          nextDueAt: now.add(Duration(minutes: minutes)),
          paused: minutes == 2,
          conversationId: null,
        );
      }
      final calls = <MethodCall>[];
      final logs = <String>[];
      final previousPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };
      addTearDown(() => debugPrint = previousPrint);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SchedulePlatform.channel, (
        call,
      ) async {
        calls.add(call);
        return {
          'initialDelayMs': 300000,
          'nativeStartedAtMs': now.millisecondsSinceEpoch,
          'wakeDueAtMs': now
              .subtract(const Duration(minutes: 2))
              .millisecondsSinceEpoch,
          'nativeLateByMs': 120000,
          'deviceIdle': true,
          'powerSave': true,
          'backgroundRestricted': false,
          'ignoredContent': 'private native content',
        };
      });
      addTearDown(
        () =>
            messenger.setMockMethodCallHandler(SchedulePlatform.channel, null),
      );
      await SchedulePlatform(
        jobs,
        platform: TargetPlatform.android,
        wakeTitle: () => 'title',
        wakeBody: () => 'body',
      ).register();
      expect(calls.single.method, 'register');
      expect(calls.single.arguments, {
        'dueAtMs': now.add(const Duration(minutes: 5)).millisecondsSinceEpoch,
      });
      expect(logs.join(), contains('event=agent.schedule_wake.ok'));
      expect(logs.join(), contains('policy=workmanager_one_off'));
      expect(logs.join(), contains('exact=false'));
      expect(logs.join(), contains('initialDelayMs=300000'));
      expect(logs.join(), contains('nativeLateByMs=120000'));
      expect(logs.join(), contains('deviceIdle=true'));
      expect(logs.join(), contains('powerSave=true'));
      expect(logs.join(), isNot(contains('private native content')));
      expect(logs.join(), isNot(contains('private scheduled prompt')));
    },
  );

  test('Android wake refusal logs a safe code and the failed phase', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final jobs = AgentScheduleJobRepository(db);
    await jobs.create(
      prompt: 'private failure prompt',
      scheduleExpr: 'every 5m',
      scheduleKind: 'interval',
      timeZone: 'UTC',
      nextDueAt: DateTime.utc(2026, 10, 24),
      conversationId: null,
    );
    final logs = <String>[];
    final previousPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    addTearDown(() => debugPrint = previousPrint);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SchedulePlatform.channel, (call) async {
      throw PlatformException(
        code: 'agent_cron_failure_unclassified',
        message: 'private native failure text',
      );
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SchedulePlatform.channel, null),
    );
    await expectLater(
      SchedulePlatform(
        jobs,
        platform: TargetPlatform.android,
        wakeTitle: () => 'title',
        wakeBody: () => 'body',
      ).register(),
      throwsA(isA<PlatformException>()),
    );
    final failure = logs.where(
      (line) => line.contains('event=agent.schedule_wake.failed'),
    );
    expect(failure, hasLength(1));
    expect(failure.single, contains('phase=register'));
    expect(failure.single, contains('errorCode=agent_cron_platform_failed'));
    expect(failure.single, contains('errorRuntimeType=ApplicationError'));
    expect(logs.join(), isNot(contains('private')));
  });

  group('Linux time zone', () {
    final cases =
        <
          ({
            String label,
            String? configured,
            String? localtime,
            Object? timezone,
            String expected,
            bool degraded,
          })
        >[
          (
            label: 'TZ takes priority without file reads',
            configured: 'Asia/Tokyo',
            localtime: '/usr/share/zoneinfo/Europe/Zagreb',
            timezone: 'America/New_York',
            expected: 'Asia/Tokyo',
            degraded: false,
          ),
          for (final target in [
            '/usr/share/zoneinfo/Europe/Zagreb',
            '/etc/../usr/share/zoneinfo/Europe/Zagreb',
            '/usr/share/zoneinfo/posix/Europe/Zagreb',
            '/usr/share/zoneinfo/right/Europe/Zagreb',
          ])
            (
              label: 'localtime resolves to $target with no TZ',
              configured: null,
              localtime: target,
              timezone: 'America/New_York',
              expected: 'Europe/Zagreb',
              degraded: false,
            ),
          for (final configured in ['', 'Private/Unknown', 'CET-1CEST'])
            (
              label: 'unusable TZ falls through ($configured)',
              configured: configured,
              localtime: '/usr/share/zoneinfo/Australia/Sydney',
              timezone: null,
              expected: 'Australia/Sydney',
              degraded: false,
            ),
          for (final configured in [
            ':Europe/Zagreb',
            ':/usr/share/zoneinfo/Europe/Zagreb',
          ])
            (
              label: 'POSIX TZ name or path ($configured)',
              configured: configured,
              localtime: null,
              timezone: null,
              expected: 'Europe/Zagreb',
              degraded: false,
            ),
          for (final localtime in [
            null,
            '/etc/localtime',
            '/usr/share/zoneinfo/Private/Unknown',
          ])
            (
              label: 'timezone file recovers from localtime ($localtime)',
              configured: null,
              localtime: localtime,
              timezone: '  America/Argentina/Buenos_Aires\n',
              expected: 'America/Argentina/Buenos_Aires',
              degraded: false,
            ),
          (
            label: 'an explicit UTC source is not degraded',
            configured: 'UTC',
            localtime: null,
            timezone: null,
            expected: 'UTC',
            degraded: false,
          ),
          for (final timezone in [null, '', 'Private/Unknown'])
            (
              label: 'unusable host sources use UTC ($timezone)',
              configured: 'Private/Unknown',
              localtime: '/etc/localtime',
              timezone: timezone,
              expected: 'UTC',
              degraded: true,
            ),
          (
            label: 'both file reads fail',
            configured: null,
            localtime: null,
            timezone: null,
            expected: 'UTC',
            degraded: true,
          ),
          (
            label: 'corrupt timezone text uses UTC',
            configured: null,
            localtime: null,
            timezone: const FormatException('Synthetic invalid UTF8'),
            expected: 'UTC',
            degraded: true,
          ),
        ];

    for (final scenario in cases) {
      test(scenario.label, () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final files = _HostFiles(
          resolved: {
            if (scenario.localtime != null)
              '/etc/localtime': scenario.localtime!,
          },
          contents: {
            if (scenario.timezone != null) '/etc/timezone': scenario.timezone!,
          },
        );
        final lines = <String>[];
        final previous = debugPrint;
        debugPrint = (String? message, {int? wrapWidth}) {
          if (message != null) lines.add(message);
        };
        addTearDown(() => debugPrint = previous);
        final platform = SchedulePlatform(
          AgentScheduleJobRepository(db),
          platform: TargetPlatform.linux,
          environment: {
            if (scenario.configured != null) 'TZ': scenario.configured!,
          },
          file: files.file,
          wakeTitle: () => 'Synthetic title',
          wakeBody: () => 'Synthetic body',
        );

        expect(await platform.timeZone(), scenario.expected);
        final degraded = lines.where(
          (line) => line.contains('event=agent.runtime_schedule_zone.degraded'),
        );
        expect(degraded.length, scenario.degraded ? 1 : 0);
        expect(lines.join(), isNot(contains('Private/Unknown')));
        expect(lines.join(), isNot(contains('/etc/')));
        if (scenario.label.startsWith('TZ takes priority')) {
          expect(files.reads, isEmpty);
        }
        if (scenario.localtime?.contains('Europe/Zagreb') ?? false) {
          if (scenario.configured == null) {
            expect(files.reads, ['resolve:/etc/localtime']);
          }
        }
        if (scenario.label == 'both file reads fail') {
          expect(
            degraded.single,
            contains('localtimeError=FileSystemException'),
          );
          expect(
            degraded.single,
            contains('timezoneError=FileSystemException'),
          );
        }
      });
    }
  });

  group('macOS time zone', () {
    for (final zone in ['', 'Private/Unknown', 'CET-1CEST']) {
      test('unverifiable explicit TZ ($zone) refuses with safe logs', () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final files = _HostFiles(
          resolved: {'/etc/localtime': '/var/db/timezone/zoneinfo/Asia/Tokyo'},
          contents: {},
        );
        final logs = <String>[];
        final previous = debugPrint;
        debugPrint = (String? message, {int? wrapWidth}) {
          if (message != null) logs.add(message);
        };
        addTearDown(() => debugPrint = previous);
        await expectLater(
          SchedulePlatform(
            AgentScheduleJobRepository(db),
            platform: TargetPlatform.macOS,
            environment: {'TZ': zone},
            file: files.file,
            wakeTitle: () => 'title',
            wakeBody: () => 'body',
          ).timeZone(),
          throwsA(isA<ScheduleTimeZoneUnavailable>()),
        );
        expect(files.reads, isEmpty);
        expect(logs.join(), contains('macos_zone_discovery'));
        expect(
          logs.join(),
          contains('errorCode=agent_cron_timezone_unavailable'),
        );
        expect(logs.join(), isNot(contains('Private/Unknown')));
        expect(logs.join(), isNot(contains('CET-1CEST')));
      });
    }

    for (final zone in ['UTC', ':Asia/Tokyo']) {
      test('explicit TZ $zone takes priority without file reads', () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final files = _HostFiles(resolved: {}, contents: {});
        final platform = SchedulePlatform(
          AgentScheduleJobRepository(db),
          platform: TargetPlatform.macOS,
          environment: {'TZ': zone},
          file: files.file,
          wakeTitle: () => 'title',
          wakeBody: () => 'body',
        );
        expect(await platform.timeZone(), zone.replaceFirst(':', ''));
        expect(files.reads, isEmpty);
      });
    }

    for (final zone in ['Europe/Zagreb', 'Europe/London']) {
      test('unset TZ discovers $zone and preserves summer rules', () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final files = _HostFiles(
          resolved: {'/etc/localtime': '/var/db/timezone/zoneinfo/$zone'},
          contents: {},
        );
        final platform = SchedulePlatform(
          AgentScheduleJobRepository(db),
          platform: TargetPlatform.macOS,
          environment: const {},
          file: files.file,
          wakeTitle: () => 'title',
          wakeBody: () => 'body',
        );
        final discovered = await platform.timeZone();
        expect(discovered, zone);
        expect(files.reads, ['resolve:/etc/localtime']);
        final schedule = parseSchedule(
          '0 9 * * *',
          timeZone: discovered,
          now: DateTime.utc(2026, 1),
        );
        final winterHour = zone == 'Europe/Zagreb' ? 8 : 9;
        expect(
          schedule.nextAfter(DateTime.utc(2026, 1, 2)),
          DateTime.utc(2026, 1, 2, winterHour),
        );
        expect(
          schedule.nextAfter(DateTime.utc(2026, 7, 2)),
          DateTime.utc(2026, 7, 2, winterHour - 1),
        );
      });
    }

    for (final target in <String?>[
      null,
      '/etc/localtime',
      '/var/db/timezone/zoneinfo/Private/Unknown',
    ]) {
      test('unverifiable localtime ($target) refuses with safe logs', () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final files = _HostFiles(
          resolved: {'/etc/localtime': ?target},
          contents: {},
        );
        final logs = <String>[];
        final previous = debugPrint;
        debugPrint = (String? message, {int? wrapWidth}) {
          if (message != null) logs.add(message);
        };
        addTearDown(() => debugPrint = previous);
        await expectLater(
          SchedulePlatform(
            AgentScheduleJobRepository(db),
            platform: TargetPlatform.macOS,
            environment: const {},
            file: files.file,
            wakeTitle: () => 'title',
            wakeBody: () => 'body',
          ).timeZone(),
          throwsA(isA<ScheduleTimeZoneUnavailable>()),
        );
        expect(logs.join(), contains('macos_zone_discovery'));
        expect(
          logs.join(),
          contains('errorCode=agent_cron_timezone_unavailable'),
        );
        expect(logs.join(), contains('failureType='));
        expect(logs.join(), isNot(contains('Private/Unknown')));
        expect(logs.join(), isNot(contains('/etc/')));
      });
    }
  });

  for (final host in [TargetPlatform.android, TargetPlatform.iOS]) {
    test('$host still asks the native channel for its time zone', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final calls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SchedulePlatform.channel, (call) async {
            calls.add(call.method);
            return 'Pacific/Auckland';
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SchedulePlatform.channel, null),
      );
      final platform = SchedulePlatform(
        AgentScheduleJobRepository(db),
        platform: host,
        environment: const {'TZ': 'Europe/Zagreb'},
        file: (_) => throw StateError('Mobile must not read Linux files'),
        wakeTitle: () => 'Synthetic title',
        wakeBody: () => 'Synthetic body',
      );
      expect(await platform.timeZone(), 'Pacific/Auckland');
      expect(calls, ['timeZone']);
    });
  }

  for (final status in ['due', 'claimed', 'started']) {
    test('Android keeps one-shot worker while occurrence is $status', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final now = DateTime.utc(2026, 10, 17);
      final jobs = AgentScheduleJobRepository(db, clock: () => now);
      final job = await jobs.create(
        prompt: 'Synthetic scheduled reply',
        scheduleExpr: '2026-10-17T00:00:00Z',
        scheduleKind: 'once',
        timeZone: 'UTC',
        nextDueAt: now,
        repeatRemaining: 1,
        conversationId: null,
      );
      final claim = (await jobs.claim(
        job: job,
        dueAt: now,
        nextDueAt: null,
        trigger: 'androidWorker',
        now: now,
      ))!;
      await (db.update(db.agentScheduleOccurrences)
            ..where((row) => row.id.equals(claim.occurrence.id)))
          .write(AgentScheduleOccurrencesCompanion(status: Value(status)));
      final calls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SchedulePlatform.channel, (call) async {
            calls.add(call.method);
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SchedulePlatform.channel, null),
      );
      final platform = SchedulePlatform(
        jobs,
        platform: TargetPlatform.android,
        wakeTitle: () => 'Synthetic title',
        wakeBody: () => 'Synthetic body',
      );
      await platform.register();
      expect(calls, ['register']);
      await (db.update(
        db.agentScheduleOccurrences,
      )..where((row) => row.id.equals(claim.occurrence.id))).write(
        const AgentScheduleOccurrencesCompanion(status: Value('completed')),
      );
      await platform.register();
      expect(calls, ['register', 'unregister']);
    });
  }
}

final class _HostFiles {
  _HostFiles({required this.resolved, required this.contents});

  final Map<String, String> resolved;
  final Map<String, Object> contents;
  final reads = <String>[];

  File file(String path) => _HostFile(path, this);

  String read(Map<String, Object> source, String path, String operation) {
    reads.add('$operation:$path');
    final value = source[path];
    if (value == null) {
      throw FileSystemException('Synthetic missing or unreadable file', path);
    }
    if (value is String) return value;
    throw value;
  }
}

final class _HostFile extends Fake implements File {
  _HostFile(this.path, this.host);

  @override
  final String path;
  final _HostFiles host;

  @override
  Future<String> resolveSymbolicLinks() async =>
      host.read(host.resolved, path, 'resolve');

  @override
  Future<String> readAsString({Encoding encoding = utf8}) async =>
      host.read(host.contents, path, 'read');
}
