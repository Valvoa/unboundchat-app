// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/local_data/departed_account_erasure.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/departure_erasure_harness.dart';

// Fixes 2 and 3 and the failed-erase Retry. The erasure owner
// lives outside the rebuilt account graph; the real follower is attached.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const guest = DepartureErasureHarness.guest;
  final h = DepartureErasureHarness();

  // The production erasure owner and sink; only the platform plugin is faked.
  setUp(() async {
    await h.setUp();
    h.attachFollower();
  });
  tearDown(h.tearDown);

  LocalDataIdentity active() => h.container.read(localDataIdentityProvider);
  Future<bool> deviceKeyPresent() async =>
      await DepartureErasureHarness.secure.read(key: h.accountDeviceKey) !=
      null;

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

  test('fix 3: a failed erase survives the graph rebuild and Retry on the '
      'new facade erases A only', () async {
    final ledger = h.container.read(departedAccountErasureLedgerProvider);
    h.storage.failNextDeleteOf = h.accountDeviceKey;
    await expectLater(facade(h.account).signOut(), throwsStateError);
    // The switch to Guest finished and rebuilt the account graph.
    expect(active(), guest);
    expect(await deviceKeyPresent(), isTrue);
    expect(ledger.pending.single.identity, h.account);
    expect(
      h.logs.any(
        (line) =>
            line.contains('event=sync.auth_session.failed') &&
            line.contains('scope=device') &&
            line.contains('stage=departed_erasure'),
      ),
      isTrue,
    );
    expect(
      h.container.read(departedAccountErasureLedgerProvider),
      same(ledger),
      reason: 'the owner lives outside the rebuilt account graph',
    );

    // Retry reads the rebuilt facade, whose partition is Guest.
    await facade(guest).signOut();
    verify(() => h.auth.signOut(scope: SignOutScope.local)).called(1);
    expect(ledger.pending, isEmpty);
    expect(await h.accountKeysErased(), isTrue);
    expect(await h.otherKeysKept(), isTrue);
    expect(
      h.logs.any(
        (line) =>
            line.contains('event=sync.auth_session.ok') &&
            line.contains('stage=departed_erasure'),
      ),
      isTrue,
    );
  });

  test('fix 3 control: a Retry while A is active again keeps A and runs a '
      'normal sign-out', () async {
    final ledger = h.container.read(departedAccountErasureLedgerProvider);
    h.storage.failNextDeleteOf = h.accountDeviceKey;
    await expectLater(facade(h.account).signOut(), throwsStateError);
    expect(ledger.pending.single.identity, h.account);
    // A is active again, so a Retry must not erase its keys under it.
    final back = h.whenReadyOn(h.account);
    h.signInAs(h.account);
    await back;
    // The person is signed in as A again; Sign out departs A normally.
    await facade(h.account).signOut();
    expect(active(), guest);
    expect(ledger.pending, isEmpty);
    expect(await h.accountKeysErased(), isTrue);
    expect(await h.otherKeysKept(), isTrue);
  });

  test('fix 2 / line 6: session B appearing during Sign out everywhere still '
      "erases A, and B's keys stay", () async {
    final subscription = h.container.listen(
      localDataPartitionControllerProvider,
      (_, next) {
        if (next.isReady && next.activeIdentity == guest && h.user == null) {
          h.signInAs(h.other);
        }
      },
    );
    addTearDown(subscription.close);
    final onB = h.whenReadyOn(h.other);
    await expectLater(facade(h.account).signOutAllDevices(), throwsA(anything));
    await onB;
    expect(active(), h.other);
    expect(await h.accountKeysErased(), isTrue);
    expect(await h.otherKeysKept(), isTrue);
  });

  test('line 6: erasing A while B is active removes only A', () async {
    final onB = h.whenReadyOn(h.other);
    h.signInAs(h.other);
    await onB;
    await DeviceKeyStore.eraseDepartedAccount(
      DepartedAccountErasure.explicitSignOut(h.account),
    );
    expect(await h.accountKeysErased(), isTrue);
    expect(await h.otherKeysKept(), isTrue);
  });
}
