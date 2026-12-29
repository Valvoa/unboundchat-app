// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/local_data/departed_account_erasure.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/departure_erasure_harness.dart';

const _slots = [
  'sync_enabled',
  'sync_encryption_salt',
  'sync_pending_encryption_identity',
  'sync_key_material_v2',
  'sync_derived_key',
  'sync_key_salt',
];

const _owned = 'synthetic-owned-value';
const _otherValue = 'synthetic-other-value';
const _guestValue = 'synthetic-guest-value';

// A Sign out whose partition switch fails keeps its sync cleanup until the
// next ready publication. The switch that finishes the departure (Retry or a
// second Sign out) erases the departed account's six sync slots with the
// checks a successful Sign out uses; a return of the account, another
// account, or a lost partition source keeps them.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const guest = DepartureErasureHarness.guest;

  group('with the production partition', () {
    final h = DepartureErasureHarness();
    var failingDepartures = 0;
    late SecureStorageService accountStorage;
    late SecureStorageService otherStorage;
    late SecureStorageService guestStorage;
    late Set<String> syncKeys;
    late List<String> deletes;
    late Completer<String> terminal;
    Future<void> Function(String key)? beforeSyncDelete;

    setUp(() async {
      failingDepartures = 0;
      beforeSyncDelete = null;
      deletes = [];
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
          }),
        ],
      );
      h.attachFollower();
      terminal = Completer<String>();
      AppLogger.instance.installSessionSink((line) {
        h.logs.add(line);
        if (line.contains('trigger=sync_local_cleanup') &&
            !line.contains('event=sync.encryption_key.started') &&
            !terminal.isCompleted) {
          terminal.complete(line);
        }
      });
      accountStorage = SecureStorageService(localDataIdentity: h.account);
      otherStorage = SecureStorageService(localDataIdentity: h.other);
      guestStorage = SecureStorageService(localDataIdentity: guest);
      for (final slot in _slots) {
        await accountStorage.write(slot, _owned);
        await otherStorage.write(slot, _otherValue);
        await guestStorage.write(slot, _guestValue);
      }
      syncKeys = {
        for (final storage in [accountStorage, otherStorage, guestStorage])
          for (final slot in _slots) storage.physicalKeyForTesting(slot),
      };
      h.storage.beforeDelete = (key) async {
        if (!syncKeys.contains(key)) return;
        if (beforeSyncDelete case final hook?) await hook(key);
        deletes.add(key);
      };
    });
    tearDown(h.tearDown);

    LocalDataPartitionController partition() =>
        h.container.read(localDataPartitionControllerProvider.notifier);
    LocalDataIdentity active() => h.container.read(localDataIdentityProvider);

    /// A facade wired like `syncAuthProvider`, including its erasure owner.
    SyncAuthService facade(
      LocalDataIdentity storageIdentity, {
      DepartedAccountErasureLedger? ledger,
    }) {
      final service = SyncAuthService(
        supabaseClient: h.client,
        secureStorage: SecureStorageService(localDataIdentity: storageIdentity),
        useDesktopGoogleSignIn: true,
        activateLocalDataIdentityWithAuthority: h.activateIdentity,
        departedAccountErasure:
            ledger ?? h.container.read(departedAccountErasureLedgerProvider),
        deleteLocalAccountAndActivateGuest: h.deleteLocalAccount,
      );
      addTearDown(service.dispose);
      return service;
    }

    List<String> cleanupLines() => h.logs
        .where((line) => line.contains('trigger=sync_local_cleanup'))
        .toList();

    String operationOf(String line) {
      final operation = RegExp(r'operationId=[1-9]\d*').stringMatch(line);
      expect(operation, isNotNull);
      return operation!;
    }

    /// The only cleanup line so far is its start: the cleanup is deferred.
    void expectOnlyStarted() {
      final lines = cleanupLines();
      expect(lines, hasLength(1));
      expect(lines.single, contains('event=sync.encryption_key.started'));
    }

    /// Exactly one cleanup ran: its start and one terminal of [outcome].
    void expectOneOperation(String outcome, [String? stage]) {
      final lines = cleanupLines();
      expect(lines, hasLength(2));
      expect(lines.first, contains('event=sync.encryption_key.started'));
      expect(lines.last, contains('event=sync.encryption_key.$outcome'));
      if (stage != null) expect(lines.last, contains('stage=$stage'));
      expect(lines.last, contains(operationOf(lines.first)));
      expect(lines.last, isNot(contains(h.account.namespace)));
    }

    Future<String> awaitTerminal() =>
        terminal.future.timeout(const Duration(seconds: 30));

    /// An empty turn of A's sync-key FIFO, after the work queued before it.
    Future<void> accountQueueTurn() =>
        serializeSyncKeyMaterialMutation(accountStorage, () async {});

    Future<bool> slotsHold(SecureStorageService storage, String value) async {
      for (final slot in _slots) {
        if (await storage.read(slot) != value) return false;
      }
      return true;
    }

    Future<bool> slotsAbsent(SecureStorageService storage) async {
      for (final slot in _slots) {
        if (await storage.read(slot) != null) return false;
      }
      return true;
    }

    Future<void> expectOthersKept() async {
      expect(await slotsHold(otherStorage, _otherValue), isTrue);
      expect(await slotsHold(guestStorage, _guestValue), isTrue);
    }

    List<String> accountDeletes() => [
      for (final key in deletes)
        if (_slots.any(
          (slot) => accountStorage.physicalKeyForTesting(slot) == key,
        ))
          key,
    ];

    /// Signs out A while both switches away from it (the follower's and the
    /// explicit one) fail before activation.
    Future<void> signOutWithFailedSwitch() async {
      failingDepartures = 2;
      await expectLater(facade(h.account).signOut(), throwsStateError);
      expect(failingDepartures, 0, reason: 'both switches reached the failure');
      expect(
        active(),
        h.account,
        reason: 'the switch failed before activation',
      );
      expect(h.user, isNull, reason: 'the session is gone');
    }

    Future<void> expectDepartedErased() async {
      expect(await awaitTerminal(), contains('event=sync.encryption_key.ok'));
      expectOneOperation('ok');
      expect(await slotsAbsent(accountStorage), isTrue);
      expect(
        accountDeletes(),
        orderedEquals(_slots.map(accountStorage.physicalKeyForTesting)),
      );
      expect(deletes, hasLength(_slots.length));
      await expectOthersKept();
    }

    test('a Retry that finishes the switch to Guest erases the departed '
        "account's sync slots, after a Retry that failed again", () async {
      await signOutWithFailedSwitch();
      expectOnlyStarted();

      failingDepartures = 1;
      expect(await partition().retryFailedOperation(), isTrue);
      expect(failingDepartures, 0);
      expect(active(), h.account);
      expectOnlyStarted();

      final onGuest = h.whenReadyOn(guest);
      expect(await partition().retryFailedOperation(), isTrue);
      await onGuest;
      await expectDepartedErased();
    });

    test('a second Sign out that finishes the switch to Guest erases the '
        "departed account's sync slots", () async {
      await signOutWithFailedSwitch();
      expectOnlyStarted();

      await facade(h.account).signOut();
      expect(active(), guest);
      await expectDepartedErased();
    });

    /// A signs in again after its failed Sign out; then its session is lost.
    Future<void> returnThenLoseSession() async {
      await signOutWithFailedSwitch();
      expectOnlyStarted();

      final onA = h.whenReadyOn(h.account);
      h.signInAs(h.account);
      await onA;
      expect(await awaitTerminal(), contains('stage=account_returned'));
      expectOneOperation('degraded', 'account_returned');
      expect(deletes, isEmpty);

      await serializeSyncKeyMaterialMutation(
        accountStorage,
        () => accountStorage.write(_slots[3], 'synthetic-fresh-value'),
      );
      final onGuest = h.whenReadyOn(guest);
      h.loseAuth();
      await onGuest;
      await accountQueueTurn();
      expect(deletes, isEmpty);
      expect(await accountStorage.read(_slots[3]), 'synthetic-fresh-value');
      expectOneOperation('degraded', 'account_returned');
    }

    test('the account signing in again keeps its sync slots and a value it '
        'writes afterwards', () async {
      await returnThenLoseSession();
      await expectOthersKept();
    });

    test('another account opening first keeps the departed sync slots, '
        'before and after it leaves', () async {
      await signOutWithFailedSwitch();
      expectOnlyStarted();

      final onB = h.whenReadyOn(h.other);
      h.signInAs(h.other);
      await onB;
      expect(await awaitTerminal(), contains('stage=departure_unproven'));
      expectOneOperation('degraded', 'departure_unproven');
      await accountQueueTurn();
      expect(deletes, isEmpty);

      final onGuest = h.whenReadyOn(guest);
      h.loseAuth();
      await onGuest;
      await accountQueueTurn();
      expect(deletes, isEmpty);
      expect(await slotsHold(accountStorage, _owned), isTrue);
      await expectOthersKept();
      expectOneOperation('degraded', 'departure_unproven');
    });

    test('the account returning during the deferred erase stops it before '
        'the next slot; the delete in progress completes', () async {
      await signOutWithFailedSwitch();
      expectOnlyStarted();
      final gated = accountStorage.physicalKeyForTesting(_slots.first);
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      beforeSyncDelete = (key) async {
        if (key != gated || entered.isCompleted) return;
        entered.complete();
        await release.future;
      };

      final onGuest = h.whenReadyOn(guest);
      expect(await partition().retryFailedOperation(), isTrue);
      await onGuest;
      await entered.future;
      final onA = h.whenReadyOn(h.account);
      h.signInAs(h.account);
      await onA;
      release.complete();

      expect(await awaitTerminal(), contains('stage=account_returned'));
      expectOneOperation('degraded', 'account_returned');
      expect(deletes, [gated]);
      expect(await accountStorage.read(_slots.first), isNull);
      for (final slot in _slots.skip(1)) {
        expect(await accountStorage.read(slot), _owned);
      }
    });

    test('a backend failure during the deferred erase reports one failed '
        'terminal and no second one later', () async {
      await signOutWithFailedSwitch();
      expectOnlyStarted();
      final failing = accountStorage.physicalKeyForTesting(_slots[3]);
      beforeSyncDelete = (key) async {
        if (key == failing) {
          throw StateError('synthetic admitted backend failure');
        }
      };

      final onGuest = h.whenReadyOn(guest);
      expect(await partition().retryFailedOperation(), isTrue);
      await onGuest;
      expect(await awaitTerminal(), contains('stage=backend_failed'));
      expectOneOperation('failed', 'backend_failed');
      expect(
        accountDeletes(),
        orderedEquals(_slots.take(3).map(accountStorage.physicalKeyForTesting)),
      );

      final onB = h.whenReadyOn(h.other);
      h.signInAs(h.other);
      await onB;
      await accountQueueTurn();
      expectOneOperation('failed', 'backend_failed');
      expect(accountDeletes(), hasLength(3));
    });

    test('without a partition source a failed Sign out ends unproven and a '
        'later Retry erases no sync slot', () async {
      final ledger = DepartedAccountErasureLedger(
        erase: DeviceKeyStore.eraseDepartedAccount,
      );
      failingDepartures = 2;
      await expectLater(
        facade(h.account, ledger: ledger).signOut(),
        throwsStateError,
      );
      expect(failingDepartures, 0);
      expectOneOperation('degraded', 'departure_unproven');

      final onGuest = h.whenReadyOn(guest);
      expect(await partition().retryFailedOperation(), isTrue);
      await onGuest;
      await accountQueueTurn();
      expect(deletes, isEmpty);
      expect(await slotsHold(accountStorage, _owned), isTrue);
      expectOneOperation('degraded', 'departure_unproven');
    });

    test('after the account returned, its next successful Sign out erases '
        'the sync slots in its own operation', () async {
      await returnThenLoseSession();
      final first = operationOf(cleanupLines().first);

      final onA = h.whenReadyOn(h.account);
      h.signInAs(h.account);
      await onA;
      await facade(h.account).signOut();
      expect(active(), guest);

      final lines = cleanupLines();
      expect(lines, hasLength(4));
      final second = operationOf(lines[2]);
      expect(second, isNot(first));
      expect(lines[2], contains('event=sync.encryption_key.started'));
      expect(lines[3], contains('event=sync.encryption_key.ok'));
      expect(lines[3], contains(second));
      expect(
        accountDeletes(),
        orderedEquals(_slots.map(accountStorage.physicalKeyForTesting)),
      );
      expect(deletes, hasLength(_slots.length));
      expect(await slotsAbsent(accountStorage), isTrue);
      await expectOthersKept();
    });

    test('a return without a counted transition ends the cleanup at Sign '
        'out, and a later Retry erases no sync slot', () async {
      when(() => h.auth.signOut(scope: SignOutScope.local)).thenAnswer((
        _,
      ) async {
        final count = partition().finishedIdentityTransitions;
        expect(
          (await partition().runQuiescentMaintenance(
            expectedIdentity: h.account,
            isCurrent: () => true,
            mutate: () async {},
            finalize: () async {},
          )).success,
          isTrue,
        );
        expect(partition().finishedIdentityTransitions, count);
        h.loseAuth();
      });
      failingDepartures = 2;
      await expectLater(facade(h.account).signOut(), throwsStateError);
      // Not every switch reaches the failure after the maintenance; this
      // case checks the cleanup, not the switch count.
      expect(failingDepartures, lessThan(2));
      failingDepartures = 0;
      expect(active(), h.account, reason: 'the switch failed');
      expectOneOperation('degraded', 'account_returned');

      // A switch retired after the failure may still be queued, and its own
      // Retry targets A; the second Sign out queues behind it and ends on
      // Guest.
      await facade(h.account).signOut();
      expect(active(), guest);
      await accountQueueTurn();
      expect(deletes, isEmpty);
      expect(await slotsHold(accountStorage, _owned), isTrue);
      expectOneOperation('degraded', 'account_returned');
    });

    test('a lost partition source ends the deferred cleanup without erasing '
        'a sync slot', () async {
      await signOutWithFailedSwitch();
      expectOnlyStarted();
      h.container.invalidate(departedAccountErasureLedgerProvider);

      final onGuest = h.whenReadyOn(guest);
      expect(await partition().retryFailedOperation(), isTrue);
      await onGuest;
      expect(await awaitTerminal(), contains('stage=partition_source_missing'));
      expectOneOperation('degraded', 'partition_source_missing');
      await accountQueueTurn();
      expect(deletes, isEmpty);
      expect(await slotsHold(accountStorage, _owned), isTrue);
    });
  });

  test('a cleanup deferred after the ready publication decides at once and '
      'resumes only once', () async {
    final account = LocalDataIdentity.authenticated('synthetic-owner');
    final notifier = Object();
    var state = LocalDataPartitionState.ready(account);
    var transitions = 0;
    final listeners = <void Function(LocalDataPartitionState)>[];
    final source = DepartedAccountPartitionSource(
      read: () => (
        isReady: state.isReady,
        activeIdentity: state.activeIdentity,
        state: state,
        notifier: notifier,
        finishedIdentityTransitions: transitions,
      ),
      listen: (_) {},
      isCurrent: () => true,
      observe: (change, error) {
        listeners.add(change);
        return () => listeners.remove(change);
      },
    );
    void publish(LocalDataPartitionState next, {bool finished = false}) {
      if (finished) transitions++;
      state = next;
      for (final listener in [...listeners]) {
        listener(next);
      }
    }

    final cleanup = DepartedSyncCleanup(
      source,
      account,
      true,
      () => true,
      'device',
    );
    publish(
      LocalDataPartitionState.error(
        activeIdentity: account,
        targetIdentity: guest,
        errorCode: 'synthetic',
      ),
    );
    publish(LocalDataPartitionState.ready(guest), finished: true);

    var resumed = 0;
    expect(cleanup.defer(() async => resumed++), isTrue);
    await Future<void>.microtask(() {});
    expect(resumed, 1);

    publish(LocalDataPartitionState.ready(guest), finished: true);
    await Future<void>.microtask(() {});
    expect(resumed, 1);
  });
}
