// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/analytics/process_exit_reasons.dart';
import 'package:unboundchat/services/analytics/unclean_shutdown_marker.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('UncleanShutdownMarker', () {
    test(
      'a previous unclean run reports once with its version fields',
      () async {
        final storage = _FakeStorage(
          state: const UncleanShutdownMarkerState(
            cleanlyExited: false,
            appVersion: '1.5.90',
            buildNumber: '475',
          ),
        );
        final logs = _LogCapture();
        final marker = UncleanShutdownMarker(storage: storage, logger: logs);

        await marker.recordLaunch(
          appVersion: '1.5.91',
          buildNumber: '476',
          platform: 'windows',
        );
        await marker.recordLaunch(
          appVersion: '1.5.91',
          buildNumber: '476',
          platform: 'windows',
        );

        final reports = logs.entries
            .where(
              (entry) =>
                  entry.event == LogEvents.performanceUncleanShutdownDegraded,
            )
            .toList();
        expect(reports, hasLength(1));
        expect(reports.single.fields['previousVersion']?.encoded, '1_5_90');
        expect(reports.single.fields['previousBuild']?.encoded, '475');
        expect(reports.single.fields['platform']?.encoded, 'windows');
        expect(storage.state?.appVersion, '1.5.91');
        expect(storage.state?.buildNumber, '476');
        expect(storage.state?.cleanlyExited, isFalse);
      },
    );

    test('a clean previous run reports nothing', () async {
      final storage = _FakeStorage();
      final logs = _LogCapture();
      final marker = UncleanShutdownMarker(storage: storage, logger: logs);

      await marker.recordLaunch(
        appVersion: '1.5.91',
        buildNumber: '476',
        platform: 'windows',
      );

      expect(
        logs.entries.where(
          (entry) =>
              entry.event == LogEvents.performanceUncleanShutdownDegraded,
        ),
        isEmpty,
      );
    });

    test(
      'clean exit clears before flush and the next launch is silent',
      () async {
        final operations = <String>[];
        final storage = _FakeStorage(
          state: const UncleanShutdownMarkerState(
            cleanlyExited: false,
            appVersion: '1.5.91',
            buildNumber: '476',
          ),
          operations: operations,
        );
        final exitLogs = _LogCapture();
        final marker = UncleanShutdownMarker(
          storage: storage,
          logger: exitLogs,
        );

        await marker.clearThenFlush(() async {
          operations.add('flush');
        });

        expect(operations, ['clear', 'flush']);
        expect(storage.state, isNull);

        final nextLaunchLogs = _LogCapture();
        final nextLaunchMarker = UncleanShutdownMarker(
          storage: storage,
          logger: nextLaunchLogs,
        );
        await nextLaunchMarker.recordLaunch(
          appVersion: '1.5.91',
          buildNumber: '476',
          platform: 'windows',
        );
        expect(
          nextLaunchLogs.entries.where(
            (entry) =>
                entry.event == LogEvents.performanceUncleanShutdownDegraded,
          ),
          isEmpty,
        );
      },
    );

    test(
      'a marker write failure does not break startup and is logged',
      () async {
        final storage = _FakeStorage(throwOnWrite: true);
        final logs = _LogCapture();
        final marker = UncleanShutdownMarker(storage: storage, logger: logs);

        await expectLater(
          marker.recordLaunch(
            appVersion: '1.5.91',
            buildNumber: '476',
            platform: 'windows',
          ),
          completes,
        );

        final failures = logs.entries.where(
          (entry) => entry.event == LogEvents.performanceStartupStepFailed,
        );
        expect(failures, hasLength(1));
        expect(
          failures.single.fields['step']?.encoded,
          'unclean_shutdown_marker_write',
        );
        expect(failures.single.error, isA<StateError>());
      },
    );
  });

  group('UncleanShutdownMarker on mobile', () {
    final t0 = DateTime.utc(2026, 9, 20, 12);

    Future<_FakeStorage> previousRun({
      required String platform,
      List<AppLifecycleState> transitions = const [],
      String version = '1.5.91',
      String build = '476',
      ProcessExitReasonSource? exitReasons,
    }) async {
      final storage = _FakeStorage();
      final marker = UncleanShutdownMarker(
        storage: storage,
        logger: _LogCapture(),
        clock: () => t0,
        exitReasons: exitReasons,
      );
      await marker.recordLaunch(
        appVersion: version,
        buildNumber: build,
        platform: platform,
      );
      for (final state in transitions) {
        await marker.recordLifecycleState(state);
      }
      return storage;
    }

    Future<_LogCapture> nextLaunch(
      _FakeStorage storage, {
      required String platform,
      Duration after = const Duration(minutes: 15),
      String version = '1.5.91',
      String build = '476',
      ProcessExitReasonSource? exitReasons,
      Duration exitReasonTimeout = const Duration(seconds: 2),
    }) async {
      final logs = _LogCapture();
      await UncleanShutdownMarker(
        storage: storage,
        logger: logs,
        clock: () => t0.add(after),
        exitReasons: exitReasons,
        exitReasonTimeout: exitReasonTimeout,
      ).recordLaunch(
        appVersion: version,
        buildNumber: build,
        platform: platform,
      );
      return logs;
    }

    test(
      'Back with only inactive recreates the engine in the same process',
      () async {
        const channel = MethodChannel(
          MethodChannelProcessExitReasonSource.channelName,
        );
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(
          channel,
          (call) async => switch (call.method) {
            'currentProcessFingerprint' => {
              'pid': 101,
              'startElapsedRealtimeMs': 5000,
              'bootCount': 3,
            },
            'recentExitReasons' => {'supported': true, 'records': <Object>[]},
            _ => throw StateError('Unexpected method'),
          },
        );
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        const source = MethodChannelProcessExitReasonSource();
        final storage = await previousRun(
          platform: 'android',
          transitions: [AppLifecycleState.resumed, AppLifecycleState.inactive],
          exitReasons: source,
        );
        expect(storage.state?.lifecycle, UncleanShutdownLifecycle.foreground);
        const fingerprint = ProcessFingerprint(
          pid: 101,
          startElapsedRealtimeMs: 5000,
          bootCount: 3,
        );
        expect(storage.state?.processFingerprint, fingerprint);
        final logs = await nextLaunch(
          storage,
          platform: 'android',
          exitReasons: source,
        );
        expect(logs.of(LogEvents.performanceUncleanShutdownDegraded), isEmpty);
        expect(logs.of(LogEvents.performanceProcessDeathObserved), isEmpty);
        expect(
          logs.entries.where(
            (entry) =>
                entry.event.id == 'performance.engine_recreated.observed',
          ),
          hasLength(1),
        );
        expect(
          logs
              .of(LogEvents.performanceEngineRecreatedObserved)
              .single
              .fields
              .keys,
          ['state', 'platform'],
        );
        expect(storage.state?.processFingerprint, fingerprint);
      },
    );

    test('a death in the background is an observation, not degraded', () async {
      final storage = await previousRun(
        platform: 'android',
        transitions: [AppLifecycleState.hidden, AppLifecycleState.paused],
      );

      final logs = await nextLaunch(storage, platform: 'android');

      expect(logs.of(LogEvents.performanceUncleanShutdownDegraded), isEmpty);
      final death = logs.of(LogEvents.performanceProcessDeathObserved).single;
      expect(death.fields['state']?.encoded, 'background');
      expect(death.fields['backgroundedMs']?.encoded, '600000');
      expect(death.fields['versionChanged']?.encoded, 'false');
      expect(death.fields['platform']?.encoded, 'android');
    });

    const firstFingerprint = ProcessFingerprint(
      pid: 101,
      startElapsedRealtimeMs: 5000,
      bootCount: 3,
    );
    const nextFingerprint = ProcessFingerprint(
      pid: 101,
      startElapsedRealtimeMs: 6000,
      bootCount: 3,
    );

    test('a different process still reports a foreground shutdown', () async {
      final storage = await previousRun(
        platform: 'android',
        transitions: [AppLifecycleState.inactive],
        exitReasons: _FakeFingerprintSource(firstFingerprint),
      );
      final logs = await nextLaunch(
        storage,
        platform: 'android',
        exitReasons: _FakeFingerprintSource(nextFingerprint),
      );
      expect(
        logs.of(LogEvents.performanceUncleanShutdownDegraded),
        hasLength(1),
      );
      expect(storage.state?.processFingerprint, nextFingerprint);
      expect(
        logs.entries.where(
          (entry) => entry.event.id == 'performance.engine_recreated.observed',
        ),
        isEmpty,
      );
    });

    for (final fingerprint in [firstFingerprint, nextFingerprint]) {
      for (final reason in ['crash', 'crash_native', 'anr']) {
        test(
          'OS $reason wins with ${fingerprint == firstFingerprint ? 'same' : 'different'} process identity',
          () async {
            final storage = await previousRun(
              platform: 'android',
              transitions: [AppLifecycleState.inactive],
              exitReasons: _FakeFingerprintSource(firstFingerprint),
            );
            final logs = await nextLaunch(
              storage,
              platform: 'android',
              exitReasons: _FakeFingerprintSource(
                fingerprint,
                records: [
                  ProcessExitRecord(
                    reason: reason,
                    importance: 'foreground',
                    status: 1,
                    timestampMs: t0
                        .add(const Duration(seconds: 1))
                        .millisecondsSinceEpoch,
                    pssKb: 0,
                  ),
                ],
              ),
            );
            final report = logs.of(
              LogEvents.performanceUncleanShutdownDegraded,
            );
            expect(report, hasLength(1));
            expect(report.single.fields['exitReason']?.encoded, reason);
            expect(
              logs.entries.where(
                (entry) =>
                    entry.event.id == 'performance.engine_recreated.observed',
              ),
              isEmpty,
            );
          },
        );
      }
    }

    // `am force-stop`, Force stop in Settings, a swipe from Recents, a
    // permission revoke or an app update end the process on request. The
    // 1.5.156 phone check logged such a stop as an unclean shutdown.
    for (final reason in [
      'user_requested',
      'user_stopped',
      'permission_change',
      'package_state_change',
      'package_updated',
    ]) {
      test('a foreground $reason stop is an observed exit', () async {
        final storage = await previousRun(
          platform: 'android',
          transitions: [AppLifecycleState.resumed],
          exitReasons: _FakeFingerprintSource(firstFingerprint),
        );
        final logs = await nextLaunch(
          storage,
          platform: 'android',
          exitReasons: _FakeFingerprintSource(
            nextFingerprint,
            records: [
              ProcessExitRecord(
                reason: reason,
                importance: 'foreground',
                status: 0,
                timestampMs: t0
                    .add(const Duration(seconds: 1))
                    .millisecondsSinceEpoch,
                pssKb: 0,
              ),
            ],
          ),
        );
        expect(logs.of(LogEvents.performanceUncleanShutdownDegraded), isEmpty);
        final death = logs.of(LogEvents.performanceProcessDeathObserved).single;
        expect(death.fields['state']?.encoded, 'foreground');
        expect(death.fields['versionChanged']?.encoded, 'false');
        expect(death.fields['exitReason']?.encoded, reason);
        expect(death.fields['exitImportance']?.encoded, 'foreground');
        expect(death.fields, isNot(contains('backgroundedMs')));
      });
    }

    // The OS ended a foreground process on its own initiative: still degraded.
    for (final reason in ['low_memory', 'signaled', 'other', 'exit_self']) {
      test('a foreground $reason death stays degraded', () async {
        final storage = await previousRun(
          platform: 'android',
          transitions: [AppLifecycleState.resumed],
          exitReasons: _FakeFingerprintSource(firstFingerprint),
        );
        final logs = await nextLaunch(
          storage,
          platform: 'android',
          exitReasons: _FakeFingerprintSource(
            nextFingerprint,
            records: [
              ProcessExitRecord(
                reason: reason,
                importance: 'foreground',
                status: 9,
                timestampMs: t0
                    .add(const Duration(seconds: 1))
                    .millisecondsSinceEpoch,
                pssKb: 0,
              ),
            ],
          ),
        );
        expect(logs.of(LogEvents.performanceProcessDeathObserved), isEmpty);
        final report = logs
            .of(LogEvents.performanceUncleanShutdownDegraded)
            .single;
        expect(report.fields['exitReason']?.encoded, reason);
      });
    }

    test(
      'an old marker with no fingerprint keeps the foreground report',
      () async {
        final storage = await previousRun(platform: 'android');
        final logs = await nextLaunch(
          storage,
          platform: 'android',
          exitReasons: _FakeFingerprintSource(firstFingerprint),
        );
        expect(
          logs.of(LogEvents.performanceUncleanShutdownDegraded),
          hasLength(1),
        );
      },
    );

    test('a missing current fingerprint keeps the foreground report', () async {
      final storage = await previousRun(
        platform: 'android',
        exitReasons: _FakeFingerprintSource(firstFingerprint),
      );
      final logs = await nextLaunch(
        storage,
        platform: 'android',
        exitReasons: _FakeFingerprintSource(null),
      );
      expect(
        logs.of(LogEvents.performanceUncleanShutdownDegraded),
        hasLength(1),
      );
    });

    test('a failed fingerprint query keeps the foreground report', () async {
      final storage = await previousRun(
        platform: 'android',
        exitReasons: _FakeFingerprintSource(firstFingerprint),
      );
      final logs = await nextLaunch(
        storage,
        platform: 'android',
        exitReasons: _FakeFingerprintSource(
          null,
          error: StateError('unavailable'),
        ),
      );
      expect(
        logs.of(LogEvents.performanceUncleanShutdownDegraded),
        hasLength(1),
      );
    });

    test(
      'a fingerprint timeout stays unknown and still checks crash evidence',
      () async {
        final storage = await previousRun(
          platform: 'android',
          exitReasons: _FakeFingerprintSource(firstFingerprint),
        );
        final logs = await nextLaunch(
          storage,
          platform: 'android',
          exitReasonTimeout: const Duration(milliseconds: 1),
          exitReasons: _FakeFingerprintSource(
            null,
            pending: Completer<ProcessFingerprint?>().future,
            records: [
              ProcessExitRecord(
                reason: 'crash_native',
                importance: 'foreground',
                status: 1,
                timestampMs: t0
                    .add(const Duration(seconds: 1))
                    .millisecondsSinceEpoch,
                pssKb: 0,
              ),
            ],
          ),
        );
        final reports = logs.of(LogEvents.performanceUncleanShutdownDegraded);
        expect(reports, hasLength(1));
        expect(reports.single.fields['exitReason']?.encoded, 'crash_native');
      },
    );

    for (final platform in ['windows', 'ios']) {
      test('$platform never requests the Android fingerprint', () async {
        final source = _FakeFingerprintSource(firstFingerprint);
        final storage = await previousRun(
          platform: platform,
          exitReasons: source,
        );
        final logs = await nextLaunch(
          storage,
          platform: platform,
          exitReasons: source,
        );
        expect(source.fingerprintRequests, 0);
        expect(
          logs.of(LogEvents.performanceUncleanShutdownDegraded),
          hasLength(1),
        );
      });
    }

    test(
      'Back detaches the engine without reporting a foreground crash',
      () async {
        final storage = await previousRun(
          platform: 'android',
          transitions: [AppLifecycleState.resumed, AppLifecycleState.detached],
        );
        final logs = await nextLaunch(storage, platform: 'android');
        expect(logs.of(LogEvents.performanceUncleanShutdownDegraded), isEmpty);
        expect(storage.state?.lifecycle, UncleanShutdownLifecycle.foreground);
      },
    );

    test(
      'an OS crash after detach still reports a real shutdown fault',
      () async {
        final storage = await previousRun(
          platform: 'android',
          transitions: [AppLifecycleState.detached],
        );
        final logs = await nextLaunch(
          storage,
          platform: 'android',
          exitReasons: _FakeExitSource([
            ProcessExitRecord(
              reason: 'crash_native',
              importance: 'foreground',
              status: 1,
              timestampMs: t0
                  .add(const Duration(seconds: 1))
                  .millisecondsSinceEpoch,
              pssKb: 0,
            ),
          ]),
        );
        final report = logs.of(LogEvents.performanceUncleanShutdownDegraded);
        expect(report, hasLength(1));
        expect(report.single.fields['exitReason']?.encoded, 'crash_native');
      },
    );

    test('a death in the foreground is still degraded', () async {
      final storage = await previousRun(
        platform: 'android',
        transitions: [
          AppLifecycleState.paused,
          AppLifecycleState.resumed,
          AppLifecycleState.inactive,
        ],
      );

      final logs = await nextLaunch(storage, platform: 'ios');

      expect(logs.of(LogEvents.performanceProcessDeathObserved), isEmpty);
      final report = logs.of(LogEvents.performanceUncleanShutdownDegraded);
      expect(report, hasLength(1));
      expect(report.single.fields['state']?.encoded, 'foreground');
    });

    test('a version change is never degraded', () async {
      final foreground = await previousRun(platform: 'android');
      final logs = await nextLaunch(
        foreground,
        platform: 'android',
        version: '1.5.92',
        build: '477',
      );
      expect(logs.of(LogEvents.performanceUncleanShutdownDegraded), isEmpty);
      final death = logs.of(LogEvents.performanceProcessDeathObserved).single;
      expect(death.fields['versionChanged']?.encoded, 'true');
      expect(death.fields['state']?.encoded, 'foreground');

      // A marker written before lifecycle tracking existed has no state.
      final legacy = _FakeStorage(
        state: const UncleanShutdownMarkerState(
          cleanlyExited: false,
          appVersion: '1.5.91',
          buildNumber: '476',
        ),
      );
      final upgradeLogs = await nextLaunch(
        legacy,
        platform: 'android',
        build: '477',
      );
      expect(
        upgradeLogs.of(LogEvents.performanceUncleanShutdownDegraded),
        isEmpty,
      );
      expect(
        upgradeLogs
            .of(LogEvents.performanceProcessDeathObserved)
            .single
            .fields['state']
            ?.encoded,
        'unknown',
      );
    });

    test('desktop ignores lifecycle and reports exactly as before', () async {
      final storage = await previousRun(
        platform: 'windows',
        transitions: [AppLifecycleState.hidden, AppLifecycleState.paused],
      );
      expect(storage.operations, ['read', 'write']);
      expect(storage.state?.lifecycle, isNull);
      expect(storage.state?.backgroundedAtMs, isNull);

      final logs = await nextLaunch(
        storage,
        platform: 'windows',
        version: '1.5.92',
      );

      expect(logs.of(LogEvents.performanceProcessDeathObserved), isEmpty);
      final report = logs.of(LogEvents.performanceUncleanShutdownDegraded);
      expect(report.single.fields.keys, [
        'previousVersion',
        'previousBuild',
        'platform',
      ]);
      expect(storage.state?.lifecycle, isNull);
    });

    test(
      'one write per real transition, never before the launch read',
      () async {
        final operations = <String>[];
        final storage = _FakeStorage(
          state: const UncleanShutdownMarkerState(
            cleanlyExited: false,
            appVersion: '1.5.90',
            buildNumber: '475',
            lifecycle: UncleanShutdownLifecycle.foreground,
          ),
          operations: operations,
        );
        final logs = _LogCapture();
        final marker = UncleanShutdownMarker(
          storage: storage,
          logger: logs,
          clock: () => t0,
        );

        // Arrives before the detached launch step has read the old marker.
        await marker.recordLifecycleState(AppLifecycleState.paused);
        expect(operations, isEmpty);

        await marker.recordLaunch(
          appVersion: '1.5.90',
          buildNumber: '475',
          platform: 'android',
        );
        expect(
          logs.of(LogEvents.performanceUncleanShutdownDegraded),
          hasLength(1),
        );
        expect(storage.state?.lifecycle, UncleanShutdownLifecycle.background);

        await marker.recordLifecycleState(AppLifecycleState.hidden);
        await marker.recordLifecycleState(AppLifecycleState.inactive);
        await marker.recordLifecycleState(AppLifecycleState.resumed);
        await marker.recordLifecycleState(AppLifecycleState.inactive);
        expect(operations, ['read', 'write', 'write']);
        expect(storage.state?.lifecycle, UncleanShutdownLifecycle.foreground);
        expect(storage.state?.backgroundedAtMs, isNull);
      },
    );

    test('exit records are logged once and attached to the death', () async {
      final storage = await previousRun(
        platform: 'android',
        transitions: [AppLifecycleState.paused],
      );
      final diedAt = t0.add(const Duration(minutes: 5));
      final source = _FakeExitSource([
        ProcessExitRecord(
          reason: 'low_memory',
          importance: 'cached',
          status: 9,
          timestampMs: diedAt.millisecondsSinceEpoch,
          pssKb: 300 * 1024,
        ),
        ProcessExitRecord(
          reason: 'user_requested',
          importance: 'foreground',
          status: 0,
          timestampMs: diedAt
              .subtract(const Duration(hours: 1))
              .millisecondsSinceEpoch,
          pssKb: 0,
        ),
      ]);

      final logs = await nextLaunch(
        storage,
        platform: 'android',
        exitReasons: source,
      );

      final exits = logs.of(LogEvents.performanceProcessExitObserved);
      expect(exits.map((e) => e.fields['reason']?.encoded), [
        'user_requested',
        'low_memory',
      ]);
      expect(exits.last.fields['importance']?.encoded, 'cached');
      expect(exits.last.fields['status']?.encoded, '9');
      expect(exits.last.fields['ageMs']?.encoded, '600000');
      expect(exits.last.fields['pssBucket']?.encoded, 'lt_500mb');
      expect(exits.first.fields['pssBucket']?.encoded, 'unknown');
      final death = logs.of(LogEvents.performanceProcessDeathObserved).single;
      expect(death.fields['exitReason']?.encoded, 'low_memory');
      expect(death.fields['exitImportance']?.encoded, 'cached');
      expect(storage.state?.lastExitTimestampMs, diedAt.millisecondsSinceEpoch);

      source.records = [];
      await nextLaunch(storage, platform: 'android', exitReasons: source);
      expect(source.sinceRequests, [null, diedAt.millisecondsSinceEpoch]);
    });

    test('unsupported or failing exit queries stay quiet', () async {
      final unsupported = await nextLaunch(
        await previousRun(
          platform: 'android',
          transitions: [AppLifecycleState.paused],
        ),
        platform: 'android',
        exitReasons: _FakeExitSource(null),
      );
      expect(unsupported.entries.map((e) => e.event), [
        LogEvents.performanceProcessDeathObserved,
      ]);

      final failing = await nextLaunch(
        await previousRun(
          platform: 'android',
          transitions: [AppLifecycleState.paused],
        ),
        platform: 'android',
        exitReasons: _FakeExitSource(null, error: StateError('unavailable')),
      );
      expect(failing.entries.map((e) => e.event), [
        LogEvents.performanceProcessExitDegraded,
        LogEvents.performanceProcessDeathObserved,
      ]);
      expect(
        failing.of(LogEvents.performanceProcessDeathObserved).single.fields,
        isNot(contains('exitReason')),
      );
    });
  });

  group('SharedPreferencesUncleanShutdownMarkerStorage', () {
    test('desktop payload is unchanged and mobile fields round-trip', () async {
      SharedPreferences.setMockInitialValues({});
      final preferences = await SharedPreferences.getInstance();
      final storage = SharedPreferencesUncleanShutdownMarkerStorage(
        preferences,
      );

      await storage.write(
        const UncleanShutdownMarkerState(
          cleanlyExited: false,
          appVersion: '1.5.91',
          buildNumber: '476',
        ),
      );
      expect(jsonDecode(preferences.getString('unclean_shutdown_marker_v1')!), {
        'cleanlyExited': false,
        'appVersion': '1.5.91',
        'buildNumber': '476',
      });

      await storage.write(
        const UncleanShutdownMarkerState(
          cleanlyExited: false,
          appVersion: '1.5.91',
          buildNumber: '476',
          lifecycle: UncleanShutdownLifecycle.background,
          backgroundedAtMs: 1000,
          lastExitTimestampMs: 900,
          processFingerprint: ProcessFingerprint(
            pid: 101,
            startElapsedRealtimeMs: 5000,
            bootCount: 3,
          ),
        ),
      );
      final read = await storage.read();
      expect(read?.lifecycle, UncleanShutdownLifecycle.background);
      expect(read?.backgroundedAtMs, 1000);
      expect(read?.lastExitTimestampMs, 900);
      expect(
        read?.processFingerprint,
        const ProcessFingerprint(
          pid: 101,
          startElapsedRealtimeMs: 5000,
          bootCount: 3,
        ),
      );
    });

    test(
      'old or unusable fingerprint fields preserve the shutdown marker',
      () async {
        for (final fingerprint in [
          null,
          {'pid': 101},
          'invalid',
        ]) {
          SharedPreferences.setMockInitialValues({
            'unclean_shutdown_marker_v1': jsonEncode({
              'cleanlyExited': false,
              'appVersion': '1.5.91',
              'buildNumber': '476',
              'processFingerprint': ?fingerprint,
            }),
          });
          final preferences = await SharedPreferences.getInstance();
          final state = await SharedPreferencesUncleanShutdownMarkerStorage(
            preferences,
          ).read();
          expect(state?.cleanlyExited, isFalse);
          expect(state?.appVersion, '1.5.91');
          expect(state?.processFingerprint, isNull);
        }
      },
    );
  });
}

