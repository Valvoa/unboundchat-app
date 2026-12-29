// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/departure_erasure_harness.dart';

// Once an account's session is gone, its erase is
// pending until the partition has left it; then it runs, whichever finished
// transition gets there. The production erasure owner, partition controller,
// hooks and SDK follower are attached; only the platform plugin is faked.
// The switch away from an account fails or waits at its browser-profile
// departure, which runs before identity activation.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const guest = DepartureErasureHarness.guest;
  final h = DepartureErasureHarness();

  /// Switches away from an identity that fail before activation.
  var failingDepartures = 0;

  /// While set, a switch away from an account waits here before activation.
  Completer<void>? holdDeparture;
  Completer<void>? departureHeld;

  setUp(() async {
    failingDepartures = 0;
    holdDeparture = null;
    departureHeld = null;
    await h.setUp(
      overrides: [
        agentBrowserIdentityDepartureErasureProvider.overrideWithValue((
          identity,
          generation,
          target,
        ) async {
          if (failingDepartures > 0) {
            failingDepartures--;
            throw StateError('synthetic partition switch failure');
          }
          final hold = holdDeparture;
          if (hold != null && identity.isAuthenticated) {
            holdDeparture = null;
            departureHeld?.complete();
            await hold.future;
          }
        }),
      ],
    );
    h.attachFollower();
  });
  tearDown(h.tearDown);

  LocalDataPartitionController partition() =>
      h.container.read(localDataPartitionControllerProvider.notifier);
  LocalDataIdentity active() => h.container.read(localDataIdentityProvider);

  /// A facade wired like `syncAuthProvider`, including its erasure owner.
  SyncAuthService facade(LocalDataIdentity storageIdentity) {
    final service = SyncAuthService(
      supabaseClient: h.client,
      secureStorage: SecureStorageService(localDataIdentity: storageIdentity),
      useDesktopGoogleSignIn: true,
      activateLocalDataIdentityWithAuthority: h.activateIdentity,
      departedAccountErasure: h.container.read(
        departedAccountErasureLedgerProvider,
      ),
      deleteLocalAccountAndActivateGuest: h.deleteLocalAccount,
    );
    addTearDown(service.dispose);
    return service;
  }

  int count(String event) =>
      h.logs.where((line) => line.contains('event=$event')).length;

  /// Signs out [identity] while both switches away from it (the follower's
  /// and the explicit one) fail before activation.
  Future<void> signOutWithFailedSwitch(LocalDataIdentity identity) async {
    failingDepartures = 2;
    await expectLater(facade(identity).signOut(), throwsStateError);
    expect(failingDepartures, 0, reason: 'both switches reached the failure');
    expect(active(), identity, reason: 'the switch failed before activation');
    expect(h.user, isNull, reason: 'the session is gone');
  }

  test('G2: the session is gone and the switch fails, so the erase waits; '
      "the partition Retry finishes on Guest and erases A's keys", () async {
    await signOutWithFailedSwitch(h.account);
    await h.settleLedgerWork();
    // Positive control: nothing erased while the partition is still on A.
    expect(await h.accountKeysKept(), isTrue);

    final onGuest = h.whenReadyOn(guest);
    expect(await partition().retryFailedOperation(), isTrue);
    await onGuest;
    expect(await h.untilErased(h.accountRecords), isTrue);
    expect(await h.otherKeysKept(), isTrue);
    expect(count('sync.departed_erasure.ok'), 1);
  });

  test('G2: a second Sign out with nobody signed in finishes the switch to '
      'Guest, then the erase', () async {
    await signOutWithFailedSwitch(h.account);
    await h.settleLedgerWork();
    expect(await h.accountKeysKept(), isTrue);

    await facade(h.account).signOut();
    expect(active(), guest);
    expect(await h.accountKeysErased(), isTrue);
    expect(await h.otherKeysKept(), isTrue);
    verify(() => h.auth.signOut(scope: SignOutScope.local)).called(1);
  });

  test(
    "G3: Sign out everywhere, B appears while the follower's switch away "
    "from A still runs; A is erased once it finishes, B's keys stay",
    () async {
      when(() => h.auth.signOut(scope: SignOutScope.local)).thenAnswer((
        _,
      ) async {
        h.loseAuth();
        h.signInAs(h.other);
      });
      holdDeparture = Completer<void>();
      departureHeld = Completer<void>();
      final release = holdDeparture!;
      final held = departureHeld!;
      final onB = h.whenReadyOn(h.other);

      await expectLater(
        facade(h.account).signOutAllDevices(),
        throwsA(anything),
      );
      await held.future;
      // signOutAllDevices returned while the follower still releases A.
      expect(active(), h.account);
      await h.settleLedgerWork();
      expect(await h.accountKeysKept(), isTrue, reason: 'positive control');

      release.complete();
      await onB;
      expect(active(), h.other);
      expect(await h.untilErased(h.accountRecords), isTrue);
      expect(await h.recordsKept(h.otherRecords), isTrue);
      expect(await h.recordsKept(h.guestRecords), isTrue);
      expect(count('sync.departed_erasure.ok'), 1);
    },
  );

  test('drop: A signs in again after its switch failed; the transition into '
      "A drops the pending erase, and A's keys stay", () async {
    await signOutWithFailedSwitch(h.account);

    final backOnA = h.whenReadyOn(h.account);
    h.signInAs(h.account);
    await backOnA;

    // A later departure that is no explicit sign-out keeps A's keys.
    final onGuest = h.whenReadyOn(guest);
    h.loseAuth();
    await onGuest;
    await h.settleLedgerWork();
    expect(await h.accountKeysKept(), isTrue);
    expect(await h.otherKeysKept(), isTrue);
    expect(count('sync.departed_erasure.ok'), 0);
    expect(count('sync.departed_erasure.cancelled'), 1);
  });

  test('two accounts pending at once are both erased, each by its own '
      'namespace', () async {
    // A's switch fails, then A's erase fails once at the switch to B.
    await signOutWithFailedSwitch(h.account);
    h.storage.failNextDeleteOf = h.accountDeviceKey;
    final onB = h.whenReadyOn(h.other);
    h.signInAs(h.other);
    await onB;
    await h.settleLedgerWork();
    expect(count('sync.departed_erasure.failed'), 1);
    expect(await h.recordsErased(h.accountRecords), isFalse);

    // B signs out and its switch fails too: both are pending.
    await signOutWithFailedSwitch(h.other);
    await h.settleLedgerWork();
    expect(await h.recordsKept(h.otherRecords), isTrue);

    final onGuest = h.whenReadyOn(guest);
    expect(await partition().retryFailedOperation(), isTrue);
    await onGuest;
    expect(await h.untilErased(h.accountRecords), isTrue);
    expect(await h.untilErased(h.otherRecords), isTrue);
    expect(await h.recordsKept(h.guestRecords), isTrue);
    expect(count('sync.departed_erasure.ok'), 2);
  });

  test('a failed erase runs again at the next finished transition away from '
      'A', () async {
    h.storage.failNextDeleteOf = h.accountDeviceKey;
    await expectLater(facade(h.account).signOut(), throwsStateError);
    expect(active(), guest);
    expect(await h.accountKeysErased(), isFalse);
    expect(count('sync.departed_erasure.failed'), 1);

    final onB = h.whenReadyOn(h.other);
    h.signInAs(h.other);
    await onB;
    expect(await h.untilErased(h.accountRecords), isTrue);
    expect(await h.recordsKept(h.otherRecords), isTrue);
    expect(await h.recordsKept(h.guestRecords), isTrue);
  });
}
