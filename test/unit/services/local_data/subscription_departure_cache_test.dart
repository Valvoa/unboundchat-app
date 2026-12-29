// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:drift/drift.dart'
    show LazyDatabase, QueryExecutor, QueryInterceptor, ApplyInterceptor;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_headless_context.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_sync_service.dart';

import '../../../helpers/memory_identity_persistence.dart';
import '../../../helpers/recording_partition_hooks.dart';
import '../../../helpers/recording_browser_profile_engine.dart';
import '../../../helpers/silent_error_log_capture.dart';

// Keep the real serialized partition controller and production database close.
// Other side effects are isolated so whole-account erasure cannot mask a missed
// subscription deletion, and no native storage or remote server is required.
class _Hooks extends RecordingPartitionHooks {
  _Hooks(super.ref);

  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async {}
  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async {}
  @override
  Future<void> closeDatabaseIfActive() =>
      RiverpodLocalDataPartitionHooks(ref).closeDatabaseIfActive();
  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity identity) async {
    ref.invalidate(subscriptionSyncServiceProvider);
    ref.invalidate(databaseProvider);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final outerFirst in [false, true]) {
    testWidgets(
      'unresolved marker with ${outerFirst ? 'outer' : 'marker'} deadline first stays unclean and late write reconciles',
      (tester) async {
        final userId = 'late-marker-$outerFirst';
        final key = '${SubscriptionSyncService.departurePendingPrefix}$userId';
        SharedPreferences.setMockInitialValues({});
        final previous = SharedPreferencesStorePlatform.instance;
        final store = _MarkerStore('timeout');
        SharedPreferencesStorePlatform.instance = store;
        addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        final database = AppDatabase.forTesting(
          NativeDatabase.memory(),
          localDataIdentity: LocalDataIdentity.authenticated(userId),
        );
        addTearDown(database.close);
        await tester.runAsync(() async {
          await SharedPreferences.getInstance();
          await database.customStatement(
            "INSERT INTO subscription_cache (user_id, status, is_pro) VALUES ('$userId', 'active', 1)",
          );
        });
        bool? result;
        var deadlines = 0;
        // The marker and erase register their deadlines before the caller.
        // Shorten only the outer deadline to exercise the other ordering.
        final completed = runZoned(
          () => SubscriptionSyncService.retireDepartingCache(
            userId,
            openDatabase: database,
          ).then((value) => result = value),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) {
              if (duration == const Duration(seconds: 2)) {
                deadlines++;
                if (outerFirst && deadlines == 3) {
                  duration = const Duration(milliseconds: 1999);
                }
              }
              return parent.createTimer(zone, duration, callback);
            },
          ),
        );
        expect(deadlines, 3);
        await tester.pump();
        await tester.runAsync(() async {
          // SQL must finish while the marker write remains held.
          expect(
            await database.select(database.subscriptionCache).get(),
            isEmpty,
          );
        });
        await tester.pump();
        await tester.pump(Duration(milliseconds: outerFirst ? 1999 : 2000));
        final departureResult = result;
        await tester.pump(const Duration(milliseconds: 1));
        final failures = logs.lines
            .where(
              (line) =>
                  line.contains('event=subscription.cache_mutation.failed'),
            )
            .toList();
        // Settle and reconcile even on red, leaving no process latch behind.
        store.release.complete();
        await tester.pump();
        await completed;
        store.fail = false;
        await tester.runAsync(() async {
          final preferences = await SharedPreferences.getInstance();
          await preferences.reload();
          expect(preferences.getString(key), userId);
          expect(
            await database.select(database.subscriptionCache).get(),
            isEmpty,
          );
          expect(
            await SubscriptionSyncService.admitPersistedCache(database),
            isTrue,
          );
          await preferences.reload();
          expect(preferences.containsKey(key), isFalse);
          expect(
            await database.select(database.subscriptionCache).get(),
            isEmpty,
          );
          // Once reconciled, a fresh free row survives subsequent admission.
          await database.customStatement(
            "INSERT INTO subscription_cache (user_id, status) VALUES ('$userId', 'none')",
          );
          expect(
            await SubscriptionSyncService.admitPersistedCache(database),
            isTrue,
          );
          expect(
            (await database.select(database.subscriptionCache).get())
                .single
                .isPro,
            isFalse,
          );
        });
        expect(departureResult, isFalse);
        expect(failures, hasLength(1));
        expect(failures.single, contains('phase=departure_erase'));
        expect(failures.single, contains('timedOut=true'));
        expect(failures.single, contains('reason=deadline_exceeded'));
      },
    );
  }

  for (final scenario in [
    'departure unresolved marker',
    'recovery fallback erase',
    'recovery erase',
    'recovery clear',
  ]) {
    testWidgets('$scenario after total deadline reports only attempted steps', (
      tester,
    ) async {
      final userId = 'expired-${scenario.replaceAll(' ', '-')}';
      final key = '${SubscriptionSyncService.departurePendingPrefix}$userId';
      SharedPreferences.setMockInitialValues({});
      final previous = SharedPreferencesStorePlatform.instance;
      final store = _DeadlineStore();
      SharedPreferencesStorePlatform.instance = store;
      addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final database = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(
          _HeldDelete(scenario.endsWith('erase') ? store.failureRelease : null),
        ),
        localDataIdentity: LocalDataIdentity.authenticated(userId),
      );
      final rejectDelete = scenario.endsWith('erase');
      await tester.runAsync(() async {
        final preferences = await SharedPreferences.getInstance();
        if (scenario.startsWith('recovery')) {
          await preferences.setString(key, userId);
        }
        await database.customStatement(
          "INSERT INTO subscription_cache (user_id, status, is_pro) VALUES ('$userId', 'active', 1)",
        );
        if (rejectDelete) {
          await database.customStatement(
            "CREATE TRIGGER reject_cache_delete BEFORE DELETE ON subscription_cache BEGIN SELECT RAISE(ABORT, 'synthetic'); END",
          );
        }
      });
      store.failClear = !rejectDelete;
      store.holdRead = scenario == 'recovery fallback erase';
      store.holdWrite = !store.holdRead;
      bool? result;
      final operation = scenario == 'departure unresolved marker'
          ? SubscriptionSyncService.retireDepartingCache(
              userId,
              openDatabase: database,
            )
          : SubscriptionSyncService.admitPersistedCache(database);
      final completed = operation.then((value) => result = value);
      await tester.pump();
      await tester.runAsync(() async {});
      await tester.pump(const Duration(seconds: 2));
      expect(result, isFalse, reason: 'the total deadline remains bounded');
      store.failureRelease.complete();
      await tester.pump();
      // Drive native SQL that starts only after the earlier step times out.
      await tester.runAsync(() async {});
      await tester.pump();
      store.release.complete();
      await tester.pump();
      await tester.runAsync(() async {});
      await tester.pump();
      await completed;
      await tester.runAsync(() async {
        await database.customSelect('SELECT 1').get();
      });
      await tester.pump();
      final failures = logs.lines
          .where(
            (line) => line.contains('event=subscription.cache_mutation.failed'),
          )
          .toList();
      // Restore storage and settle the process latch before a red assertion.
      store.holdRead = false;
      store.holdWrite = false;
      store.failClear = false;
      await tester.runAsync(() async {
        if (rejectDelete) {
          expect(
            (await database.select(database.subscriptionCache).get())
                .single
                .isPro,
            isTrue,
            reason: 'failed erasure cannot admit the persisted grant',
          );
          await database.customStatement('DROP TRIGGER reject_cache_delete');
        } else {
          expect(
            await database.select(database.subscriptionCache).get(),
            isEmpty,
          );
        }
        expect(
          await SubscriptionSyncService.admitPersistedCache(database),
          isTrue,
        );
        await database.close();
      });
      expect(
        failures.where((line) => line.contains('timedOut=true')),
        hasLength(1),
      );
      expect(
        failures.where((line) => line.contains('timedOut=false')),
        hasLength(scenario == 'departure unresolved marker' ? 0 : 1),
      );
      expect(
        failures,
        hasLength(scenario == 'departure unresolved marker' ? 1 : 2),
      );
      expect(
        failures.every(
          (line) => line.contains(
            'phase=departure_${scenario == 'departure unresolved marker' ? 'erase' : 'recovery'}',
          ),
        ),
        isTrue,
      );
      if (scenario == 'departure unresolved marker') {
        // An unresolved write cannot be followed by marker clearing.
        expect(failures.single, contains('reason=deadline_exceeded'));
      } else if (!rejectDelete) {
        expect(failures.join('\n'), contains('reason=departure_marker_clear'));
      }
    });
  }

  for (final scenario in [
    'retirement',
    'recovery marker',
    'queued observation',
  ]) {
    testWidgets('$scenario stalled step reports exactly one failure', (
      tester,
    ) async {
      const userId = 'deadline-owner';
      const key = '${SubscriptionSyncService.departurePendingPrefix}$userId';
      SharedPreferences.setMockInitialValues({});
      final previous = SharedPreferencesStorePlatform.instance;
      final store = _DeadlineStore()..delayClear = scenario == 'retirement';
      SharedPreferencesStorePlatform.instance = store;
      addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final database = AppDatabase.forTesting(
        NativeDatabase.memory(),
        localDataIdentity: LocalDataIdentity.authenticated(userId),
      );
      await tester.runAsync(() async {
        final preferences = await SharedPreferences.getInstance();
        if (scenario == 'recovery marker') {
          await preferences.setString(key, userId);
        }
        await database.customStatement(
          "INSERT INTO subscription_cache (user_id, status, is_pro) VALUES ('$userId', 'active', 1)",
        );
      });
      Future<bool>? predecessor;
      if (scenario == 'queued observation') {
        store.delayNextRead = true;
        predecessor = SubscriptionSyncService.admitPersistedCache(database);
        await tester.pump();
        store.holdRead = true;
      } else {
        store.holdWrite = true;
      }
      bool? result;
      final operation = scenario == 'retirement'
          ? SubscriptionSyncService.retireDepartingCache(
              userId,
              openDatabase: database,
            )
          : SubscriptionSyncService.admitPersistedCache(database);
      final completed = operation.then((value) => result = value);
      await tester.pump();
      if (predecessor != null) {
        await tester.pump(const Duration(milliseconds: 100));
        expect(await predecessor, isTrue);
      }
      await tester.runAsync(() async {});
      await tester.pump(
        Duration(milliseconds: predecessor == null ? 2000 : 1900),
      );
      expect(result, isFalse, reason: 'the total deadline remains bounded');
      await tester.pump(const Duration(milliseconds: 100));
      final failures = logs.lines
          .where(
            (line) => line.contains('event=subscription.cache_mutation.failed'),
          )
          .toList();
      // Settle late work before assertions so a red regression leaves no queue.
      store.release.complete();
      await tester.pump();
      await tester.runAsync(() async {});
      await tester.pump();
      await completed;
      await tester.runAsync(() async {
        expect(
          await database.select(database.subscriptionCache).get(),
          isEmpty,
        );
        await database.close();
      });
      expect(failures, hasLength(1));
      expect(failures.single, contains('timedOut=true'));
      expect(
        failures.single,
        contains(
          'phase=departure_${scenario == 'retirement' ? 'erase' : 'recovery'}',
        ),
      );
      expect(
        logs.lines.where(
          (line) => line.contains('event=subscription.cache_mutation.failed'),
        ),
        hasLength(1),
        reason: 'late completion must not report the same failure again',
      );
    });
  }

  for (final path in [
    'guest',
    'switch',
    'deletion',
    'inactive',
    'cold',
    'guest-signin',
    'same',
    'failed',
  ]) {
    test(
      '$path departure clears only the departing account cache before close',
      () async {
        SharedPreferences.setMockInitialValues({});
        FlutterSecureStorage.setMockInitialValues({});
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        const guest = LocalDataIdentity.guest();
        final account = LocalDataIdentity.authenticated('owner');
        final nextAccount = LocalDataIdentity.authenticated('next');
        final source = path == 'guest-signin' ? guest : account;
        final target = path == 'same'
            ? source
            : ['switch', 'guest-signin'].contains(path)
            ? nextAccount
            : guest;
        final client = SupabaseClient(
          'https://example.supabase.co',
          'test-key',
        );
        addTearDown(client.dispose);
        final directory = await Directory.systemTemp.createTemp(
          'subscription-departure-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final file = File('${directory.path}/source.sqlite');
        var sourceDb = AppDatabase.forTesting(
          ['cold', 'failed'].contains(path)
              ? NativeDatabase(file)
              : NativeDatabase.memory(),
          localDataIdentity: source,
        );
        final targetDb = AppDatabase.forTesting(
          NativeDatabase.memory(),
          localDataIdentity: target,
        );
        addTearDown(sourceDb.close);
        addTearDown(targetDb.close);
        await sourceDb.customStatement(
          "INSERT INTO subscription_cache (user_id, status, is_pro, plan_id, expires_at) VALUES ('${source.userId ?? 'guest'}', 'active', 1, 'pro_monthly', 4070908800)",
        );
        // A legacy foreign row in the same database is not this departure's row.
        await sourceDb.customStatement(
          "INSERT INTO subscription_cache (user_id, status) VALUES ('other', 'none')",
        );
        await targetDb.customStatement(
          "INSERT INTO subscription_cache (user_id, status) VALUES ('${target.userId ?? 'guest'}', 'none')",
        );
        if (path == 'failed') {
          await sourceDb.customStatement(
            "CREATE TRIGGER reject_cache_delete BEFORE DELETE ON subscription_cache BEGIN SELECT RAISE(ABORT, 'synthetic'); END",
          );
        }
        if (path == 'cold') {
          await sourceDb.close();
          sourceDb = AppDatabase.forTesting(
            NativeDatabase(file),
            localDataIdentity: source,
          );
          addTearDown(sourceDb.close);
          expect(sourceDb.hasOpened, isFalse);
        }
        List<String>? ownersAtClose;
        if (path != 'cold') {
          sourceDb.addBeforeCloseHook(() async {
            ownersAtClose =
                (await sourceDb.select(sourceDb.subscriptionCache).get())
                    .map((row) => row.userId)
                    .toList();
          });
        }
        final container = ProviderContainer(
          overrides: [
            supabaseClientProvider.overrideWithValue(client),
            localDataIdentityPersistenceProvider.overrideWithValue(
              MemoryIdentityPersistence(),
            ),
            agentBrowserSessionEngineProvider.overrideWithValue(
              RecordingBrowserProfileEngine(),
            ),
            localDataPartitionHooksProvider.overrideWith(_Hooks.new),
            databaseProvider.overrideWith(
              (ref) => ref.watch(localDataIdentityProvider) == source
                  ? sourceDb
                  : targetDb,
            ),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(source);
        if (path != 'cold') container.read(databaseProvider);
        if (!['inactive', 'cold'].contains(path)) {
          final service = container.read(subscriptionSyncServiceProvider);
          if (source.isAuthenticated) {
            expect((await service.getCachedStatus()).isPro, isTrue);
          }
        }
        if (path == 'switch') {
          await client.auth.setInitialSession(
            jsonEncode(
              Session(
                accessToken: 'synthetic-access',
                tokenType: 'bearer',
                user: const User(
                  id: 'next',
                  appMetadata: {},
                  userMetadata: {},
                  aud: 'authenticated',
                  createdAt: '',
                ),
              ).toJson(),
            ),
          );
        }
        final controller = container.read(
          localDataPartitionControllerProvider.notifier,
        );
        final result = path == 'deletion'
            ? await controller.deleteActiveAccountAndSwitchToGuest(
                expectedIdentity: source,
                deleteRemoteAccount: () async {},
                clearAuthStorage: () async {},
                finalizeDeletion: () async {},
              )
            : await controller.switchTo(target);
        if (path == 'failed') {
          expect(result.isReady, isTrue);
          expect(result.activeIdentity, guest);
          expect(ownersAtClose, ['owner', 'other']);
          final preferences = await SharedPreferences.getInstance();
          const key = '${SubscriptionSyncService.departurePendingPrefix}owner';
          expect(preferences.getString(key), 'owner');
          expect(
            (await container
                    .read(subscriptionSyncServiceProvider)
                    .getCachedStatus())
                .isPro,
            isFalse,
          );
          expect(
            logs.lines.join('\n'),
            contains('event=subscription.cache_mutation.failed'),
          );
          // Reopen the persisted source, with the same failing delete, to prove
          // the pending row cannot authorize Pro. Then retry after repair.
          final retryDb = AppDatabase.forTesting(
            NativeDatabase(file),
            localDataIdentity: account,
          );
          addTearDown(retryDb.close);
          final retry = SubscriptionSyncService(client, retryDb);
          addTearDown(retry.dispose);
          expect((await retry.getCachedStatus()).isPro, isFalse);
          expect(preferences.containsKey(key), isTrue);
          expect(logs.lines.join('\n'), contains('phase=departure_recovery'));
          await retryDb.customStatement('DROP TRIGGER reject_cache_delete');
          expect((await retry.getCachedStatus()).isPro, isFalse);
          expect(
            (await retryDb.select(retryDb.subscriptionCache).get()).map(
              (row) => row.userId,
            ),
            ['other'],
          );
          expect(preferences.containsKey(key), isFalse);
        } else {
          expect(result.isReady, isTrue);
          if (source == target) {
            expect(
              ownersAtClose,
              isNull,
              reason: 'same identity is not departure',
            );
            expect(
              (await container
                      .read(subscriptionSyncServiceProvider)
                      .getCachedStatus())
                  .isPro,
              isTrue,
            );
          } else {
            expect(
              ownersAtClose,
              source.isGuest
                  ? ['guest', 'other']
                  : path == 'cold'
                  ? null
                  : ['other'],
            );
            if (path == 'cold') {
              expect(sourceDb.hasOpened, isFalse);
              expect(
                (await SharedPreferences.getInstance()).getString(
                  '${SubscriptionSyncService.departurePendingPrefix}owner',
                ),
                'owner',
              );
            }
            if (path == 'cold') {
              final recovery = SubscriptionSyncService(client, sourceDb);
              addTearDown(recovery.dispose);
              expect((await recovery.getCachedStatus()).isPro, isFalse);
            }
            final nextService = container.read(subscriptionSyncServiceProvider);
            expect((await nextService.getCachedStatus()).isPro, isFalse);
            expect(
              (await targetDb.select(targetDb.subscriptionCache).get())
                  .single
                  .userId,
              target.userId ?? 'guest',
              reason: 'destination cache is retained',
            );
          }
        }
      },
    );
  }
  test(
    'restart marker refuses Pro until erase succeeds and clears durably',
    () async {
      const userId = 'restart-owner';
      const key = '${SubscriptionSyncService.departurePendingPrefix}$userId';
      // Seed only persisted state: no prior service or in-memory retirement.
      SharedPreferences.setMockInitialValues({key: userId});
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final client = SupabaseClient('https://example.supabase.co', 'test-key');
      addTearDown(client.dispose);
      final database = AppDatabase.forTesting(
        NativeDatabase.memory(),
        localDataIdentity: LocalDataIdentity.authenticated(userId),
      );
      addTearDown(database.close);
      await database.customStatement(
        "INSERT INTO subscription_cache (user_id, status, is_pro) VALUES ('$userId', 'active', 1)",
      );
      await database.customStatement(
        "CREATE TRIGGER reject_cache_delete BEFORE DELETE ON subscription_cache BEGIN SELECT RAISE(ABORT, 'synthetic'); END",
      );
      final service = SubscriptionSyncService(client, database);
      addTearDown(service.dispose);
      expect((await service.getCachedStatus()).isPro, isFalse);
      final preferences = await SharedPreferences.getInstance();
      await preferences.reload();
      expect(preferences.getString(key), userId);
      expect(
        logs.lines.join('\n'),
        contains('event=subscription.cache_mutation.failed'),
      );
      await database.customStatement('DROP TRIGGER reject_cache_delete');
      expect((await service.getCachedStatus()).isPro, isFalse);
      expect(await database.select(database.subscriptionCache).get(), isEmpty);
      await preferences.reload();
      expect(preferences.containsKey(key), isFalse);
      expect(logs.lines.join('\n'), contains('phase=departure_clear'));
    },
  );
  test(
    'cold unreadable database departure never requests its missing key',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final account = LocalDataIdentity.authenticated('missing-key');
      var opens = 0;
      final database = AppDatabase.forTesting(
        LazyDatabase(() async {
          opens++;
          throw StateError('Unreadable device key');
        }),
        localDataIdentity: account,
      );
      addTearDown(database.close);
      final container = ProviderContainer(
        overrides: [
          localDataIdentityPersistenceProvider.overrideWithValue(
            MemoryIdentityPersistence(),
          ),
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          localDataPartitionHooksProvider.overrideWith(_Hooks.new),
          databaseProvider.overrideWithValue(database),
        ],
      );
      addTearDown(container.dispose);
      container.read(localDataIdentityProvider.notifier).setForTesting(account);
      container.read(databaseProvider);
      final result = await container
          .read(localDataPartitionControllerProvider.notifier)
          .switchTo(const LocalDataIdentity.guest())
          .timeout(const Duration(seconds: 3));
      expect(result.isReady, isTrue);
      expect(result.activeIdentity.isGuest, isTrue);
      expect(opens, 0);
      expect(database.hasOpened, isFalse);
      expect(
        (await SharedPreferences.getInstance()).getString(
          '${SubscriptionSyncService.departurePendingPrefix}missing-key',
        ),
        'missing-key',
      );
      expect(logs.lines.join('\n'), contains('phase=departure_pending'));
    },
  );
  test(
    'departure refuses a foreign database and retains the account marker',
    () async {
      SharedPreferences.setMockInitialValues({});
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final database = AppDatabase.forTesting(
        NativeDatabase.memory(),
        localDataIdentity: LocalDataIdentity.authenticated('foreign'),
      );
      addTearDown(database.close);
      await database.customStatement(
        "INSERT INTO subscription_cache (user_id, status, is_pro) VALUES ('foreign', 'active', 1)",
      );
      expect(
        await SubscriptionSyncService.retireDepartingCache(
          'mismatched-owner',
          openDatabase: database,
        ),
        isFalse,
      );
      expect(
        (await database.select(database.subscriptionCache).get()).single.isPro,
        isTrue,
      );
      expect(
        (await SharedPreferences.getInstance()).getString(
          '${SubscriptionSyncService.departurePendingPrefix}mismatched-owner',
        ),
        'mismatched-owner',
      );
      expect(
        logs.lines.join('\n'),
        contains('event=subscription.cache_mutation.failed'),
      );
    },
  );

  test(
    'headless cache reads refuse a restart marker until erase succeeds',
    () async {
      const userId = 'headless-pending';
      const key = '${SubscriptionSyncService.departurePendingPrefix}$userId';
      SharedPreferences.setMockInitialValues({key: userId});
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final database = AppDatabase.forTesting(
        NativeDatabase.memory(),
        localDataIdentity: LocalDataIdentity.authenticated(userId),
      );
      addTearDown(database.close);
      await database.customStatement(
        "INSERT INTO subscription_cache (user_id, status, is_pro) VALUES ('$userId', 'active', 1)",
      );
      await database.customStatement(
        "CREATE TRIGGER reject_cache_delete BEFORE DELETE ON subscription_cache BEGIN SELECT RAISE(ABORT, 'synthetic'); END",
      );
      final container = createAgentScheduleHeadlessContainer(
        overrides: [databaseProvider.overrideWithValue(database)],
      );
      addTearDown(container.dispose);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated(userId));
      final statusSubscription = container.listen(
        subscriptionStatusProvider,
        (_, _) {},
      );
      addTearDown(statusSubscription.close);
      expect(
        (await container.read(subscriptionStatusProvider.future)).isPro,
        isFalse,
      );
      expect((await SharedPreferences.getInstance()).getString(key), userId);
      expect(
        logs.lines.join('\n'),
        contains('event=subscription.cache_mutation.failed'),
      );
      await database.customStatement('DROP TRIGGER reject_cache_delete');
      container.invalidate(subscriptionStatusProvider);
      expect(
        (await container.read(subscriptionStatusProvider.future)).isPro,
        isFalse,
      );
      expect(await database.select(database.subscriptionCache).get(), isEmpty);
      expect((await SharedPreferences.getInstance()).containsKey(key), isFalse);
    },
  );

  test(
    'hung admission cannot delay open departure or Guest publication',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final previous = SharedPreferencesStorePlatform.instance;
      final store = _AdmissionStore();
      SharedPreferencesStorePlatform.instance = store;
      addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
      await SharedPreferences.getInstance();
      store.holdRead = true;
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final account = LocalDataIdentity.authenticated('hung-admission');
      final database = AppDatabase.forTesting(
        NativeDatabase.memory(),
        localDataIdentity: account,
      );
      addTearDown(database.close);
      await database.customStatement(
        "INSERT INTO subscription_cache (user_id, status, is_pro) VALUES ('hung-admission', 'active', 1)",
      );
      List<String>? rowsAtClose;
      database.addBeforeCloseHook(() async {
        rowsAtClose = (await database.select(database.subscriptionCache).get())
            .map((row) => row.userId)
            .toList();
      });
      final container = ProviderContainer(
        overrides: [
          localDataIdentityPersistenceProvider.overrideWithValue(
            MemoryIdentityPersistence(),
          ),
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          localDataPartitionHooksProvider.overrideWith(_Hooks.new),
          databaseProvider.overrideWithValue(database),
        ],
      );
      addTearDown(container.dispose);
      container.read(localDataIdentityProvider.notifier).setForTesting(account);
      container.read(databaseProvider);
      final admission = SubscriptionSyncService.admitPersistedCache(database);
      await store.readStarted.future;
      final watch = Stopwatch()..start();
      try {
        final result = await container
            .read(localDataPartitionControllerProvider.notifier)
            .switchTo(const LocalDataIdentity.guest())
            .timeout(const Duration(seconds: 3));
        expect(result.isReady, isTrue);
        expect(result.activeIdentity.isGuest, isTrue);
        expect(rowsAtClose, isEmpty);
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
        expect(
          logs.lines.join('\n'),
          contains('event=subscription.cache_mutation.failed'),
        );
      } finally {
        store.release.complete();
        await admission;
      }
    },
  );

  for (final reload in [false, true]) {
    for (final rejectDelete in [false, true]) {
      test(
        'admission preference failure reload $reload rejects cache with SQL rejection $rejectDelete',
        () async {
          SharedPreferences.setMockInitialValues({});
          final previous = SharedPreferencesStorePlatform.instance;
          final store = _AdmissionStore();
          SharedPreferencesStorePlatform.instance = store;
          addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
          if (reload) await SharedPreferences.getInstance();
          store.failRead = true;
          final logs = SilentErrorLogCapture()..install();
          addTearDown(logs.clear);
          final database = AppDatabase.forTesting(
            NativeDatabase.memory(),
            localDataIdentity: LocalDataIdentity.authenticated(
              'admit-read-$reload-$rejectDelete',
            ),
          );
          addTearDown(database.close);
          await database.customStatement(
            "INSERT INTO subscription_cache (user_id, status, is_pro) VALUES ('admit-read-$reload-$rejectDelete', 'active', 1)",
          );
          if (rejectDelete) {
            await database.customStatement(
              "CREATE TRIGGER reject_cache_delete BEFORE DELETE ON subscription_cache BEGIN SELECT RAISE(ABORT, 'synthetic'); END",
            );
          }
          expect(
            await SubscriptionSyncService.admitPersistedCache(database),
            isFalse,
          );
          expect(
            await database.select(database.subscriptionCache).get(),
            rejectDelete ? hasLength(1) : isEmpty,
          );
          expect(
            logs.lines.join('\n'),
            contains('event=subscription.cache_mutation.failed'),
          );
          expect(logs.lines.join('\n'), contains('phase=departure_recovery'));
          if (rejectDelete) {
            expect(
              await SubscriptionSyncService.admitPersistedCache(database),
              isFalse,
            );
            await database.customStatement('DROP TRIGGER reject_cache_delete');
            expect(
              await SubscriptionSyncService.admitPersistedCache(database),
              isFalse,
            );
            expect(
              await database.select(database.subscriptionCache).get(),
              isEmpty,
            );
          }
        },
      );
    }
  }

  for (final failure in ['write', 'throw', 'read']) {
    test('open departure erases despite marker $failure failure', () async {
      SharedPreferences.setMockInitialValues({});
      final previous = SharedPreferencesStorePlatform.instance;
      final store = _MarkerStore(failure);
      SharedPreferencesStorePlatform.instance = store;
      addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final userId = 'open-marker-$failure';
      final directory = await Directory.systemTemp.createTemp('marker-erase-');
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/cache.sqlite');
      final identity = LocalDataIdentity.authenticated(userId);
      final database = AppDatabase.forTesting(
        NativeDatabase(file),
        localDataIdentity: identity,
      );
      addTearDown(database.close);
      await database.customStatement(
        "INSERT INTO subscription_cache (user_id, status, is_pro) VALUES ('$userId', 'active', 1)",
      );
      expect(
        await SubscriptionSyncService.retireDepartingCache(
          userId,
          openDatabase: database,
        ),
        isTrue,
      );
      expect(await database.select(database.subscriptionCache).get(), isEmpty);
      expect(
        logs.lines.join('\n'),
        contains('event=subscription.cache_mutation.failed'),
      );
      await database.close();
      store.fail = false;
      SharedPreferences.setMockInitialValues({});
      final reopened = AppDatabase.forTesting(
        NativeDatabase(file),
        localDataIdentity: identity,
      );
      addTearDown(reopened.close);
      final client = SupabaseClient('https://example.supabase.co', 'test-key');
      addTearDown(client.dispose);
      final service = SubscriptionSyncService(client, reopened);
      addTearDown(service.dispose);
      expect((await service.getCachedStatus()).isPro, isFalse);
      expect(await reopened.select(reopened.subscriptionCache).get(), isEmpty);
      // A fresh free row must survive admission: no process latch remains.
      await reopened.customStatement(
        "INSERT INTO subscription_cache (user_id, status) VALUES ('$userId', 'none')",
      );
      expect(
        await SubscriptionSyncService.admitPersistedCache(reopened),
        isTrue,
      );
      expect(
        await reopened.select(reopened.subscriptionCache).get(),
        hasLength(1),
      );
    });

    test('cold departure finishes despite marker $failure failure', () async {
      SharedPreferences.setMockInitialValues({});
      final previous = SharedPreferencesStorePlatform.instance;
      SharedPreferencesStorePlatform.instance = _MarkerStore(failure);
      addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      expect(
        await SubscriptionSyncService.retireDepartingCache(
          'cold-marker-$failure',
        ).timeout(const Duration(seconds: 3)),
        isFalse,
      );
      expect(
        logs.lines.join('\n'),
        contains('event=subscription.cache_mutation.failed'),
      );
      expect(logs.lines.join('\n'), contains('phase=departure_erase'));
    });
  }

  for (final failure in ['write', 'throw']) {
    for (final rejectDelete in [false, true]) {
      test(
        'admission marker $failure failure erases with SQL rejection $rejectDelete',
        () async {
          final userId = 'admit-marker-$failure-$rejectDelete';
          final key =
              '${SubscriptionSyncService.departurePendingPrefix}$userId';
          SharedPreferences.setMockInitialValues({});
          final previous = SharedPreferencesStorePlatform.instance;
          final store = _MarkerStore(failure)..fail = false;
          SharedPreferencesStorePlatform.instance = store;
          addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
          final preferences = await SharedPreferences.getInstance();
          await preferences.setString(key, userId);
          store.fail = true;
          final logs = SilentErrorLogCapture()..install();
          addTearDown(logs.clear);
          final database = AppDatabase.forTesting(
            NativeDatabase.memory(),
            localDataIdentity: LocalDataIdentity.authenticated(userId),
          );
          addTearDown(database.close);
          await database.customStatement(
            "INSERT INTO subscription_cache (user_id, status, is_pro) VALUES ('$userId', 'active', 1)",
          );
          if (rejectDelete) {
            await database.customStatement(
              "CREATE TRIGGER reject_cache_delete BEFORE DELETE ON subscription_cache BEGIN SELECT RAISE(ABORT, 'synthetic'); END",
            );
          }
          expect(
            await SubscriptionSyncService.admitPersistedCache(database),
            !rejectDelete,
          );
          expect(
            logs.lines.join('\n'),
            contains('event=subscription.cache_mutation.failed'),
          );
          expect(logs.lines.join('\n'), contains('phase=departure_recovery'));
          if (rejectDelete) {
            expect(
              (await database.select(database.subscriptionCache).get())
                  .single
                  .isPro,
              isTrue,
            );
            expect(preferences.containsKey(key), isTrue);
            // Both the marker refusal and the SQL refusal must be diagnosed.
            expect(
              logs.lines.where(
                (line) =>
                    line.contains('event=subscription.cache_mutation.failed'),
              ),
              hasLength(2),
            );
            await database.customStatement('DROP TRIGGER reject_cache_delete');
            expect(
              await SubscriptionSyncService.admitPersistedCache(database),
              isTrue,
            );
          }
          expect(
            await database.select(database.subscriptionCache).get(),
            isEmpty,
          );
          await preferences.reload();
          expect(preferences.containsKey(key), isFalse);
        },
      );
    }
  }

  for (final failure in ['write', 'remove', 'read']) {
    test(
      'marker $failure failure never restores Pro and reports a diagnostic',
      () async {
        SharedPreferences.setMockInitialValues({});
        final previous = SharedPreferencesStorePlatform.instance;
        final store = _MarkerStore(failure);
        SharedPreferencesStorePlatform.instance = store;
        addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        final userId = 'marker-$failure';
        final database = AppDatabase.forTesting(
          NativeDatabase.memory(),
          localDataIdentity: LocalDataIdentity.authenticated(userId),
        );
        addTearDown(database.close);
        await database.customStatement(
          "INSERT INTO subscription_cache (user_id, status, is_pro) VALUES ('$userId', 'active', 1)",
        );
        final result = await SubscriptionSyncService.retireDepartingCache(
          userId,
          openDatabase: database,
        );
        expect(result, ['write', 'read'].contains(failure));
        expect(
          logs.lines.join('\n'),
          contains('event=subscription.cache_mutation.failed'),
        );
        expect(logs.lines.join('\n'), contains('phase=departure_erase'));
        store.fail = false;
        final client = SupabaseClient(
          'https://example.supabase.co',
          'test-key',
        );
        addTearDown(client.dispose);
        final service = SubscriptionSyncService(client, database);
        addTearDown(service.dispose);
        expect((await service.getCachedStatus()).isPro, isFalse);
        expect(
          await database.select(database.subscriptionCache).get(),
          isEmpty,
        );
      },
    );
  }
}

