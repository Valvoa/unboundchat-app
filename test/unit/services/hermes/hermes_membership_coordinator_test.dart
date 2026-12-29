// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/src/hermes_e2e_membership_coordinator.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

HermesE2eMembershipCoordinator _coordinator({
  void Function()? current,
  void Function(String)? binding,
  Future<HermesE2eGateway> Function(String)? gateway,
  Map<String, dynamic> Function(String)? route,
  bool Function(String)? admitted,
}) => HermesE2eMembershipCoordinator(
  identity: const LocalDataIdentity.guest(),
  requireCurrent: current ?? () {},
  requireBinding: binding ?? (_) {},
  gateway: gateway ?? (_) async => throw StateError('unexpected_gateway'),
  route: route ?? (_) => throw StateError('unexpected_route'),
  routeAdmitted: admitted ?? (_) => true,
  commitMembership: (_, _) async => throw StateError('unexpected_commit'),
  elapsedMilliseconds: () => 0,
);

Matcher _cancelled(String reason) => isA<HermesBindingCancelledException>()
    .having((e) => e.runtimeType, 'exact type', HermesBindingCancelledException)
    .having((e) => e.message, 'message', 'operation_cancelled')
    .having((e) => e.reason, 'reason', reason);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'binding replacement is checked before admission and protected reads',
    () async {
      var live = true;
      var checks = 0;
      var admissions = 0;
      final coordinator = _coordinator(
        binding: (_) {
          checks++;
          if (!live) {
            throw const HermesBindingCancelledException('binding_retired');
          }
        },
        admitted: (_) {
          admissions++;
          return true;
        },
      );
      expect(checks, 0);
      expect(admissions, 0);
      live = false;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await expectLater(
        coordinator.membershipPhase(
          'gw-vector',
          'membership_commit_queue',
          () => coordinator.queueMembershipCommit('gw-vector', {}),
        ),
        throwsA(_cancelled('binding_retired')),
      );
      expect(checks, 1);
      expect(admissions, 0);
      expect(
        logs.join(),
        contains('stage=membership_commit_queue state=unknown'),
      );
      expect(logs.join(), contains('event=api.hermes_connect.degraded'));
      expect(logs.join(), contains('errorCode=async_operation_cancelled'));
    },
  );

  test(
    'removed route is refused by live admission before protected reads',
    () async {
      var admitted = true;
      var calls = 0;
      final coordinator = _coordinator(
        admitted: (_) {
          calls++;
          return admitted;
        },
      );
      expect(calls, 0);
      admitted = false;
      await expectLater(
        coordinator.queueMembershipCommit('gw-vector', {}),
        throwsA(
          isA<FormatException>()
              .having((e) => e.runtimeType, 'exact type', FormatException)
              .having((e) => e.message, 'message', 'forbidden'),
        ),
      );
      expect(calls, 1);
    },
  );

  test(
    'session cancellation after construction is observed without gateway use',
    () async {
      final f = await runtimeTestFixture(deviceIndex: 1);
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      var live = true;
      var checks = 0;
      var gateways = 0;
      final coordinator = _coordinator(
        current: () {
          checks++;
          if (!live) {
            throw const HermesBindingCancelledException('binding_retired');
          }
        },
        gateway: (_) async {
          gateways++;
          throw StateError('unexpected_gateway');
        },
      );
      expect(checks, 0);
      live = false;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await expectLater(
        coordinator.requestMembershipLeave('gw-vector'),
        throwsA(_cancelled('binding_retired')),
      );
      expect(checks, 1);
      expect(gateways, 0);
      // Protected-store cancellation propagates before negotiation diagnostics.
      expect(logs, isEmpty);
    },
  );

  test(
    'gateway admitted before closure is refused at later leave negotiation',
    () async {
      final f = await runtimeTestFixture(deviceIndex: 1);
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      var calls = 0;
      var admitted = 0;
      final probe = StateError('admitted_gateway_probe');
      final coordinator = _coordinator(
        gateway: (id) async {
          calls++;
          await f.runtime.gateway(id);
          admitted++;
          throw probe;
        },
      );
      expect(calls, 0);
      await expectLater(
        coordinator.requestMembershipLeave('gw-vector'),
        throwsA(same(probe)),
      );
      expect(admitted, 1);
      await f.runtime.close();
      expect(f.runtime.ownsGateway('gw-vector'), isTrue);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final refusal = isA<FormatException>()
          .having((e) => e.runtimeType, 'exact type', FormatException)
          .having((e) => e.message, 'message', 'forbidden');
      await expectLater(
        coordinator.requestMembershipLeave('gw-vector'),
        throwsA(refusal),
      );
      expect(calls, 2);
      expect(admitted, 1);
      final coordinatorEvents = _negotiationEvents(logs);
      logs.clear();
      await expectLater(
        f.runtime.requestMembershipLeave('gw-vector'),
        throwsA(refusal),
      );
      expect(_negotiationEvents(logs), coordinatorEvents);
      expect(logs.join(), contains('stage=leave_negotiate state=unknown'));
      expect(logs.join(), contains('errorRuntimeType=FormatException'));
      expect(logs.join(), contains('errorCode=async_read_failed'));
    },
  );

  test('evidence recovery obtains the replacement route at use time', () async {
    final f = await runtimeTestFixture();
    addTearDown(() async {
      await f.runtime.close();
      await f.db.close();
    });
    await f.runtime.start(runtimeTestRoutes);
    final actor = await f.runtime.gateway('gw-vector');
    var url = 'wss://old.invalid';
    var calls = 0;
    final coordinator = _coordinator(
      route: (id) {
        calls++;
        expect(id, 'gw-vector');
        expect(url, 'wss://replacement.invalid');
        return {'url': url};
      },
    );
    expect(calls, 0);
    url = 'wss://replacement.invalid';
    expect(
      await coordinator.reconcileExpiredAddCode('gw-vector', actor),
      isFalse,
    );
    expect(calls, 1);
  });

  test(
    'close joins leave work after the tick and gateway have finished',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final actor = await f.runtime.gateway('gw-vector');
      final fixture = protocolMap(
        jsonDecode(
          File('test/fixtures/protocol/e2e-v1.json').readAsStringSync(),
        ),
      );
      await actor.transport.protocol.keys!.store.transaction((s) async {
        s['ownerSeed'] = base64Encode(unhex(fixture['keys']['owner_seed']));
      });
      actor.membershipLeaveSupported = true;
      actor.membershipLeavesChecked = false;
      f.mailbox.dropOperation = 'membership_leaves';
      final held = Completer<void>();
      final entered = Completer<void>();
      addTearDown(() {
        if (!held.isCompleted) held.complete();
      });
      Future<void>? holding;
      final logs = <String>[];
      AppLogger.instance.installSessionSink((line) {
        logs.add(line);
        if (holding == null && line.contains('state=owner_removal_started')) {
          holding = actor.transport.protocol.store.transaction((_) async {
            entered.complete();
            await held.future;
          });
        }
      });
      addTearDown(AppLogger.instance.clearSessionSink);
      final ticking = f.runtime.tick();
      await _until(
        () => f.mailbox.requests.any(
          (p) => p['operation'] == 'membership_leaves',
        ),
      );
      final request = f.mailbox.requests.lastWhere(
        (p) => p['operation'] == 'membership_leaves',
      );
      await f.mailbox.reply('membership_leaves_result', {
        'endpoints': [fixture['list']['body']['devices'][1]['id']],
      }, requestId: request['request_id'] as String);
      await entered.future.timeout(const Duration(seconds: 3));
      // A tick must complete while the detached leave is still held.
      await ticking.timeout(const Duration(seconds: 3));
      var closed = false;
      final closing = f.runtime.close().then((_) => closed = true);
      await _until(() => f.mailbox.closes > 0);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(closed, isFalse);
      final holdingDone = expectLater(
        holding!,
        throwsA(_cancelled('owner_closed')),
      );
      held.complete();
      await holdingDone;
      await closing.timeout(const Duration(seconds: 3));
      expect(closed, isTrue);
      expect(logs.join(), contains('stage=membership_leave'));
    },
  );
}

List<String> _negotiationEvents(List<String> logs) => logs
    .where(
      (line) =>
          line.contains('stage=leave_negotiate') && line.contains('[API]'),
    )
    .map(
      (line) => line
          .substring(line.indexOf('event='))
          .replaceAll(RegExp(r'durationMs=\d+'), 'durationMs=TIME'),
    )
    .toList();

Future<void> _until(bool Function() ready) async {
  final watch = Stopwatch()..start();
  while (!ready()) {
    if (watch.elapsed > const Duration(seconds: 3)) {
      fail('fixture did not progress');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}
