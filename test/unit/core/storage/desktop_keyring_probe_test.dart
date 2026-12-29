// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/storage/desktop_keyring_probe.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  // A made-up marker: it must never reach a log line, whatever carries it.
  const marker = 'synthetic-private-detail';
  late List<String> logs;
  late List<String> methods;

  setUp(() {
    logs = [];
    methods = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    AppLogger.instance.clearSessionSink();
  });

  void failWith(Object error) {
    messenger.setMockMethodCallHandler(channel, (call) async {
      methods.add(call.method);
      throw error;
    });
  }

  PlatformException secretService(String code) => PlatformException(
    code: code,
    message: 'Secure storage unavailable $marker',
    details: marker,
  );

  // The first line only: a failed entry's local stack names this test file.
  List<String> probeLines() => logs
      .map((entry) => entry.split('\n').first)
      .where((line) => line.contains('keyring_probe'))
      .toList();

  test(
    'a locked Secret Service collection logs one blocked probe with reason keyring_locked',
    () async {
      failWith(secretService('KeyringLocked'));

      final DesktopKeyringProbeResult(:outcome) = await probeDesktopKeyring(
        environment: const {},
      );

      expect(probeLines(), [
        allOf(
          contains('event=storage.keyring_probe.blocked'),
          contains('reason=keyring_locked'),
          contains('phase=reply'),
          contains('errorCode=secure_storage_read_failed'),
          contains('platform='),
          contains('durationBucket=lt_1s'),
        ),
      ]);
      expect(outcome, DesktopKeyringProbeOutcome.locked);
      expect(logs.join('\n'), isNot(contains('Secure storage unavailable')));
      expect(logs.join('\n'), isNot(contains(marker)));
      expect(
        logs.join('\n'),
        isNot(contains('event=storage.local_data_client.observed')),
      );
    },
  );

  group(
    'an absent Secret Service logs secret_service_unavailable with a content-free session-bus hint',
    () {
      setUp(() => failWith(secretService('KeyringUnavailable')));

      test(
        'a session-bus address is reported as present, never shown',
        () async {
          final DesktopKeyringProbeResult(:outcome) = await probeDesktopKeyring(
            environment: const {
              'DBUS_SESSION_BUS_ADDRESS': 'unix:path=/tmp/$marker-bus',
            },
            pathExists: (_) => fail('an address needs no socket check'),
          );

          expect(probeLines(), [
            allOf(
              contains('event=storage.keyring_probe.blocked'),
              contains('reason=secret_service_unavailable'),
              contains('sessionBus=address'),
            ),
          ]);
          expect(outcome, DesktopKeyringProbeOutcome.serviceUnavailable);
          expect(logs.join('\n'), isNot(contains(marker)));
        },
      );

      test(
        'a runtime-dir bus socket is reported as present, never shown',
        () async {
          final checked = <String>[];
          final DesktopKeyringProbeResult(:outcome) = await probeDesktopKeyring(
            environment: const {'XDG_RUNTIME_DIR': '/run/user/$marker'},
            pathExists: (path) {
              checked.add(path);
              return true;
            },
          );

          expect(probeLines(), [
            allOf(
              contains('reason=secret_service_unavailable'),
              contains('sessionBus=runtime_socket'),
            ),
          ]);
          expect(checked, ['/run/user/$marker/bus']);
          expect(outcome, DesktopKeyringProbeOutcome.serviceUnavailable);
          expect(logs.join('\n'), isNot(contains(marker)));
        },
      );

      test('no address and no runtime dir is reported as none', () async {
        final DesktopKeyringProbeResult(:outcome) = await probeDesktopKeyring(
          environment: const {
            'DBUS_SESSION_BUS_ADDRESS': '',
            'XDG_RUNTIME_DIR': '',
          },
          pathExists: (_) => fail('an empty runtime dir needs no socket check'),
        );

        expect(probeLines(), [
          allOf(
            contains('reason=secret_service_unavailable'),
            contains('sessionBus=none'),
          ),
        ]);
        expect(outcome, DesktopKeyringProbeOutcome.serviceUnavailable);
      });

      test('a runtime dir without a bus socket is reported as none', () async {
        await probeDesktopKeyring(
          environment: const {'XDG_RUNTIME_DIR': '/run/user/1000'},
          pathExists: (_) => false,
        );

        expect(probeLines(), [contains('sessionBus=none')]);
      });
    },
  );

  test(
    'a probe past its budget logs timed_out once and no generic bounded line',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) {
        methods.add(call.method);
        return Completer<Object?>().future;
      });

      final DesktopKeyringProbeResult(:outcome) = await probeDesktopKeyring(
        within: const Duration(milliseconds: 20),
        environment: const {},
      );

      expect(probeLines(), [
        allOf(
          contains('event=storage.keyring_probe.timed_out'),
          contains('reason=timed_out'),
          contains('phase=no_reply'),
          contains('errorCode=secure_storage_read_timed_out'),
          contains('sessionBus=none'),
        ),
      ]);
      expect(outcome, DesktopKeyringProbeOutcome.timedOut);
      expect(logs.join('\n'), isNot(contains('event=ui.action.timed_out')));
      expect(
        logs.join('\n'),
        isNot(contains('event=performance.bounded_operation')),
      );
    },
  );

  group('a read that outlives the probe budget is followed to its end', () {
    const budget = Duration(seconds: 6);
    const unlockedAfter = Duration(seconds: 7);

    // testWidgets supplies the fake clock; no widget is pumped.
    testWidgets('a late value reports the keyring as available after all', (
      tester,
    ) async {
      DesktopKeyringProbeOutcome? outcome;
      bool? lateAvailable;
      unawaited(
        probeDesktopKeyring(
          storage: const _LateStorage(unlockedAfter),
          within: budget,
          environment: const {},
        ).then((result) {
          outcome = result.outcome;
          return result.lateAvailable.then((value) => lateAvailable = value);
        }),
      );

      await tester.pump(budget);
      expect(outcome, DesktopKeyringProbeOutcome.timedOut);
      expect(lateAvailable, isNull);
      expect(probeLines(), [contains('event=storage.keyring_probe.timed_out')]);

      await tester.pump(unlockedAfter - budget);
      expect(lateAvailable, isTrue);
      expect(probeLines(), [
        contains('event=storage.keyring_probe.timed_out'),
        allOf(
          contains('event=storage.keyring_probe_late_available.ok'),
          contains('elapsedMs='),
        ),
      ]);
    });

    testWidgets('a late failure keeps the gate closed and logs nothing more', (
      tester,
    ) async {
      DesktopKeyringProbeOutcome? outcome;
      bool? lateAvailable;
      unawaited(
        probeDesktopKeyring(
          storage: _LateStorage(
            unlockedAfter,
            error: secretService('KeyringLocked'),
          ),
          within: budget,
          environment: const {},
        ).then((result) {
          outcome = result.outcome;
          return result.lateAvailable.then((value) => lateAvailable = value);
        }),
      );

      await tester.pump(budget);
      expect(outcome, DesktopKeyringProbeOutcome.timedOut);
      expect(lateAvailable, isNull);

      await tester.pump(unlockedAfter - budget);
      expect(lateAvailable, isFalse);
      expect(probeLines(), [contains('event=storage.keyring_probe.timed_out')]);
      expect(logs.join('\n'), isNot(contains(marker)));
    });

    test('an outcome other than a time-out never becomes available', () async {
      failWith(secretService('KeyringLocked'));

      final result = await probeDesktopKeyring(environment: const {});

      expect(result.outcome, DesktopKeyringProbeOutcome.locked);
      expect(await result.lateAvailable, isFalse);
      expect(probeLines(), hasLength(1));
    });
  });

  group(
    'every other failure is one failed probe and keeps the gate closed',
    () {
      for (final (name, error, reason, phase, expected) in [
        (
          // Also today's mapping for a locked collection whose unlock call
          // itself errors: the native adapter reports it as StorageError.
          'a Secret Service storage error',
          secretService('StorageError'),
          'secure_storage_failed',
          'reply',
          DesktopKeyringProbeOutcome.backendFailed,
        ),
        (
          'an unknown platform code',
          PlatformException(code: 'Bad arguments', message: marker),
          'platform_channel_error',
          'reply',
          DesktopKeyringProbeOutcome.platformChannelError,
        ),
      ]) {
        test(name, () async {
          failWith(error);

          final DesktopKeyringProbeResult(:outcome) = await probeDesktopKeyring(
            environment: const {},
          );

          expect(probeLines(), [
            allOf(
              contains('event=storage.keyring_probe.failed'),
              contains('reason=$reason'),
              contains('phase=$phase'),
              contains('errorCode=secure_storage_read_failed'),
            ),
          ]);
          expect(outcome, expected);
          expect(outcome, isNot(DesktopKeyringProbeOutcome.available));
          expect(logs.join('\n'), isNot(contains(marker)));
        });
      }

      test('a missing plugin', () async {
        messenger.setMockMethodCallHandler(channel, null);

        final DesktopKeyringProbeResult(:outcome) = await probeDesktopKeyring(
          environment: const {},
        );

        expect(probeLines(), [
          allOf(
            contains('event=storage.keyring_probe.failed'),
            contains('reason=platform_plugin_missing'),
            contains('phase=dispatch'),
          ),
        ]);
        expect(outcome, DesktopKeyringProbeOutcome.pluginMissing);
      });

      test('a non-platform error', () async {
        final DesktopKeyringProbeResult(:outcome) = await probeDesktopKeyring(
          storage: _ThrowingStorage(StateError(marker)),
          environment: const {},
        );

        expect(probeLines(), [
          allOf(
            contains('event=storage.keyring_probe.failed'),
            contains('reason=unexpected'),
            contains('phase=unknown'),
          ),
        ]);
        expect(outcome, DesktopKeyringProbeOutcome.unexpected);
        expect(logs.join('\n'), isNot(contains(marker)));
      });
    },
  );

  test(
    'an available keyring is one read-only call and no probe failure line',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        methods.add(call.method);
        return null;
      });

      final DesktopKeyringProbeResult(:outcome) = await probeDesktopKeyring(
        environment: const {},
      );

      expect(outcome, DesktopKeyringProbeOutcome.available);
      expect(methods, ['read']);
      expect(probeLines(), isEmpty);
      expect(
        logs.where((l) => l.contains('event=storage.secure_storage_read.ok')),
        hasLength(1),
      );
    },
  );

  test(
    'a start blocked by secure storage logs startup.blocked once and never startup.observed',
    () {
      observeStartupBlockedBySecureStorage(
        DesktopKeyringProbeOutcome.locked,
        loggerSteps: const {
          'logger': Duration(milliseconds: 40),
          'keyring': Duration(milliseconds: 6100),
        },
        total: const Duration(milliseconds: 6400),
      );

      final lines = logs.map((entry) => entry.split('\n').first).toList();
      expect(
        lines.where((line) => line.contains('event=performance.startup.')),
        [
          allOf(
            contains('event=performance.startup.blocked'),
            contains('blocker=secure_storage'),
            contains('reason=keyring_locked'),
            contains('platform='),
            contains('keyringBucket=lt_8s'),
            contains('totalBucket=lt_8s'),
          ),
        ],
      );
      expect(lines.join('\n'), isNot(contains('Ms=')));
    },
  );
}

class _ThrowingStorage extends FlutterSecureStorage {
  const _ThrowingStorage(this.error);

  final Object error;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) => Future.error(error);
}

/// A read that ends only after [delay], like one waiting on an unlock prompt.
class _LateStorage extends FlutterSecureStorage {
  const _LateStorage(this.delay, {this.error});

  final Duration delay;
  final Object? error;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) => Future<String?>.delayed(delay, () {
    if (error case final error?) throw error;
    return null;
  });
}
