// SPDX-License-Identifier: MIT
import '../../../support/e2e_controller_fixture.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

final class _Actions implements PairingActions {
  final result = Completer<PairingComparison>();
  int commits = 0, cancels = 0;
  bool timeout = false;
  Completer<void>? confirmation;
  Object? confirmError, cancelError;
  @override
  Future<PairingComparison> start(String text, String? binding) =>
      result.future;
  @override
  Future<void> confirm() async {
    commits++;
    if (confirmError case final error?) throw error;
    if (timeout) throw TimeoutException('public fixture');
    await confirmation?.future;
  }

  @override
  Future<void> cancel() async {
    cancels++;
    if (cancelError case final error?) throw error;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('pairing rebuild retires old work and resets consent state', () async {
    final first = _Actions();
    final second = _Actions();
    final actions = Provider<PairingActions>((_) => first);
    final fixture = E2eControllerFixture<PairingController, PairingState>(
      () => PairingController((ref) => ref.watch(actions)),
      overrides: [actions.overrideWithValue(first)],
    );
    final seen = <PairingStage>[];
    fixture.listen((_, next) => seen.add(next.stage));
    final old = fixture.notifier.start('fixture', null);
    fixture.container.updateOverrides([actions.overrideWithValue(second)]);
    expect(fixture.container.read(fixture.provider).stage, PairingStage.input);
    first.result.complete(
      PairingComparison(
        sas: 'fixture',
        fingerprint: 'fixture',
        expires: DateTime(2099),
      ),
    );
    await old;
    expect(fixture.container.read(fixture.provider).stage, PairingStage.input);
    expect(first.cancels, 1);
    expect(seen, [PairingStage.working, PairingStage.input]);
  });
  for (final jump in [-3600000, 3600000]) {
    testWidgets('challenge wait keeps original expiry after wall jump $jump', (
      tester,
    ) async {
      var wall = DateTime(2026);
      var elapsed = const Duration(hours: 2);
      final actions = _Actions();
      final controllerFixture =
          E2eControllerFixture<PairingController, PairingState>(
            () => PairingController(
              (ref) => actions,
              now: () => wall,
              elapsed: () => elapsed,
            ),
          );
      final controller = controllerFixture.notifier;

      // Waiting on the input screen must not freeze the pairing's wall epoch.
      wall = wall.add(const Duration(hours: 1));
      final expires = wall.add(const Duration(seconds: 10));
      final started = controller.start('public fixture', null);
      wall = wall.add(Duration(milliseconds: jump));
      elapsed += const Duration(seconds: 4);
      await tester.pump(const Duration(seconds: 4));
      actions.result.complete(
        PairingComparison(
          sas: 'fixture',
          fingerprint: 'fixture',
          expires: expires,
        ),
      );
      await started;
      expect(controller.stage, PairingStage.comparing);
      elapsed += const Duration(seconds: 5);
      await tester.pump(const Duration(seconds: 5));
      expect(controller.stage, PairingStage.comparing);
      elapsed += const Duration(seconds: 1);
      await tester.pump(const Duration(seconds: 1));
      expect(controller.stage, PairingStage.expired);
      expect(actions.commits, 0);
      expect(actions.cancels, 1);
    });

    for (final expired in [false, true]) {
      test(
        'SAS confirm after wall jump $jump; elapsed expiry $expired',
        () async {
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          var wall = DateTime(2026);
          var elapsed = const Duration(hours: 2);
          final actions = _Actions();
          actions.result.complete(
            PairingComparison(
              sas: 'fixture',
              fingerprint: 'fixture',
              expires: wall.add(const Duration(seconds: 10)),
            ),
          );
          final controllerFixture =
              E2eControllerFixture<PairingController, PairingState>(
                () => PairingController(
                  (ref) => actions,
                  now: () => wall,
                  elapsed: () => elapsed,
                ),
              );
          final controller = controllerFixture.notifier;

          await controller.start('public fixture', null);
          wall = wall.add(Duration(milliseconds: jump));
          // Exercise the synchronous expiry guard before the timer can run.
          elapsed += Duration(seconds: expired ? 10 : 9);
          await controller.confirm();
          expect(
            controller.stage,
            expired ? PairingStage.expired : PairingStage.paired,
          );
          expect(actions.commits, expired ? 0 : 1);
          expect(actions.cancels, expired ? 1 : 0);
          expect(
            logs.join(),
            contains(
              'event=api.hermes_pairing.ok '
              'phase=${expired ? 'cancel' : 'confirm'}',
            ),
          );
        },
      );
    }
  }
  final cases = <(Object, String, String)>[
    (
      const HandshakeException('private-detail'),
      'tls',
      'provider_network_error',
    ),
    (
      const SocketException('private-detail'),
      'unreachable',
      'provider_network_error',
    ),
    (
      const WebSocketException('private-detail', 403),
      'rejected',
      'provider_invalid_request',
    ),
    (
      const FormatException('private-detail'),
      'protocol',
      'provider_invalid_request',
    ),
    (
      const WebSocketException('private-detail', 101),
      'protocol',
      'provider_invalid_request',
    ),
    (
      const HttpException('private-detail'),
      'protocol',
      'provider_invalid_request',
    ),
    (StateError('private-detail'), 'unknown', 'async_read_failed'),
    (TimeoutException('private-detail'), 'timeout', 'provider_timeout'),
  ];
  for (final (error, category, code) in cases) {
    test(
      'pairing export identifies $category ${error.runtimeType} without content',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final actions = _Actions();
        final controllerFixture =
            E2eControllerFixture<PairingController, PairingState>(
              () => PairingController((ref) => actions),
            );
        final controller = controllerFixture.notifier;
        final started = controller.start('private-qr-secret', null);
        actions.result.completeError(error);
        await started;
        final event = category == 'timeout' ? 'timed_out' : 'failed';
        final line = logs.singleWhere(
          (line) => line.contains('event=api.hermes_pairing.$event'),
          orElse: () => '',
        );
        expect(line, contains('failureCategory=$category'));
        expect(line, contains('errorCode=$code'));
        expect(line, contains('errorRuntimeType='));
        expect(line, contains('phase=start'));
        expect(line, contains('elapsedMs='));
        expect(logs.join(), contains('event=api.hermes_pairing.started'));
        expect(logs.join(), isNot(contains('private-detail')));
        expect(logs.join(), isNot(contains('private-qr-secret')));
        expect(
          controller.stage,
          category == 'timeout' ? PairingStage.unknown : PairingStage.stopped,
        );
        controllerFixture.container.dispose();
      },
    );
  }
  test('confirmation and cleanup errors retain independent phases', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final actions = _Actions()
      ..confirmError = const FormatException('private-detail')
      ..cancelError = const SocketException('private-detail');
    final controllerFixture =
        E2eControllerFixture<PairingController, PairingState>(
          () => PairingController((ref) => actions),
        );
    final controller = controllerFixture.notifier;
    actions.result.complete(
      PairingComparison(
        sas: 'private-sas',
        fingerprint: 'private-fingerprint',
        expires: DateTime(2099),
      ),
    );
    await controller.start('private-qr-secret', null);
    await controller.confirm();
    final failures = logs.where(
      (line) => line.contains('event=api.hermes_pairing.failed'),
    );
    expect(failures, hasLength(2));
    expect(
      failures.any(
        (line) =>
            line.contains('phase=confirm') &&
            line.contains('failureCategory=protocol'),
      ),
      isTrue,
    );
    expect(
      failures.any(
        (line) =>
            line.contains('phase=cancel') &&
            line.contains('failureCategory=unreachable'),
      ),
      isTrue,
    );
    expect(logs.join(), contains('event=api.hermes_pairing.ok'));
    expect(logs.join(), isNot(contains('private-')));
    controllerFixture.container.dispose();
  });
  test('a late challenge after cancel cannot enable confirmation', () async {
    final actions = _Actions();
    final controllerFixture =
        E2eControllerFixture<PairingController, PairingState>(
          () => PairingController((ref) => actions),
        );
    final controller = controllerFixture.notifier;
    final pending = controller.start('public fixture', null);
    await controller.cancel();
    actions.result.complete(
      PairingComparison(
        sas: 'abcd-1234-5678',
        fingerprint: '00' * 32,
        expires: DateTime(2099),
      ),
    );
    await pending;
    await controller.confirm();
    expect(controller.stage, PairingStage.stopped);
    expect(actions.commits, 0);
    expect(actions.cancels, 1);
    controllerFixture.container.dispose();
  });
  testWidgets('expiry during result wait cannot cancel an uncertain commit', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    var clock = DateTime(2026);
    final actions = _Actions()..confirmation = Completer<void>();
    actions.result.complete(
      PairingComparison(
        sas: 'abcd-1234-5678',
        fingerprint: '00' * 32,
        expires: clock.add(const Duration(seconds: 10)),
      ),
    );
    final controllerFixture =
        E2eControllerFixture<PairingController, PairingState>(
          () => PairingController((ref) => actions, now: () => clock),
        );
    final controller = controllerFixture.notifier;

    await controller.start('public fixture', null);
    final waiting = controller.confirm();
    clock = clock.add(const Duration(seconds: 11));
    await tester.pump(const Duration(seconds: 11));
    expect(controller.stage, PairingStage.unknown);
    expect(actions.cancels, 0);
    expect(
      logs.join(),
      contains('event=api.hermes_pair_reconciliation.degraded'),
    );
    expect(logs.join(), contains('errorCode=e2e_pair_unknown'));
    actions.confirmation!.complete();
    await waiting;
    expect(controller.stage, PairingStage.paired);
    await controller.cancel(expired: true);
    expect(controller.stage, PairingStage.paired);
    expect(actions.cancels, 0);
  });
  test('a late timeout cannot undo explicit cancellation', () async {
    final actions = _Actions()..confirmation = Completer<void>();
    actions.result.complete(
      PairingComparison(
        sas: 'abcd-1234-5678',
        fingerprint: '00' * 32,
        expires: DateTime(2099),
      ),
    );
    final controllerFixture =
        E2eControllerFixture<PairingController, PairingState>(
          () => PairingController((ref) => actions),
        );
    final controller = controllerFixture.notifier;

    await controller.start('public fixture', null);
    final waiting = controller.confirm();
    await controller.cancel();
    actions.confirmation!.completeError(TimeoutException('late deadline'));
    await waiting;
    expect(controller.stage, PairingStage.stopped);
    expect(actions.cancels, 1);
  });
  test('confirm timeout stays unknown', () async {
    final actions = _Actions()..timeout = true;
    final cFixture = E2eControllerFixture<PairingController, PairingState>(
      () => PairingController((ref) => actions),
    );
    final c = cFixture.notifier;
    actions.result.complete(
      PairingComparison(
        sas: 'abcd-1234-5678',
        fingerprint: '00' * 32,
        expires: DateTime(2099),
      ),
    );
    await c.start('public fixture', null);
    await c.confirm();
    expect(c.stage, PairingStage.unknown);
    expect(actions.cancels, 0);
    cFixture.container.dispose();
  });
}
