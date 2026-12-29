// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/local_data/departed_account_erasure.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/subscription/device_session_availability.dart';
import 'package:unboundchat/services/sync/sync_auth_failure.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../../helpers/departure_erasure_harness.dart';
import '../../../helpers/fake_departure_auth.dart';
import '../../../helpers/fake_sync_server.dart';

const _slots = [
  'sync_enabled',
  'sync_encryption_salt',
  'sync_pending_encryption_identity',
  'sync_key_material_v2',
  'sync_derived_key',
  'sync_key_salt',
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const guest = DepartureErasureHarness.guest;
  for (final (row, outcome, stage, scope, deleted) in [
    ('follower first', 'ok', null, 'device', 6),
    ('selector', 'degraded', 'departure_unproven', 'device', 0),
    ('uncounted return', 'degraded', 'account_returned', 'device', 0),
    ('M admission', 'degraded', 'account_returned', 'device', 0),
    ('K admission', 'degraded', 'account_returned', 'device', 3),
    ('source lost', 'degraded', 'partition_source_missing', 'device', 1),
    ('Windows retry', 'degraded', 'account_returned', 'device', 0),
    ('global null', 'degraded', 'departure_unproven', 'global', 0),
    ('physical Guest', 'ok', null, 'device', 6),
    ('unready observation', 'degraded', 'partition_not_ready', 'device', 0),
    ('absent source', 'ok', null, 'device', 6),
    ('backend failure', 'failed', 'backend_failed', 'device', 3),
    ('wiped backend failure', 'failed', 'backend_failed', 'wiped', 3),
    ('global authority lost', 'degraded', 'departure_unproven', 'global', 1),
    ('wiped candidate', 'degraded', 'departure_unproven', 'wiped', 0),
  ]) {
    test(row, () async {
      final h = DepartureErasureHarness();
      await h.setUp(
        overrides: [
          networkStatusProvider.overrideWithValue(NetworkStatus.offline),
          hermesPreviewRegistrationProvider.overrideWithValue(null),
        ],
      );
      GoTrueClient? sdk;
      addTearDown(() async {
        await h.tearDown();
        if (sdk != null) await Supabase.instance.dispose();
      });
      if (row == 'follower first') {
        await Supabase.initialize(
          url: 'http://127.0.0.1:1',
          publishableKey: 'fixture',
          authOptions: const FlutterAuthClientOptions(
            autoRefreshToken: false,
            detectSessionInUri: false,
            localStorage: EmptyLocalStorage(),
          ),
          httpClient: MockClient((request) async {
            expect(request.url.path, '/auth/v1/logout');
            await h.whenReadyOn(guest);
            return http.Response('{}', 200);
          }),
        );
        final client = Supabase.instance.client;
        DeviceSessionAvailability.forClient(client).unavailable = true;
        sdk = client.auth;
        await sdk.setInitialSession(jsonEncode(h.session!.toJson()));
        h.attachFollower(sdk);
      }
      final storage = SecureStorageService(localDataIdentity: h.account);
      final guestStorage = SecureStorageService(localDataIdentity: guest);
      for (final slot in _slots) {
        await storage.write(slot, 'synthetic-owned-value');
        await guestStorage.write(slot, 'synthetic-guest-value');
      }
      final controller = h.container.read(
        localDataPartitionControllerProvider.notifier,
      );
      final cleanupStorage = row == 'physical Guest' ? guestStorage : storage;
      final releaseMaintenance = Completer<void>();
      final maintenanceEntered = Completer<void>();
      final maintenance = row == 'unready observation'
          ? controller.runQuiescentMaintenance(
              expectedIdentity: h.account,
              isCurrent: () => true,
              mutate: () {
                maintenanceEntered.complete();
                return releaseMaintenance.future;
              },
              finalize: () async {},
            )
          : null;
      if (maintenance != null) {
        addTearDown(() {
          if (!releaseMaintenance.isCompleted) releaseMaintenance.complete();
        });
        await maintenanceEntered.future;
        expect(
          h.container.read(localDataPartitionControllerProvider).isReady,
          isFalse,
        );
      }
      Future<void> switchTo(LocalDataIdentity target) async {
        final ready = await controller.switchTo(target);
        expect(ready.isReady && ready.activeIdentity == target, isTrue);
      }

      Future<void> bounce() async {
        await switchTo(h.account);
        await switchTo(guest);
      }

      final deletes = <String>[];
      final failsInBackend = stage == 'backend_failed';
      final backendError = StateError('synthetic admitted backend failure');
      final backendStack = StackTrace.fromString('synthetic delete origin');
      Future<void>? successor;
      h.storage.beforeDelete = (key) async {
        if (!_slots.any(
          (slot) => cleanupStorage.physicalKeyForTesting(slot) == key,
        )) {
          return;
        }
        if (failsInBackend && key == storage.physicalKeyForTesting(_slots[3])) {
          Error.throwWithStackTrace(backendError, backendStack);
        }
        deletes.add(key);
        if (row == 'global authority lost' && deletes.length == 1) {
          h.signInAs(h.other);
        }
        if (row == 'follower first' && deletes.length == 1) {
          successor = serializeSyncKeyMaterialMutation(storage, () async {
            expect(deletes, hasLength(_slots.length));
            expect(await storage.read(_slots.last), isNull);
          });
        }
        if (row == 'K admission' && deletes.length == 3) await bounce();
        if (row == 'source lost' && deletes.length == 1) {
          h.container.invalidate(departedAccountErasureLedgerProvider);
        }
        if (row == 'Windows retry' && deletes.length == 1) {
          h.storage.failNextDeleteOf = key;
          await bounce();
        }
      };
      if (row == 'global null') {
        h.session = null;
        h.user = null;
      }
      when(() => h.auth.signOut(scope: SignOutScope.local)).thenAnswer((
        _,
      ) async {
        h.loseAuth();
        if (maintenance != null) {
          releaseMaintenance.complete();
          expect((await maintenance).success, isTrue);
        }
        if (row == 'selector') {
          await switchTo(h.other);
          await switchTo(guest);
        }
        if (row == 'uncounted return') {
          final count = controller.finishedIdentityTransitions;
          expect(
            (await controller.runQuiescentMaintenance(
              expectedIdentity: h.account,
              isCurrent: () => true,
              mutate: () async {},
              finalize: () async {},
            )).success,
            isTrue,
          );
          expect(controller.finishedIdentityTransitions, count);
        }
      });

      final release = Completer<void>();
      final tail = row == 'M admission'
          ? serializeSyncKeyMaterialMutation(storage, () => release.future)
          : Future<void>.value();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      if (row == 'wiped candidate') {
        final backend = FakeSyncServer.entitled().newClient(
          userId: h.other.userId!,
        );
        await backend.writeProfile({'id': h.other.userId, 'is_deleted': true});
        when(
          () => h.auth.signInWithPassword(
            email: 'fixture@example.test',
            password: 'fixture',
          ),
        ).thenAnswer((_) async {
          h.signInAs(h.other);
          return AuthResponse(session: h.session, user: h.user);
        });
        final service = h.authService(
          supabase: AuthOverrideSupabaseAdapter(backend, (_) => h.auth),
        );
        final result = await service.signInWithEmail(
          email: 'fixture@example.test',
          password: 'fixture',
        );
        expect(result.success, isFalse);
        expect(result.error, contains('account was wiped'));
        expect(await h.accountKeysKept(), isTrue);
      } else {
        final ledger = row == 'absent source'
            ? DepartedAccountErasureLedger(
                erase: DeviceKeyStore.eraseDepartedAccount,
              )
            : null;
        if (ledger != null) {
          expect(ledger.partitionSource, isNull);
          expect(h.session?.user.id, cleanupStorage.localDataIdentity.userId);
        }
        final service = sdk == null
            ? h.authService(
                storageIdentity: cleanupStorage.localDataIdentity,
                ledger: ledger,
              )
            : h.container.read(syncAuthProvider);
        final departure = switch (scope) {
          'global' => service.signOutAllDevices(),
          'wiped' => service.handleCloudAccountWiped(),
          _ => service.signOut(),
        };
        if (row == 'M admission') {
          await h.whenReadyOn(guest);
          expect(await h.untilErased(h.accountRecords), isTrue);
          await bounce();
          release.complete();
        }
        if (failsInBackend) {
          try {
            await departure;
            fail('The admitted backend failure must escape $scope logout');
          } on SecureStorageException catch (error, stack) {
            expect(error.cause, same(backendError));
            expect(stack.toString(), backendStack.toString());
          }
        } else if (row == 'global authority lost') {
          await expectLater(departure, throwsA(isA<SyncAuthContextChanged>()));
          expect(h.session?.user.id, h.other.userId);
          expect(service.currentState.name, isNot('unauthenticated'));
        } else {
          await departure;
        }
        if (row == 'unready observation' || row == 'absent source') {
          final partition = h.container.read(
            localDataPartitionControllerProvider,
          );
          expect(partition.isReady && partition.activeIdentity.isGuest, isTrue);
        }
        if (row == 'global null' || row == 'physical Guest') {
          verifyNever(() => h.admin.signOut(any(), scope: SignOutScope.global));
          expect(await h.accountKeysKept(), isTrue);
        }
      }
      await tail;
      await successor;
      if (row != 'global authority lost') {
        expect(sdk == null ? h.session : sdk.currentSession, isNull);
      }
      expect(
        deletes,
        orderedEquals(
          _slots
              .take(deleted + (row == 'Windows retry' ? 1 : 0))
              .map(cleanupStorage.physicalKeyForTesting),
        ),
      );
      for (final (index, slot) in _slots.indexed) {
        expect(
          await storage.read(slot),
          row != 'physical Guest' && index < deleted
              ? isNull
              : 'synthetic-owned-value',
        );
        expect(
          await guestStorage.read(slot),
          row == 'physical Guest' ? isNull : 'synthetic-guest-value',
        );
      }
      final attempts = h.logs
          .where((line) => line.contains('trigger=sync_local_cleanup'))
          .toList();
      final started = attempts.first;
      final terminal = attempts.last;
      expect(attempts, hasLength(2));
      expect(started, contains('event=sync.encryption_key.started'));
      expect(terminal, contains('event=sync.encryption_key.$outcome'));
      expect(terminal, contains('scope=$scope'));
      final operation = RegExp(r'operationId=[1-9]\d*').stringMatch(started);
      expect(operation, isNotNull);
      expect(terminal, contains(operation!));
      if (stage != null) expect(terminal, contains('stage=$stage'));
      expect(terminal, isNot(contains(h.account.namespace)));
      if (row == 'wiped backend failure') {
        expect(
          h.logs,
          contains(
            allOf(
              contains('event=sync.cloud_account.failed'),
              contains('stage=wiped_account_logout'),
            ),
          ),
        );
        expect(
          h.logs,
          isNot(
            contains(
              allOf(
                contains('event=sync.cloud_account.ok'),
                contains('stage=wiped_account_logout'),
              ),
            ),
          ),
        );
      } else if (scope != 'wiped') {
        final success = contains(contains('event=sync.auth_session.ok'));
        if (failsInBackend || row == 'global authority lost') {
          expect(h.logs, isNot(success));
          expect(
            h.logs,
            contains(
              allOf(
                contains('event=sync.auth_session.failed'),
                contains('scope=$scope'),
              ),
            ),
          );
        } else {
          expect(h.logs, success);
        }
      }
      if (row == 'follower first' || row == 'absent source') {
        expect(await h.accountKeysErased(), isTrue);
        expect(
          h.logs.where(
            (line) => line.contains('event=sync.departed_erasure.ok'),
          ),
          hasLength(1),
        );
      }
    }, skip: row == 'Windows retry' && !Platform.isWindows);
  }
}