class _MarkerStore extends InMemorySharedPreferencesStore {
  _MarkerStore(this.failure) : super.empty();
  final String failure;
  var fail = true;
  final release = Completer<void>();
  @override
  Future<Map<String, Object>> getAll() async {
    if (fail && failure == 'read') {
      throw StateError('synthetic preference read');
    }
    return super.getAll();
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (fail && failure == 'write') return false;
    if (fail && failure == 'throw') {
      throw StateError('synthetic preference write');
    }
    if (fail && failure == 'timeout') await release.future;
    return super.setValue(valueType, key, value);
  }

  @override
  Future<bool> remove(String key) async {
    if (fail && failure == 'remove') return false;
    return super.remove(key);
  }
}

class _AdmissionStore extends InMemorySharedPreferencesStore {
  _AdmissionStore() : super.empty();
  var holdRead = false;
  var failRead = false;
  final readStarted = Completer<void>();
  final release = Completer<void>();

  @override
  Future<Map<String, Object>> getAll() async {
    if (holdRead) {
      holdRead = false;
      readStarted.complete();
      await release.future;
    }
    if (failRead) throw StateError('synthetic preference read');
    return super.getAll();
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (key.contains(SubscriptionSyncService.departurePendingPrefix)) {
      return false;
    }
    return super.setValue(valueType, key, value);
  }
}

class _DeadlineStore extends InMemorySharedPreferencesStore {
  _DeadlineStore() : super.empty();
  bool delayClear = false;
  bool failClear = false;
  final failureRelease = Completer<void>();
  bool holdWrite = false;
  bool holdRead = false;
  bool delayNextRead = false;
  final release = Completer<void>();

  @override
  Future<Map<String, Object>> getAll() async {
    if (delayNextRead) {
      delayNextRead = false;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    } else if (holdRead) {
      await release.future;
    }
    return super.getAll();
  }

  @override
  Future<bool> remove(String key) async {
    // Clearing is healthy but asynchronous; it must not duplicate the marker's
    // timeout when the total deadline expires before this acknowledgement.
    if (failClear) {
      await failureRelease.future;
      return false;
    }
    if (delayClear) await Future<void>.delayed(const Duration(milliseconds: 1));
    return super.remove(key);
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (holdWrite) await release.future;
    return super.setValue(valueType, key, value);
  }
}

class _HeldDelete extends QueryInterceptor {
  _HeldDelete(this.release);
  final Completer<void>? release;

  @override
  Future<int> runDelete(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (release != null && !release!.isCompleted) await release!.future;
    return executor.runDelete(statement, args);
  }
}
