// SPDX-License-Identifier: MIT
import '../../../support/e2e_controller_fixture.dart';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/e2e/application/devices_controller.dart';
import 'package:unboundchat/features/e2e/data/add_code_availability_provider.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'availability_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AvailabilityFixture f;
  late List<String> logs;
  setUp(() {
    f = AvailabilityFixture();
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() {
    f.dispose();
    AppLogger.instance.clearSessionSink();
  });

  test(
    're-entry serves synchronous positive evidence without either request',
    () async {
      final first = f.container.listen(
        addCodeAvailabilityProvider('a'),
        (_, _) {},
      );
      expect(await f.read(), isTrue);
      first.close();
      await f.container.pump();
      f.refresh(); // The screen's load/re-entry retry path reuses success.
      final next = f.container.listen(
        addCodeAvailabilityProvider('a'),
        (_, _) {},
      );
      addTearDown(next.close);
      expect(next.read().asData?.value, isTrue);
      expect(await f.read(), isTrue);
      expect((f.discoveries, f.negotiations), (1, 1));
      expect(logs.join(), contains('state=reused'));
      expect(logs.join(), contains('state=negotiated'));
    },
  );

  test(
    'three invalidations and concurrent callers share discovery and protocol',
    () async {
      f.discoveryPending = Completer<void>();
      f.pending = Completer<Set<String>>();
      final first = f.read();
      await pumpEventQueue();
      final callers = <Future<bool>>[first];
      for (var i = 0; i < 3; i++) {
        f.refresh();
        callers.add(f.read());
        await pumpEventQueue();
      }
      expect(f.discoveries, 1);
      f.discoveryPending!.complete();
      await pumpEventQueue();
      expect(f.negotiations, 1);
      f.pending!.complete({addCodeCapability});
      expect(await Future.wait(callers), everyElement(isTrue));
      expect((f.discoveries, f.negotiations), (1, 1));
    },
  );

  test(
    'initial runtime generation completes one pending negotiation',
    () async {
      f.generation = null;
      f.discoveryPending = Completer<void>();
      final reading = f.read();
      await pumpEventQueue();
      f.changeGeneration();
      f.discoveryPending!.complete();
      expect(await reading, isTrue);
      expect((f.discoveries, f.negotiations), (1, 1));
    },
  );

  test(
    'negative evidence is retried on re-entry rather than kept alive',
    () async {
      f.capabilities = {};
      final first = f.container.listen(
        addCodeAvailabilityProvider('a'),
        (_, _) {},
      );
      expect(await f.read(), isFalse);
      first.close();
      await f.container.pump();
      f.capabilities = {addCodeCapability};
      final next = f.container.listen(
        addCodeAvailabilityProvider('a'),
        (_, _) {},
      );
      addTearDown(next.close);
      expect(await f.read(), isTrue);
      expect((f.discoveries, f.negotiations), (2, 2));
    },
  );

  test('binding and generation changes each negotiate once', () async {
    expect(await f.read(), isTrue);
    expect(await f.read('b'), isTrue);
    expect((f.discoveries, f.negotiations), (2, 2));
    f.changeGeneration();
    expect(await f.read(), isTrue);
    expect((f.discoveries, f.negotiations), (3, 3));
  });

  test('retired in-flight success cannot become current evidence', () async {
    final subscription = f.container.listen(
      addCodeAvailabilityProvider('a'),
      (_, _) {},
    );
    addTearDown(subscription.close);
    f.pending = Completer<Set<String>>();
    final old = f.pending!;
    final reading = f.read();
    reading.ignore();
    await pumpEventQueue();
    f.pending = null;
    f.capabilities = {};
    f.changeGeneration();
    expect(await f.read(), isFalse);
    old.complete({addCodeCapability});
    await pumpEventQueue();
    expect(await f.read(), isFalse);
    expect((f.discoveries, f.negotiations), (2, 2));
  });

  test(
    'capability negative and failed results discard positive evidence; retry once',
    () async {
      expect(await f.read(), isTrue);
      f.capabilities = {};
      f.container.invalidate(addCodeConnectorCapabilitiesProvider('a'));
      expect(await f.read(), isFalse);
      expect((f.discoveries, f.negotiations), (2, 2));
      f.pending = Completer<Set<String>>();
      f.refresh();
      final reading = f.read();
      await pumpEventQueue();
      f.pending!.completeError(StateError('secret-canary'));
      expect(await reading, isFalse);
      expect(logs.join(), contains('state=unavailable'));
      expect(logs.join(), contains('errorCode='));
      expect(logs.join(), isNot(contains('secret-canary')));
      f.pending = null;
      f.capabilities = {addCodeCapability};
      f.refresh();
      f.refresh();
      f.refresh();
      expect(await f.read(), isTrue);
      expect((f.discoveries, f.negotiations), (4, 4));
    },
  );

  test(
    'membership retains capability evidence; authority loss and recovery fence it',
    () async {
      final actions = _AuthorityActions();
      final cFixture =
          E2eControllerFixture<E2eDevicesController, E2eDevicesState>(
            () => E2eDevicesController(
              (ref) => actions,
              refreshAvailability: f.refresh,
              authorityChanged: () => f.refresh(authorityChanged: true),
            ),
          );
      final c = cFixture.notifier;

      await c.refresh();
      expect(await f.read(), isTrue);
      actions.membership = 'changed';
      await c.refreshAuthority();
      await c.refresh();
      expect(await f.read(), isTrue);
      expect((f.discoveries, f.negotiations), (1, 1));
      actions.value = E2eAddAuthority.ownerRequired;
      await c.refreshAuthority();
      expect(c.canAdd, isFalse);
      expect(await f.read(), isTrue);
      expect((f.discoveries, f.negotiations), (2, 2));
      actions.value = E2eAddAuthority.allowed;
      await c.refreshAuthority();
      expect(await f.read(), isTrue);
      expect((f.discoveries, f.negotiations), (3, 3));
    },
  );
}

class _AuthorityActions implements E2eDeviceActions, E2eTrustedDeviceActions {
  E2eAddAuthority value = E2eAddAuthority.allowed;
  String membership = 'initial';
  @override
  Future<E2eAddAuthority> authority() async => value;
  @override
  Stream<void> get authorityChanges => const Stream.empty();
  @override
  Future<List<E2eDeviceRow>> load() async => [
    E2eDeviceRow(
      id: 'owner',
      fingerprint: 'aa' * 32,
      current: true,
      membershipHash: membership,
    ),
  ];
  @override
  Future<E2eDeviceChange> revoke(String endpoint) async =>
      E2eDeviceChange.applied;
  @override
  Future<bool> closeOffer() async => true;
  @override
  Future<bool> cancellationPending() async => false;
}
