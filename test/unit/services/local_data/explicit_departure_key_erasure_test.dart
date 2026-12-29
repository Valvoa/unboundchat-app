// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/main.dart' as startup;
import 'package:unboundchat/services/local_data/startup_wait_controller.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/departure_erasure_harness.dart';

// A partition transition only quiesces. Only Sign out, Sign
// out everywhere and account deletion erase an account's device keys and E2E
// records. Every case runs with the real SDK identity follower attached, so
// the explicit Guest switch is often a no-op and the erase must still happen.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const guest = DepartureErasureHarness.guest;
  final h = DepartureErasureHarness();

  setUp(h.setUp);
  tearDown(h.tearDown);

  LocalDataIdentity active() => h.container.read(localDataIdentityProvider);

  group('explicit departure erases the departing account', () {
    setUp(() => h.attachFollower());

    test('line 1: Sign out with the network up erases A only', () async {
      await h.authService().signOut();
      expect(active(), guest);
      expect(await h.accountKeysErased(), isTrue);
      expect(await h.otherKeysKept(), isTrue);
      expect(h.identityWipes, isNotEmpty);
    });

    test('line 2: a fast network error after the SDK removed the session and '
        'sent signedOut still erases, and the sign-out succeeds', () async {
      when(() => h.auth.signOut(scope: SignOutScope.local)).thenAnswer((
        _,
      ) async {
        h.loseAuth();
        throw const SocketException('synthetic offline');
      });
      await h.authService().signOut();
      expect(active(), guest);
      expect(await h.accountKeysErased(), isTrue);
      expect(await h.otherKeysKept(), isTrue);
    });

    test('line 3: /logout hanging past the write bound still erases', () async {
      final hang = Completer<void>();
      addTearDown(() {
        if (!hang.isCompleted) hang.complete();
      });
      when(() => h.auth.signOut(scope: SignOutScope.local)).thenAnswer((
        _,
      ) async {
        h.loseAuth();
        await hang.future;
      });
      await h
          .authService(
            timeouts: const SyncTimeouts(write: Duration(milliseconds: 50)),
          )
          .signOut();
      expect(active(), guest);
      expect(await h.accountKeysErased(), isTrue);
      expect(await h.otherKeysKept(), isTrue);
    });

    test(
      'line 4: an SDK failure that keeps the session keeps the keys',
      () async {
        final ledger = h.container.read(departedAccountErasureLedgerProvider);
        expect(
          ledger.hasPending,
          isFalse,
          reason: 'no erase is pending before the Sign out',
        );
        when(
          () => h.auth.signOut(scope: SignOutScope.local),
        ).thenThrow(const SocketException('synthetic offline'));
        await expectLater(h.authService().signOut(), throwsA(anything));
        expect(active(), h.account);
        expect(await h.accountKeysKept(), isTrue);
        expect(await h.otherKeysKept(), isTrue);
        expect(h.identityWipes, isEmpty);
        expect(
          ledger.hasPending,
          isFalse,
          reason: 'a Sign out that keeps the session records no erase',
        );
      },
    );

    test('line 7: Sign out everywhere erases A only', () async {
      await h.authService().signOutAllDevices();
      verify(
        () => h.admin.signOut(any(), scope: SignOutScope.global),
      ).called(1);
      expect(active(), guest);
      expect(await h.accountKeysErased(), isTrue);
      expect(await h.otherKeysKept(), isTrue);
    });

    test(
      'line 7: a refused global revocation keeps the session and the keys',
      () async {
        final ledger = h.container.read(departedAccountErasureLedgerProvider);
        expect(
          ledger.hasPending,
          isFalse,
          reason: 'no erase is pending before Sign out everywhere',
        );
        when(
          () => h.admin.signOut(any(), scope: SignOutScope.global),
        ).thenThrow(const SocketException('synthetic offline'));
        await expectLater(
          h.authService().signOutAllDevices(),
          throwsA(anything),
        );
        expect(active(), h.account);
        expect(await h.accountKeysKept(), isTrue);
        expect(h.identityWipes, isEmpty);
        expect(
          ledger.hasPending,
          isFalse,
          reason: 'a refused global revocation records no erase',
        );
      },
    );

    test('fix 1: a sign-out that starts from Guest erases nothing', () async {
      // A signed-in Guest: the session is A's, the partition is Guest.
      await h.container
          .read(localDataPartitionControllerProvider.notifier)
          .switchTo(guest);
      final wipesBefore = h.identityWipes.length;
      await h.authService(storageIdentity: guest).signOut();
      expect(active(), guest);
      expect(h.identityWipes.length, wipesBefore);
      expect(await h.otherKeysKept(), isTrue);
      expect(await h.accountKeysKept(), isTrue);
    });

    test('line 8: account deletion erases A only', () async {
      final functions = DepartureFunctionsClient();
      when(
        () => functions.invoke(
          'delete-user',
          method: HttpMethod.post,
          body: any(named: 'body'),
        ),
      ).thenAnswer((_) async {
        expect(await h.accountKeysKept(), isTrue);
        return const FunctionResponse(
          status: 200,
          data: {'success': true, 'status': 'completed'},
        );
      });
      final result = await h
          .authService(deletionClient: functions)
          .deleteAccount();
      expect(result.success, isTrue);
      expect(active(), guest);
      expect(await h.accountKeysErased(), isTrue);
      expect(await h.otherKeysKept(), isTrue);
      expect(h.identityWipes, isNotEmpty);
    });
  });

  group('a departure nobody asked for keeps the keys', () {
    test('line 5: a session lost during a startup step keeps the keys, '
        'with no startup failure', () async {
      h.tasks.hold = true;
      final wait = StartupWaitController();
      addTearDown(wait.dispose);
      var failed = false;
      wait.addListener(() => failed |= wait.state == StartupWaitState.failed);
      // The startup path attaches the real follower itself (main.dart).
      final initialization = wait.wait(
        'local_data',
        () => startup.initializeStartupLocalDataIdentity(
          h.container,
          restoredClient: h.client,
          allowPersistedFallback: false,
          hasPendingSetAside: (_) async => false,
        ),
      );
      await h.tasks.entered.future;
      h.loseAuth();
      h.tasks.release.complete();
      // The refused step retires its attempt; the next one opens Guest.
      expect(await initialization, guest);
      expect(failed, isFalse);
      expect(await h.accountKeysKept(), isTrue);
      expect(await h.otherKeysKept(), isTrue);
      expect(h.identityWipes, isEmpty);
    });

    test('line 5: a lost session keeps the keys', () async {
      h.attachFollower();
      final ready = h.whenReadyOn(guest);
      h.loseAuth();
      await ready;
      expect(active(), guest);
      expect(await h.accountKeysKept(), isTrue);
      expect(await h.otherKeysKept(), isTrue);
      expect(h.identityWipes, isEmpty);
    });

    test(
      'line 5 / Q61: signing in to B while A is active keeps A and B',
      () async {
        h.attachFollower();
        final ready = h.whenReadyOn(h.other);
        h.signInAs(h.other);
        await ready;
        expect(active(), h.other);
        expect(await h.accountKeysKept(), isTrue);
        expect(await h.otherKeysKept(), isTrue);
        expect(h.identityWipes, isEmpty);
      },
    );

    test('line 5: a cutover and its rollback (as an OAuth rollback runs it) '
        'keep the keys', () async {
      h.attachFollower();
      final controller = h.container.read(
        localDataPartitionControllerProvider.notifier,
      );
      expect((await controller.switchTo(h.other)).isReady, isTrue);
      expect((await controller.switchTo(h.account)).isReady, isTrue);
      expect((await controller.switchTo(guest)).isReady, isTrue);
      expect((await controller.switchTo(h.account)).isReady, isTrue);
      expect(await h.accountKeysKept(), isTrue);
      expect(await h.otherKeysKept(), isTrue);
      expect(h.identityWipes, isEmpty);
    });
  });
}