final class _FakeFingerprintSource
    implements ProcessExitReasonSource, ProcessFingerprintSource {
  _FakeFingerprintSource(
    this.fingerprint, {
    this.records = const [],
    this.error,
    this.pending,
  });

  final ProcessFingerprint? fingerprint;
  final List<ProcessExitRecord> records;
  final Object? error;
  final Future<ProcessFingerprint?>? pending;
  int fingerprintRequests = 0;

  @override
  Future<ProcessFingerprint?> currentProcessFingerprint() async {
    fingerprintRequests++;
    if (error case final error?) throw error;
    if (pending case final pending?) return pending;
    return fingerprint;
  }

  @override
  Future<List<ProcessExitRecord>?> recentSince(int? sinceMs) async => records;
}

final class _FakeExitSource implements ProcessExitReasonSource {
  _FakeExitSource(this.records, {this.error});

  List<ProcessExitRecord>? records;
  final Object? error;
  final sinceRequests = <int?>[];

  @override
  Future<List<ProcessExitRecord>?> recentSince(int? sinceMs) async {
    sinceRequests.add(sinceMs);
    if (error case final error?) throw error;
    return records;
  }
}

final class _FakeStorage implements UncleanShutdownMarkerStorage {
  _FakeStorage({
    this.state,
    this.throwOnWrite = false,
    List<String>? operations,
  }) : operations = operations ?? <String>[];

