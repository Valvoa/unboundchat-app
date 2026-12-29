// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/analytics_upload_failure.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({
      AnalyticsService.enabledPreferenceKey: true,
      'analytics_enabled_explicit': true,
    });
  });

  Future<AppLogger> loggerInTempDir({int Function()? trailClock}) async {
    final directory = await Directory.systemTemp.createTemp(
      'unboundchat-event-context-',
    );
    addTearDown(() async {
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });
    final file = File('${directory.path}/app_logs.txt');
    await file.create();
    return AppLogger.forTesting(logFile: file, trailClock: trailClock);
  }

  test(
    'local transport reports reach the file but never a remote sink or breadcrumb',
    () async {
      final calls = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (_, params) async {
          calls.add(Map<String, dynamic>.from(params));
          return 'recorded';
        },
      );
      await analytics.initialize();
      calls.clear();
      final logger = await loggerInTempDir();
      final breadcrumbs = <String>[];
      logger.installRemoteSink(analytics);
      logger.installBreadcrumbSink(
        (event, {category, type, data}) => breadcrumbs.add(event),
      );
      addTearDown(logger.clearRemoteSink);
      addTearDown(logger.clearBreadcrumbSink);
      final failure = AnalyticsUploadFailure.from(
        const SocketException('Failed host lookup: PRIVATE_HOST'),
      );
      for (final releaseVisible in [false, true]) {
        logger.event(
          LogEvents.analyticsRemoteUploadDegraded,
          fields: {'rpc': LogValue.token('record_app_log_v2')},
          error: failure,
          releaseVisible: releaseVisible,
          localErrorDetail: true,
        );
      }
      await logger.waitForPendingWrites();
      final content = await logger.getLogContent();
      expect(
        RegExp('event=analytics.remote_upload.degraded').allMatches(content),
        hasLength(2),
      );
      expect(content, contains('socketFault=dns'));
      expect(content, isNot(contains('PRIVATE_HOST')));
      expect(calls, isEmpty);
      expect(breadcrumbs, isEmpty);
    },
  );

  test('info events become breadcrumbs while trace events do not', () async {
    final logger = await loggerInTempDir();
    final breadcrumbs = <({String event, Map<String, Object?>? data})>[];
    logger.installBreadcrumbSink((eventName, {category, type, data}) {
      breadcrumbs.add((event: eventName, data: data));
    });
    addTearDown(logger.clearBreadcrumbSink);

    logger.event(
      const LogEvent(
        LogSubsystem.sync,
        'push',
        LogOutcome.started,
        category: LogCategory.sync,
      ),
      fields: {'attempt': LogValue.count(2)},
    );
    logger.event(
      const LogEvent(
        LogSubsystem.sync,
        'push_detail',
        LogOutcome.trace,
        category: LogCategory.sync,
      ),
    );

    expect(breadcrumbs, hasLength(1));
    expect(breadcrumbs.single.event, 'sync.push.started');
    expect(breadcrumbs.single.data, {'attempt': '2'});
  });

  test('no breadcrumb sink is a no-op', () async {
    final logger = await loggerInTempDir();
    logger.clearBreadcrumbSink();

    expect(
      () => logger.event(
        const LogEvent(
          LogSubsystem.sync,
          'push',
          LogOutcome.started,
          category: LogCategory.sync,
        ),
      ),
      returnsNormally,
    );
  });

  test('trail retains newest twenty and obeys its wire contract', () {
    var now = 1000;
    final trail = AppEventTrail(clock: () => now);
    for (var index = 0; index < 25; index++) {
      trail.record('sync.step_$index.observed');
      now += 10;
    }

    final encoded = trail.encode()!;
    final entries = encoded.split('+');
    expect(entries, hasLength(20));
    expect(entries.first, 'sync.step_5.observed-0');
    expect(entries.last, 'sync.step_24.observed-190');
    expect(encoded, matches(RegExp(r'^[A-Za-z0-9_.+-]{1,1024}$')));
  });

  test('trail length pressure drops oldest entries first', () {
    var now = 0;
    final trail = AppEventTrail(clock: () => now);
    for (var index = 0; index < 20; index++) {
      final padding = List.filled(65, 'x').join();
      trail.record('sync.${padding}_$index.observed');
      now += 5;
    }

    final encoded = trail.encode()!;
    final indexes = encoded
        .split('+')
        .map(
          (entry) =>
              int.parse(RegExp(r'_(\d+)\.observed-').firstMatch(entry)![1]!),
        )
        .toList();
    expect(encoded.length, lessThanOrEqualTo(AppEventTrail.maxEncodedLength));
    expect(encoded, matches(RegExp(r'^[A-Za-z0-9_.+-]{1,1024}$')));
    expect(indexes.first, greaterThan(0));
    expect(indexes.last, 19);
    expect(
      indexes,
      orderedEquals(
        List.generate(20 - indexes.first, (i) => i + indexes.first),
      ),
    );
  });

  test('empty trail is absent instead of an invalid empty string', () {
    expect(AppEventTrail().encode(), isNull);
  });

  test('trail rides on a forwarded error but not info handling', () async {
    final calls = <Map<String, dynamic>>[];
    final analytics = AnalyticsService(
      emitRemotely: true,
      rpc: (name, parameters) async {
        calls.add(Map<String, dynamic>.from(parameters));
        return 'recorded';
      },
    );
    await analytics.initialize();
    calls.clear();

    final times = <int>[1000, 1120];
    final logger = await loggerInTempDir(trailClock: () => times.removeAt(0));
    final breadcrumbs = <Map<String, Object?>?>[];
    logger.installRemoteSink(analytics);
    logger.installBreadcrumbSink((eventName, {category, type, data}) {
      breadcrumbs.add(data);
    });
    addTearDown(logger.clearRemoteSink);
    addTearDown(logger.clearBreadcrumbSink);

    logger.event(
      const LogEvent(
        LogSubsystem.sync,
        'push',
        LogOutcome.started,
        category: LogCategory.sync,
      ),
      fields: {'phase': LogValue.token('prepare')},
    );
    logger.event(
      const LogEvent(
        LogSubsystem.sync,
        'push',
        LogOutcome.failed,
        category: LogCategory.sync,
      ),
      fields: {'phase': LogValue.token('send')},
    );
    await Future<void>.delayed(Duration.zero);
    await logger.waitForPendingWrites();

    expect(calls, hasLength(1));
    expect(calls.single['p_fields'], {
      'phase': 'send',
      'trail': 'sync.push.started-0+sync.push.failed-120',
    });
    expect(breadcrumbs, hasLength(2));
    expect(breadcrumbs.first, isNot(contains('trail')));
  });
}