  UncleanShutdownMarkerState? state;
  final bool throwOnWrite;
  final List<String> operations;

  @override
  Future<void> clear() async {
    operations.add('clear');
    state = null;
  }

  @override
  Future<UncleanShutdownMarkerState?> read() async {
    operations.add('read');
    return state;
  }

  @override
  Future<void> write(UncleanShutdownMarkerState state) async {
    operations.add('write');
    if (throwOnWrite) {
      throw StateError('injected write failure');
    }
    this.state = state;
  }
}

final class _LogCapture implements UncleanShutdownMarkerLogger {
  final entries = <_LogEntry>[];

  List<_LogEntry> of(LogEvent event) =>
      entries.where((entry) => entry.event == event).toList();

  @override
  void event(
    LogEvent event, {
    required Map<String, LogValue> fields,
    Object? error,
    StackTrace? stackTrace,
  }) {
    entries.add(
      _LogEntry(
        event: event,
        fields: fields,
        error: error,
        stackTrace: stackTrace,
      ),
    );
  }
}

final class _LogEntry {
  const _LogEntry({
    required this.event,
    required this.fields,
    required this.error,
    required this.stackTrace,
  });

  final LogEvent event;
  final Map<String, LogValue> fields;
  final Object? error;
  final StackTrace? stackTrace;
}
