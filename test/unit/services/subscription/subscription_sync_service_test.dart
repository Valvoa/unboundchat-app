// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/isolate.dart';
import 'package:drift/native.dart';
// ignore: implementation_imports
import 'package:drift/src/remote/communication.dart'
    show ConnectionClosedException;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/common.dart' show SqlError;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/subscription/entitlement_clock.dart';
import 'package:unboundchat/services/subscription/revenuecat_product_catalog.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/subscription/subscription_sync_service.dart';

import '../../../helpers/mock_services.dart';

class _MockGoTrueClient extends Mock implements GoTrueClient {}

class _MockFunctionsClient extends Mock implements FunctionsClient {}

class _MockSupabaseQueryBuilder extends Mock implements SupabaseQueryBuilder {}

class _MockPostgrestListBuilder extends Mock
    implements PostgrestFilterBuilder<PostgrestList> {}

class _MockPostgrestSingleBuilder extends Mock
    implements PostgrestFilterBuilder<Map<String, dynamic>?> {
  _MockPostgrestSingleBuilder(this.response);
  final Future<Map<String, dynamic>?> Function() response;
  @override
  Future<R> then<R>(
    FutureOr<R> Function(Map<String, dynamic>?) onValue, {
    Function? onError,
  }) => response().then(onValue, onError: onError);
}

class _ConnectionClosedInsertInterceptor extends QueryInterceptor {
  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    return Future<int>.error(const ConnectionClosedException());
  }
}

class _ConnectionClosedReadInterceptor extends QueryInterceptor {
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (statement.contains('subscription_cache')) {
      return Future.error(const ConnectionClosedException());
    }
    return executor.runSelect(statement, args);
  }
}

class _TransientBusyInsertInterceptor extends QueryInterceptor {
  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    return Future<int>.error(
      SqliteException(
        extendedResultCode: SqlError.SQLITE_BUSY,
        message: 'database busy',
      ),
    );
  }
}

QueryExecutor _connectionClosedExecutor() =>
    NativeDatabase.memory().interceptWith(_ConnectionClosedInsertInterceptor());

QueryExecutor _transientBusyExecutor() =>
    NativeDatabase.memory().interceptWith(_TransientBusyInsertInterceptor());

final class _NoOpExecutorUser implements QueryExecutorUser {
  @override
  int get schemaVersion => 1;

  @override
  Future<void> beforeOpen(
    QueryExecutor executor,
    OpeningDetails details,
  ) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late MockSupabaseClient supabase;
  late _MockGoTrueClient auth;
  late _MockFunctionsClient functions;
  late SubscriptionSyncService service;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: LocalDataIdentity.authenticated('user-1'),
    );
    supabase = MockSupabaseClient();
    auth = _MockGoTrueClient();
    functions = _MockFunctionsClient();
    when(() => supabase.auth).thenReturn(auth);
    when(() => supabase.functions).thenReturn(functions);
    service = SubscriptionSyncService(supabase, db);
  });

  tearDown(() async {
    await db.close();
  });

  DateTime secondPrecision(DateTime value) =>
      DateTime.fromMillisecondsSinceEpoch(
        (value.millisecondsSinceEpoch ~/ 1000) * 1000,
      );

  User user(String id) => User(
    id: id,
    appMetadata: const {},
    userMetadata: const {},
    aud: 'authenticated',
    createdAt: DateTime.now().toIso8601String(),
  );

  void stubSubscriptionResponse(
    Future<Map<String, dynamic>?> Function() response,
  ) {
    final query = _MockSupabaseQueryBuilder();
    final selected = _MockPostgrestListBuilder();
    final single = _MockPostgrestSingleBuilder(response);
    when(() => supabase.from('user_subscriptions')).thenAnswer((_) => query);
    when(() => query.select()).thenAnswer((_) => selected);
    when(() => selected.eq('user_id', 'user-1')).thenAnswer((_) => selected);
    when(() => selected.maybeSingle()).thenAnswer((_) => single);
  }

  for (final failure in <Object>[
    const SocketException('PRIVATE_HOST'),
    TimeoutException('PRIVATE_URL'),
    const PostgrestException(message: 'PRIVATE_BODY', code: '42501'),
  ]) {
    test(
      'status read diagnoses ${failure.runtimeType} and preserves unknown',
      () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        stubSubscriptionResponse(() => Future.error(failure));
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final status = await service.syncStatus();
        expect(status.verification, EntitlementVerification.unknown);
        final output = logs.join('\n');
        if (failure is SocketException) {
          expect(output, contains('subscription.sync.degraded'));
          expect(output, contains('reason=network_unavailable'));
        } else if (failure is TimeoutException) {
          expect(output, contains('subscription.sync.timed_out'));
          expect(output, contains('reason=deadline_exceeded'));
        } else {
          expect(output, contains('subscription.sync.failed'));
          expect(output, contains('reason=permission_denied'));
        }
        expect(output, contains('errorCode=subscription_'));
        expect(output, isNot(contains('unknown_general')));
        expect(output, isNot(contains('performance.bounded_operation.failed')));
        expect(output, isNot(contains('PRIVATE_')));
      },
    );
  }

  for (final (signedOut, deleting, outcome) in [
    (false, true, 'cancelled'),
    (true, false, 'cancelled'),
    (false, false, 'failed'),
  ]) {
    test(
      'status read auth rejection signedOut=$signedOut deleting=$deleting is $outcome',
      () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        final retiring = SubscriptionSyncService(
          supabase,
          db,
          accountDeletionPending: () => deleting,
        );
        addTearDown(retiring.dispose);
        stubSubscriptionResponse(() async {
          if (signedOut) when(() => auth.currentUser).thenReturn(null);
          throw const PostgrestException(
            code: 'PGRST301',
            message: 'PRIVATE_AUTH_BODY',
          );
        });
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        expect(
          (await retiring.syncStatus()).verification,
          EntitlementVerification.unknown,
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=subscription.sync.$outcome'),
              contains('phase=status_read'),
              contains(
                'errorCode=${outcome == 'cancelled' ? 'subscription_signed_out' : 'subscription_read_failed'}',
              ),
              contains('errorRuntimeType='),
            ),
          ),
        );
        if (outcome == 'cancelled') {
          expect(logs.join(), isNot(contains('.failed')));
        }
        expect(logs.join(), isNot(contains('PRIVATE_')));
      },
    );
  }

  for (final deleting in [false, true]) {
    test('status read SQLSTATE 55000 deletion sentinel=$deleting', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      stubSubscriptionResponse(() async {
        throw PostgrestException(
          code: '55000',
          message: deleting ? 'account_deletion_in_progress' : 'PRIVATE_DEFECT',
        );
      });
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await service.syncStatus();
      expect(
        logs,
        contains(
          allOf(
            contains(
              'event=subscription.sync.${deleting ? 'blocked' : 'failed'}',
            ),
            contains(
              'errorCode=${deleting ? 'account_deletion_in_progress' : 'subscription_read_failed'}',
            ),
            contains('providerCode=55000'),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('PRIVATE_')));
    });
  }

  test(
    'retired service cancels cache reads and clears without database I/O',
    () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      service.dispose();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      expect(
        (await service.getCachedStatus()).verification,
        EntitlementVerification.unknown,
      );
      await service.clearCache(userId: 'user-1');
      expect(
        (await service.syncStatus()).verification,
        EntitlementVerification.unknown,
      );
      expect(logs.join(), contains('event=subscription.sync.cancelled'));
      expect(
        logs.join(),
        contains('event=subscription.cache_mutation.cancelled'),
      );
      expect(logs.join(), contains('errorCode=subscription_cache_retired'));
      expect(logs.join(), isNot(contains('.failed')));
    },
  );

  test(
    'closed partition cancels reads before the facade is disposed',
    () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      await db.close();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await service.getCachedStatus();
      await service.clearCache(userId: 'user-1');
      expect(logs.join(), contains('subscription.sync.cancelled'));
      expect(logs.join(), contains('subscription.cache_mutation.cancelled'));
      expect(logs.join(), contains('errorCode=subscription_cache_retired'));
      expect(logs.join(), isNot(contains('.failed')));
    },
  );

  test('auth rejection during known account deletion is observed', () async {
    when(() => auth.currentUser).thenReturn(user('user-1'));
    final deleting = SubscriptionSyncService(
      supabase,
      db,
      accountDeletionPending: () => true,
    );
    addTearDown(deleting.dispose);
    when(
      () => functions.invoke('sync-subscription', method: HttpMethod.post),
    ).thenThrow(const FunctionException(status: 401));
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await deleting.writeStatus(SubscriptionStatus.free(userId: 'user-1'));
    expect(logs.join(), contains('event=subscription.server_refresh.observed'));
    expect(logs.join(), contains('errorCode=subscription_signed_out'));
    expect(logs.join(), isNot(contains('.failed')));
  });

  test('cache clear failure has a mutation diagnosis', () async {
    when(() => auth.currentUser).thenReturn(user('user-1'));
    await db.customStatement('DROP TABLE subscription_cache');
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await service.clearCache(userId: 'user-1');
    expect(logs.join(), contains('event=subscription.cache_mutation.failed'));
    expect(
      logs.join(),
      contains('errorCode=subscription_cache_mutation_failed'),
    );
    expect(logs.join(), contains('sqliteCode=1'));
  });

  test('server refresh auth rejection after sign-out is observed', () async {
    when(() => auth.currentUser).thenReturn(user('user-1'));
    when(
      () => functions.invoke('sync-subscription', method: HttpMethod.post),
    ).thenAnswer((_) async {
      when(() => auth.currentUser).thenReturn(null);
      throw const FunctionException(status: 401);
    });
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await service.writeStatus(SubscriptionStatus.free(userId: 'user-1'));
    expect(logs.join(), contains('event=subscription.server_refresh.observed'));
    expect(logs.join(), contains('errorCode=subscription_signed_out'));
    expect(logs.join(), isNot(contains('.failed')));
  });

  test('cache read failure identifies database cause', () async {
    when(() => auth.currentUser).thenReturn(user('user-1'));
    // A real query of an unavailable cache, not a mocked status mapper.
    await db.customStatement('DROP TABLE subscription_cache');
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final status = await service.getCachedStatus();
    expect(status.verification, EntitlementVerification.unknown);
    final output = logs.join('\n');
    expect(output, contains('reason=database_error'));
    expect(output, contains('sqliteCode=1'));
    expect(output, contains('cacheStep=query'));
    expect(output, contains('disposed=false'));
    expect(output, contains('errorCode=subscription_cache_read_failed'));
  });

  test(
    'cache IPC closure has a stable diagnosis independent of obfuscation',
    () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final closedDb = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(
          _ConnectionClosedReadInterceptor(),
        ),
        localDataIdentity: LocalDataIdentity.authenticated('user-1'),
      );
      addTearDown(closedDb.close);
      final closedService = SubscriptionSyncService(supabase, closedDb);
      addTearDown(closedService.dispose);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final status = await closedService.getCachedStatus();
      expect(status.verification, EntitlementVerification.unknown);
      expect(
        logs,
        contains(
          allOf(
            contains('event=subscription.sync.failed'),
            contains('reason=cache_connection_closed'),
            contains('cacheStep=query'),
            contains('errorCode=subscription_cache_read_failed'),
          ),
        ),
      );
    },
  );

  test(
    'duplicate cache rows report ambiguity without granting access',
    () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      for (final isPro in [true, false]) {
        await db
            .into(db.subscriptionCache)
            .insert(
              SubscriptionCacheCompanion.insert(
                userId: 'user-1',
                isPro: Value(isPro),
                status: SubscriptionPlanStatus.active,
              ),
            );
      }
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final status = await service.getCachedStatus();
      expect(status.verification, EntitlementVerification.unknown);
      expect(status.isPro, isFalse);
      expect(
        logs,
        contains(
          allOf(
            contains('event=subscription.sync.failed'),
            contains('reason=cache_duplicate_rows'),
            contains('errorCode=subscription_cache_read_failed'),
            contains('cacheStep=query'),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('subscription.sync.ok')));
    },
  );

  test(
    'invalid cached enum is diagnosed separately from database I/O',
    () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      await db.customStatement(
        'INSERT INTO subscription_cache (user_id, status) VALUES (?, ?)',
        ['user-1', 'PRIVATE_INVALID_STATUS'],
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final status = await service.getCachedStatus();
      expect(status.verification, EntitlementVerification.unknown);
      expect(
        logs,
        contains(
          allOf(
            contains('event=subscription.sync.failed'),
            contains('reason=cache_value_invalid'),
            contains('cacheStep=query'),
            contains('errorCode=subscription_cache_read_failed'),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('PRIVATE_INVALID_STATUS')));
    },
  );

  PostgresChangePayload realtimePayload({
    required PostgresChangeEvent event,
    Map<String, dynamic> newRecord = const {},
    Map<String, dynamic> oldRecord = const {},
  }) {
    return PostgresChangePayload(
      schema: 'public',
      table: 'user_subscriptions',
      commitTimestamp: DateTime.utc(2026, 7, 22, 9),
      eventType: event,
      newRecord: newRecord,
      oldRecord: oldRecord,
      errors: null,
    );
  }

  Map<String, dynamic> paidBillingRow({
    required DateTime verifiedAt,
    required DateTime expiresAt,
  }) {
    return {
      'user_id': 'user-1',
      'is_pro': true,
      'plan_id': 'pro_monthly',
      'status': 'active',
      'subscription_expires_at': expiresAt.toIso8601String(),
      'billing_source': 'revenuecat',
      'billing_verified_at': verifiedAt.toIso8601String(),
      'revenuecat_environment': 'production',
      'revenuecat_product_id': RevenueCatProductCatalog.androidMonthlyProductId,
      'revenuecat_entitlement_id': RevenueCatProductCatalog.entitlementId,
      'revenuecat_observed_at_ms': verifiedAt.millisecondsSinceEpoch,
    };
  }

  Map<String, dynamic> freeBillingRow(DateTime verifiedAt) {
    return {
      'user_id': 'user-1',
      'is_pro': false,
      'plan_id': 'free',
      'status': 'none',
      'billing_source': 'revenuecat',
      'billing_verified_at': verifiedAt.toIso8601String(),
      'revenuecat_environment': 'production',
      'revenuecat_observed_at_ms': verifiedAt.millisecondsSinceEpoch,
    };
  }

  Map<String, dynamic> freeTrialRow({
    required DateTime startedAt,
    DateTime? expiresAt,
  }) {
    return {
      'user_id': 'user-1',
      'is_pro': false,
      'has_promo_access': false,
      'plan_id': 'free',
      'status': 'none',
      'trial_started_at': startedAt.toIso8601String(),
      'trial_expires_at': expiresAt?.toIso8601String(),
    };
  }

  SubscriptionStatus callerStatus(EntitlementVerification verification) {
    return SubscriptionStatus(
      userId: 'user-1',
      isPro: true,
      planId: 'pro_monthly',
      status: SubscriptionPlanStatus.active,
      expiresAt: DateTime.now().toUtc().add(const Duration(days: 30)),
      verification: verification,
    );
  }

  void stubWriteResponse({required int status, required Object? data}) {
    when(
      () => functions.invoke('sync-subscription', method: HttpMethod.post),
    ).thenAnswer((_) async => FunctionResponse(status: status, data: data));
  }

  Future<List<SubscriptionStatus>> writeAndCollect(
    SubscriptionSyncService syncService,
    SubscriptionStatus caller,
  ) async {
    final emitted = <SubscriptionStatus>[];
    final subscription = syncService.statusStream.listen(emitted.add);
    await syncService.writeStatus(caller);
    await Future<void>.delayed(Duration.zero);
    await subscription.cancel();
    return emitted;
  }

  Future<void> insertCacheRow({
    required String userId,
    required bool isPro,
    String planId = 'trial',
    DateTime? trialExpiresAt,
    DateTime? lastVerifiedAt,
  }) {
    return db
        .into(db.subscriptionCache)
        .insert(
          SubscriptionCacheCompanion.insert(
            userId: userId,
            isPro: Value(isPro),
            planId: Value(planId),
            status: SubscriptionPlanStatus.active,
            lastVerifiedAt: Value(lastVerifiedAt ?? DateTime.now()),
            trialStartedAt: Value(
              trialExpiresAt?.subtract(const Duration(days: 5)),
            ),
            trialExpiresAt: Value(trialExpiresAt),
          ),
        );
  }

  group('getCachedStatus', () {
    test('keeps an active trial entitled from cache', () async {
      final user = User(
        id: 'user-1',
        appMetadata: const {},
        userMetadata: const {},
        aud: 'authenticated',
        createdAt: DateTime.now().toIso8601String(),
      );
      when(() => auth.currentUser).thenReturn(user);
      final expires = secondPrecision(
        DateTime.now().add(const Duration(days: 10)),
      );
      await insertCacheRow(
        userId: 'user-1',
        isPro: true,
        trialExpiresAt: expires,
      );

      final status = await service.getCachedStatus();

      expect(status.trialExpiresAt, expires);
      expect(status.effectivelyPro, isTrue);
    });

    test('falls back to the most recent cache row when auth is unavailable '
        '(offline token expiry must not downgrade to free)', () async {
      when(() => auth.currentUser).thenReturn(null);
      final expires = secondPrecision(
        DateTime.now().add(const Duration(days: 3)),
      );
      await insertCacheRow(
        userId: 'user-1',
        isPro: true,
        trialExpiresAt: expires,
      );

      final status = await service.getCachedStatus();

      expect(status.userId, 'user-1');
      expect(status.trialExpiresAt, expires);
      expect(status.effectivelyPro, isTrue);
    });

    test('expired cached trial is not entitled', () async {
      when(() => auth.currentUser).thenReturn(null);
      await insertCacheRow(
        userId: 'user-1',
        isPro: true,
        trialExpiresAt: DateTime.now().subtract(const Duration(days: 30)),
        lastVerifiedAt: DateTime.now().subtract(const Duration(days: 30)),
      );

      final status = await service.getCachedStatus();

      expect(status.effectivelyPro, isFalse);
    });

    test('no auth and no cache stays free', () async {
      when(() => auth.currentUser).thenReturn(null);

      final status = await service.getCachedStatus();

      expect(status.isPro, isFalse);
      expect(status.planId, 'free');
    });
  });

  test(
    'scoped cache clear preserves non-owner rows in the partition',
    () async {
      when(() => auth.currentUser).thenReturn(null);
      await insertCacheRow(userId: 'user-1', isPro: true);
      await insertCacheRow(userId: 'foreign-row', isPro: true);

      await service.clearCache(userId: 'user-1');

      final rows = await db.select(db.subscriptionCache).get();
      expect(rows.map((row) => row.userId), ['foreign-row']);
    },
  );

  test(
    'a different signed-in account cannot inherit the partition cache',
    () async {
      final otherUser = User(
        id: 'user-2',
        appMetadata: const {},
        userMetadata: const {},
        aud: 'authenticated',
        createdAt: DateTime.now().toIso8601String(),
      );
      when(() => auth.currentUser).thenReturn(otherUser);
      await insertCacheRow(userId: 'user-1', isPro: true);

      final status = await service.getCachedStatus();

      expect(status.userId, 'user-2');
      expect(status.effectivelyPro, isFalse);
      expect(status.verification, EntitlementVerification.unknown);
    },
  );

  test('a stale service cannot cache the next account entitlement', () async {
    final otherUser = User(
      id: 'user-2',
      appMetadata: const {},
      userMetadata: const {},
      aud: 'authenticated',
      createdAt: DateTime.now().toIso8601String(),
    );
    when(() => auth.currentUser).thenReturn(otherUser);
    final now = DateTime.utc(2026, 7, 19, 12);

    await service.cacheServerStatusForTesting(
      SubscriptionStatus(
        userId: 'user-2',
        isPro: true,
        planId: 'trial',
        status: SubscriptionPlanStatus.active,
        trialExpiresAt: now.add(const Duration(days: 2)),
        verification: EntitlementVerification.server,
      ),
      now,
    );

    expect(await db.select(db.subscriptionCache).get(), isEmpty);
  });

  group('server cache policy', () {
    test('generic server paid status cannot seed offline Pro', () async {
      final user = User(
        id: 'user-1',
        appMetadata: const {},
        userMetadata: const {},
        aud: 'authenticated',
        createdAt: DateTime.now().toIso8601String(),
      );
      when(() => auth.currentUser).thenReturn(user);
      final now = DateTime.utc(2026, 7, 19, 12);
      await service.cacheServerStatusForTesting(
        SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
          expiresAt: now.add(const Duration(days: 30)),
          verification: EntitlementVerification.server,
        ),
        now,
      );

      final cached = await service.getCachedStatus();

      expect(cached.effectivelyProAt(now), isFalse);
      expect(cached.verification, EntitlementVerification.unknown);
    });

    test('server trial may seed offline continuity', () async {
      final user = User(
        id: 'user-1',
        appMetadata: const {},
        userMetadata: const {},
        aud: 'authenticated',
        createdAt: DateTime.now().toIso8601String(),
      );
      when(() => auth.currentUser).thenReturn(user);
      final now = DateTime.utc(2026, 7, 19, 12);
      await service.cacheServerStatusForTesting(
        SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'trial',
          status: SubscriptionPlanStatus.active,
          trialExpiresAt: now.add(const Duration(days: 2)),
          verification: EntitlementVerification.server,
        ),
        now,
      );

      final cached = await service.getCachedStatus();

      expect(cached.effectivelyProAt(now), isTrue);
      expect(cached.verification, EntitlementVerification.cached);
    });

    test('expired server promo retains its offline grace anchor', () async {
      final user = User(
        id: 'user-1',
        appMetadata: const {},
        userMetadata: const {},
        aud: 'authenticated',
        createdAt: DateTime.now().toIso8601String(),
      );
      when(() => auth.currentUser).thenReturn(user);
      final now = secondPrecision(DateTime.now());
      final promoExpiry = now.subtract(const Duration(days: 1));
      await service.cacheServerStatusForTesting(
        SubscriptionStatus(
          userId: 'user-1',
          isPro: false,
          planId: 'free',
          status: SubscriptionPlanStatus.none,
          promoAccessExpiresAt: promoExpiry,
          verification: EntitlementVerification.server,
        ),
        now,
      );

      final cached = await service.getCachedStatus();

      expect(cached.planId, 'promo');
      expect(cached.promoAccessExpiresAt, promoExpiry);
      expect(cached.effectivelyProAt(now), isTrue);
      expect(cached.canUseSyncAt(now), isTrue);
    });
    test(
      'open-ended promo after store expiry survives the cache round trip',
      () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        final now = secondPrecision(DateTime.now().toUtc());
        final verifiedAt = now.subtract(const Duration(hours: 1));
        stubSubscriptionResponse(
          () async => {
            'user_id': 'user-1',
            'is_pro': false,
            'plan_id': 'free',
            'status': 'expired',
            'subscription_expires_at': now
                .subtract(const Duration(days: 2))
                .toIso8601String(),
            'original_purchase_platform': 'play_store',
            'billing_source': 'revenuecat',
            'billing_verified_at': verifiedAt.toIso8601String(),
            'revenuecat_environment': 'production',
            'revenuecat_product_id':
                RevenueCatProductCatalog.androidYearlyProductId,
            'revenuecat_entitlement_id': RevenueCatProductCatalog.entitlementId,
            'revenuecat_observed_at_ms': verifiedAt.millisecondsSinceEpoch,
            'has_promo_access': true,
            'promo_access_reason': 'beta_tester',
            'promo_access_expires_at': null,
          },
        );

        final server = await service.syncStatus();
        expect(server.verification, EntitlementVerification.serverBilling);
        expect(server.planId, 'promo');
        final row = (await db.select(db.subscriptionCache).get()).single;
        expect(row.planId, 'promo');
        expect(row.expiresAt, isNull);

        final cached = await service.getCachedStatus();
        final later = now.add(const Duration(days: 30));
        expect(cached.verification, EntitlementVerification.cached);
        expect(cached.hasPromoAccess, isTrue);
        expect(cached.promoAccessExpiresAt, isNull);
        expect(cached.effectivelyProAt(later), isTrue);
        expect(cached.canUseSyncAt(later), isTrue);
        expect(cached.isInSyncGracePeriodAt(later), isFalse);
      },
    );

    group('a promotion never shortens a longer cached paid term', () {
      // chatapp-nuihj: the server row does not know the store term yet.
      Map<String, dynamic> promoOnlyRow(DateTime? promoEnd) => {
        'user_id': 'user-1',
        'is_pro': false,
        'plan_id': 'free',
        'status': 'none',
        'has_promo_access': true,
        'promo_access_reason': 'beta_tester',
        'promo_access_expires_at': promoEnd?.toUtc().toIso8601String(),
      };

      Future<DateTime> seedStorePaidTerm(Duration remaining) async {
        final paidEnd = secondPrecision(DateTime.now().add(remaining));
        stubWriteResponse(status: 204, data: null);
        await service.writeStatus(
          SubscriptionStatus(
            userId: 'user-1',
            isPro: true,
            planId: 'pro_yearly',
            status: SubscriptionPlanStatus.active,
            expiresAt: paidEnd,
            verification: EntitlementVerification.store,
          ),
        );
        final row = (await db.select(db.subscriptionCache).get()).single;
        expect(row.planId, 'pro_yearly');
        return paidEnd;
      }

      test('a server promo refresh keeps the paid end on disk', () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final paidEnd = await seedStorePaidTerm(const Duration(days: 300));
        stubSubscriptionResponse(
          () async => promoOnlyRow(DateTime.now().add(const Duration(days: 1))),
        );

        final server = await service.syncStatus();
        expect(server.verification, EntitlementVerification.server);
        expect(server.planId, 'promo');

        final row = (await db.select(db.subscriptionCache).get()).single;
        expect(row.planId, 'pro_yearly');
        expect(row.expiresAt!.isAtSameMomentAs(paidEnd), isTrue);
        expect(
          logs,
          contains(
            allOf(
              contains('event=subscription.cache_mutation.trace'),
              contains('phase=paid_term_kept'),
            ),
          ),
        );
        final cached = await service.getCachedStatus();
        expect(cached.planId, 'pro_yearly');
        expect(cached.verification, EntitlementVerification.cached);

        // The next launch is offline, after the promotion and its grace.
        final later = DateTime.now().add(const Duration(days: 5));
        final offline = SubscriptionEntitlementReconciler.reconcileAt(
          cachedStatus: SubscriptionStatus.fromCacheAt(row, later),
          expectedUserId: 'user-1',
          now: later,
        );
        expect(offline.planId, 'pro_yearly');
        expect(offline.expiresAt!.isAtSameMomentAs(paidEnd), isTrue);
        expect(offline.effectivelyProAt(later), isTrue);
        expect(offline.canUseSyncAt(later), isTrue);
        expect(offline.isInSyncGracePeriodAt(later), isFalse);
        final beforePaidEnd = paidEnd.subtract(const Duration(minutes: 1));
        expect(offline.effectivelyProAt(beforePaidEnd), isTrue);
      });

      for (final (label, paidRemaining, promoRemaining) in [
        ('a paid term that ends first', 1, 30),
        ('an open-ended promotion', 300, null),
      ]) {
        test('$label is cached as the promotion', () async {
          when(() => auth.currentUser).thenReturn(user('user-1'));
          await seedStorePaidTerm(Duration(days: paidRemaining));
          final promoEnd = promoRemaining == null
              ? null
              : secondPrecision(
                  DateTime.now().add(Duration(days: promoRemaining)),
                );
          stubSubscriptionResponse(() async => promoOnlyRow(promoEnd));

          await service.syncStatus();

          final row = (await db.select(db.subscriptionCache).get()).single;
          expect(row.planId, 'promo');
          expect(row.isPro, isTrue);
          if (promoEnd == null) {
            expect(row.expiresAt, isNull);
          } else {
            expect(row.expiresAt!.isAtSameMomentAs(promoEnd), isTrue);
          }
        });
      }

      test('an unreadable cache row skips the write visibly', () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        final closedDb = AppDatabase.forTesting(
          NativeDatabase.memory().interceptWith(
            _ConnectionClosedReadInterceptor(),
          ),
          localDataIdentity: LocalDataIdentity.authenticated('user-1'),
        );
        addTearDown(closedDb.close);
        var writes = 0;
        final closedService = SubscriptionSyncService(
          supabase,
          closedDb,
          cacheWrite: (_) async => writes++,
        );
        addTearDown(closedService.dispose);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final now = DateTime.now();

        final consistent = await closedService.cacheServerStatusForTesting(
          SubscriptionStatus.fromJsonAt(
            promoOnlyRow(now.add(const Duration(days: 1))),
            now,
          ),
          now,
        );

        expect(consistent, isFalse);
        expect(writes, 0);
        expect(
          logs,
          contains(
            allOf(
              contains('event=subscription.cache_mutation.failed'),
              contains('phase=merge_read'),
              contains('reason=cache_connection_closed'),
              contains('errorCode=subscription_cache_read_failed'),
            ),
          ),
        );
      });
    });

    test('verified server billing paid status seeds offline Pro', () async {
      final user = User(
        id: 'user-1',
        appMetadata: const {},
        userMetadata: const {},
        aud: 'authenticated',
        createdAt: DateTime.now().toIso8601String(),
      );
      when(() => auth.currentUser).thenReturn(user);
      final now = DateTime.utc(2026, 7, 19, 12);
      await service.cacheServerStatusForTesting(
        SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'pro_yearly',
          status: SubscriptionPlanStatus.active,
          expiresAt: now.add(const Duration(days: 300)),
          verification: EntitlementVerification.serverBilling,
        ),
        now,
      );

      final cached = await service.getCachedStatus();

      expect(cached.planId, 'pro_yearly');
      expect(cached.effectivelyProAt(now), isTrue);
      expect(cached.verification, EntitlementVerification.cached);
    });

    test('verified server billing free removes a stale cached grant', () async {
      final user = User(
        id: 'user-1',
        appMetadata: const {},
        userMetadata: const {},
        aud: 'authenticated',
        createdAt: DateTime.now().toIso8601String(),
      );
      when(() => auth.currentUser).thenReturn(user);
      final now = DateTime.utc(2026, 7, 19, 12);
      await insertCacheRow(
        userId: 'user-1',
        isPro: true,
        trialExpiresAt: now.add(const Duration(days: 5)),
      );

      await service.cacheServerStatusForTesting(
        SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.serverBilling,
        ),
        now,
      );
      final cached = await service.getCachedStatus();

      expect(cached.effectivelyProAt(now), isFalse);
      expect(await db.select(db.subscriptionCache).get(), isEmpty);
    });
  });

  group('cache mutation retries', () {
    test('paid cache write retries transient failures then persists', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final driftIsolate = DriftIsolate.inCurrent(_transientBusyExecutor);
      final remoteConnection = await driftIsolate.connect();
      await remoteConnection.executor.ensureOpen(_NoOpExecutorUser());
      addTearDown(() async {
        await remoteConnection.executor.close();
        await driftIsolate.shutdownAll();
      });
      var attempts = 0;
      final retryingService = SubscriptionSyncService(
        supabase,
        db,
        cacheRetryDelay: Duration.zero,
        cacheWrite: (status) async {
          attempts++;
          if (attempts < 3) {
            await remoteConnection.executor.runInsert(
              'INSERT INTO subscription_cache DEFAULT VALUES',
              const [],
            );
          }
          await db.transaction(() async {
            await (db.delete(
              db.subscriptionCache,
            )..where((row) => row.userId.equals('user-1'))).go();
            await db
                .into(db.subscriptionCache)
                .insert(status.toCacheCompanion());
          });
        },
      );
      addTearDown(retryingService.dispose);
      final now = DateTime.utc(2026, 7, 19, 12);

      final success = await retryingService.cacheServerStatusForTesting(
        SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
          expiresAt: now.add(const Duration(days: 30)),
          verification: EntitlementVerification.serverBilling,
        ),
        now,
      );

      expect(success, isTrue);
      expect(attempts, 3);
      final rows = await db.select(db.subscriptionCache).get();
      expect(rows, hasLength(1));
      expect(rows.single.planId, 'pro_monthly');
      expect(rows.single.isPro, isTrue);
    });

    test(
      'verified denial retries transient delete and removes stale Pro',
      () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        await insertCacheRow(userId: 'user-1', isPro: true);
        var attempts = 0;
        final retryingService = SubscriptionSyncService(
          supabase,
          db,
          cacheRetryDelay: Duration.zero,
          cacheDelete: (userId) async {
            attempts++;
            if (attempts < 3) throw StateError('database busy');
            await (db.delete(
              db.subscriptionCache,
            )..where((row) => row.userId.equals(userId))).go();
          },
        );
        addTearDown(retryingService.dispose);

        final success = await retryingService.cacheServerStatusForTesting(
          SubscriptionStatus.free(
            userId: 'user-1',
            verification: EntitlementVerification.serverBilling,
          ),
          DateTime.utc(2026, 7, 19, 12),
        );

        expect(success, isTrue);
        expect(attempts, 3);
        expect(await db.select(db.subscriptionCache).get(), isEmpty);
      },
    );

    test('programming errors fail fast with an observable failure', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      var attempts = 0;
      final retryingService = SubscriptionSyncService(
        supabase,
        db,
        cacheRetryDelay: Duration.zero,
        cacheWrite: (_) async {
          attempts++;
          throw StateError('persistent database failure');
        },
      );
      addTearDown(retryingService.dispose);
      final now = DateTime.utc(2026, 7, 19, 12);

      final success = await retryingService.cacheServerStatusForTesting(
        SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'trial',
          status: SubscriptionPlanStatus.active,
          trialExpiresAt: now.add(const Duration(days: 2)),
          verification: EntitlementVerification.server,
        ),
        now,
      );

      expect(success, isFalse);
      expect(attempts, 1);
      expect(await db.select(db.subscriptionCache).get(), isEmpty);
    });

    test(
      'wrapped connection-closed errors fail fast after one attempt',
      () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        final driftIsolate = DriftIsolate.inCurrent(_connectionClosedExecutor);
        final remoteConnection = await driftIsolate.connect();
        await remoteConnection.executor.ensureOpen(_NoOpExecutorUser());
        addTearDown(() async {
          await remoteConnection.executor.close();
          await driftIsolate.shutdownAll();
        });
        var attempts = 0;
        final logger = AppLogger.instance;
        final logLines = <String>[];
        logger.installSessionSink(logLines.add);
        addTearDown(logger.clearSessionSink);
        final retryingService = SubscriptionSyncService(
          supabase,
          db,
          cacheRetryDelay: Duration.zero,
          cacheWrite: (status) async {
            attempts++;
            await remoteConnection.executor.runInsert(
              'INSERT INTO subscription_cache DEFAULT VALUES',
              const [],
            );
          },
        );
        addTearDown(retryingService.dispose);
        final now = DateTime.utc(2026, 7, 19, 12);

        final success = await retryingService.cacheServerStatusForTesting(
          SubscriptionStatus(
            userId: 'user-1',
            isPro: true,
            planId: 'trial',
            status: SubscriptionPlanStatus.active,
            trialExpiresAt: now.add(const Duration(days: 2)),
            verification: EntitlementVerification.server,
          ),
          now,
        );

        expect(success, isFalse);
        expect(attempts, 1);
        expect(
          logLines,
          contains(
            allOf(
              contains(LogEvents.subscriptionCacheMutationFailed.id),
              contains('attemptCount=1'),
              contains('Error type: ConnectionClosedException'),
            ),
          ),
        );
      },
    );
  });

  group('legacy trial degradation diagnostic', () {
    test('emits once across fetch and realtime until a normal record resets '
        'the episode', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final now = DateTime.now().toUtc();
      final exceptional = freeTrialRow(
        startedAt: now.subtract(const Duration(days: 1)),
      );
      final normal = freeTrialRow(
        startedAt: now.subtract(const Duration(days: 1)),
        expiresAt: now.add(const Duration(days: 6)),
      );
      stubSubscriptionResponse(() async => exceptional);
      final logger = AppLogger.instance;
      final logLines = <String>[];
      logger.installSessionSink(logLines.add);
      addTearDown(logger.clearSessionSink);

      final initial = await service.syncStatus();
      expect(initial.hasLegacyTrialDegradation, isTrue);
      for (var update = 0; update < 3; update++) {
        await service.handleRealtimeUpdateForTesting(
          realtimePayload(
            event: PostgresChangeEvent.update,
            newRecord: exceptional,
          ),
        );
      }

      Iterable<String> degradedLines() => logLines.where(
        (line) => line.contains(LogEvents.subscriptionLegacyTrialDegraded.id),
      );
      expect(degradedLines(), hasLength(1));

      await service.handleRealtimeUpdateForTesting(
        realtimePayload(event: PostgresChangeEvent.update, newRecord: normal),
      );
      await service.handleRealtimeUpdateForTesting(
        realtimePayload(
          event: PostgresChangeEvent.update,
          newRecord: exceptional,
        ),
      );
      await service.handleRealtimeUpdateForTesting(
        realtimePayload(
          event: PostgresChangeEvent.update,
          newRecord: exceptional,
        ),
      );

      expect(degradedLines(), hasLength(2));
    });

    test('finite trial forwards no warning and exceptional episode forwards '
        'at most one', () async {
      SharedPreferences.setMockInitialValues({
        AnalyticsService.enabledPreferenceKey: true,
        'analytics_enabled_explicit': true,
      });
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final remoteCalls = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (name, parameters) async {
          remoteCalls.add(Map<String, dynamic>.from(parameters));
          return 'recorded';
        },
      );
      await analytics.initialize();
      remoteCalls.clear();
      final logger = AppLogger.instance;
      logger.clearRemoteSink();
      logger.clearEventTrailForTesting();
      logger.installRemoteSink(analytics);
      addTearDown(logger.clearRemoteSink);
      final now = DateTime.now().toUtc();
      final finite = freeTrialRow(
        startedAt: now.subtract(const Duration(days: 1)),
        expiresAt: now.add(const Duration(days: 6)),
      );
      final exceptional = freeTrialRow(
        startedAt: now.subtract(const Duration(days: 1)),
      );
      stubSubscriptionResponse(() async => finite);

      final normalStatus = await service.syncStatus();
      await Future<void>.delayed(Duration.zero);

      expect(normalStatus.hasLegacyTrialDegradation, isFalse);
      expect(
        remoteCalls.where((call) => call['p_level'] == 'warning'),
        isEmpty,
      );

      for (var update = 0; update < 3; update++) {
        await service.handleRealtimeUpdateForTesting(
          realtimePayload(
            event: PostgresChangeEvent.update,
            newRecord: exceptional,
          ),
        );
      }
      await Future<void>.delayed(Duration.zero);

      final forwardedWarnings = remoteCalls.where(
        (call) => call['p_level'] == 'warning',
      );
      expect(forwardedWarnings, hasLength(1));
      expect(
        forwardedWarnings.single['p_event'],
        LogEvents.subscriptionLegacyTrialDegraded.id,
      );
    });
  });

  group('syncStatus', () {
    test('auth unavailable falls back to cache instead of free', () async {
      when(() => auth.currentUser).thenReturn(null);
      final expires = secondPrecision(
        DateTime.now().add(const Duration(days: 3)),
      );
      await insertCacheRow(
        userId: 'user-1',
        isPro: true,
        trialExpiresAt: expires,
      );

      final status = await service.syncStatus();

      expect(status.trialExpiresAt, expires);
      expect(status.effectivelyPro, isTrue);
    });

    test('missing server row preserves trusted same-account cache', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      stubSubscriptionResponse(() async => null);
      final expires = secondPrecision(
        DateTime.now().add(const Duration(days: 3)),
      );
      await insertCacheRow(
        userId: 'user-1',
        isPro: true,
        trialExpiresAt: expires,
      );

      final status = await service.syncStatus();

      expect(status.userId, 'user-1');
      expect(status.trialExpiresAt, expires);
      expect(status.effectivelyPro, isTrue);
      expect(status.verification, EntitlementVerification.cached);
      expect(await db.select(db.subscriptionCache).get(), hasLength(1));
    });

    test(
      'transient server error preserves trusted same-account cache',
      () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        stubSubscriptionResponse(() => Future.error(Exception('offline')));
        final expires = secondPrecision(
          DateTime.now().add(const Duration(days: 3)),
        );
        await insertCacheRow(
          userId: 'user-1',
          isPro: true,
          trialExpiresAt: expires,
        );

        final status = await service.syncStatus();

        expect(status.userId, 'user-1');
        expect(status.effectivelyPro, isTrue);
        expect(status.verification, EntitlementVerification.cached);
        expect(await db.select(db.subscriptionCache).get(), hasLength(1));
      },
    );

    test(
      'fresh server cache decision uses the injected trusted clock',
      () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        final deviceNow = DateTime.now().toUtc();
        final expiresAt = deviceNow.add(const Duration(days: 30));
        var wall = expiresAt.add(const Duration(days: 10));
        final clock = MonotonicEntitlementClock(
          wallNow: () => wall,
          monotonicNow: () => Duration.zero,
        );
        clock.now();
        wall = deviceNow;
        final clockedService = SubscriptionSyncService(
          supabase,
          db,
          entitlementClock: clock,
        );
        addTearDown(clockedService.dispose);
        stubSubscriptionResponse(
          () async =>
              paidBillingRow(verifiedAt: deviceNow, expiresAt: expiresAt),
        );
        await insertCacheRow(userId: 'user-1', isPro: true);

        await clockedService.syncStatus();

        expect(await db.select(db.subscriptionCache).get(), isEmpty);
      },
    );
  });

  test(
    'guest refresh and realtime skips do not log ownership mismatch',
    () async {
      when(() => auth.currentUser).thenReturn(null);
      final logger = AppLogger.instance;
      final previousSettings = logger.settings;
      final logLines = <String>[];
      logger.updateSettings(previousSettings.copyWith(debugEnabled: true));
      logger.installSessionSink(logLines.add);
      addTearDown(() {
        logger.clearSessionSink();
        logger.updateSettings(previousSettings);
      });

      await service.writeStatus(SubscriptionStatus.free());
      await service.subscribeToRealtimeUpdates();

      expect(
        logLines,
        contains(
          contains(
            'event=subscription.server_refresh.trace reason=unauthenticated',
          ),
        ),
      );
      expect(
        logLines,
        contains(
          contains('event=subscription.realtime.trace reason=unauthenticated'),
        ),
      );
      expect(
        logLines.where((line) => line.contains('ownership mismatch')),
        isEmpty,
      );
    },
  );

  group('ownership fence diagnostics', () {
    List<String> captureDebugLogs() {
      final logger = AppLogger.instance;
      final previousSettings = logger.settings;
      final logLines = <String>[];
      logger.updateSettings(previousSettings.copyWith(debugEnabled: true));
      logger.installSessionSink(logLines.add);
      addTearDown(() {
        logger.clearSessionSink();
        logger.updateSettings(previousSettings);
      });
      return logLines;
    }

    // Sign-in sets the auth user before the local data leaves Guest.
    SubscriptionSyncService guestPartitionService() {
      final guestDb = AppDatabase.forTesting(
        NativeDatabase.memory(),
        localDataIdentity: const LocalDataIdentity.guest(),
      );
      addTearDown(guestDb.close);
      final guestService = SubscriptionSyncService(supabase, guestDb);
      addTearDown(guestService.dispose);
      return guestService;
    }

    test('status read fenced during sign-in logs an identity transition, '
        'not an ownership fault', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final guestService = guestPartitionService();
      final logLines = captureDebugLogs();

      final status = await guestService.syncStatus();

      expect(status.userId, 'user-1');
      expect(status.isPro, isFalse);
      expect(status.verification, EntitlementVerification.unknown);
      final fenced = logLines
          .where((line) => line.contains('reason=identity_transition'))
          .toList();
      expect(fenced, hasLength(1));
      // The read logged sync.started at INFO, so it ends with an INFO
      // terminal line that survives in a log without debug verbosity.
      expect(fenced.single, contains(RegExp(r'\bINFO\b')));
      expect(fenced.single, contains('event=subscription.sync.ok'));
      expect(fenced.single, contains('phase=status_read'));
      expect(fenced.single, contains('operationId='));
      expect(fenced.single, contains('elapsedMs='));
      expect(fenced.single, isNot(contains('errorCode=')));
      expect(logLines.where((line) => line.contains('.blocked')), isEmpty);
    });

    test('server refresh and realtime setup fenced during sign-in log an '
        'identity transition', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final guestService = guestPartitionService();
      final logLines = captureDebugLogs();

      await guestService.writeStatus(SubscriptionStatus.free());
      await guestService.subscribeToRealtimeUpdates();

      final fenced = logLines
          .where((line) => line.contains('reason=identity_transition'))
          .toList();
      expect(fenced, hasLength(2));
      expect(fenced.first, contains('event=subscription.server_refresh.trace'));
      expect(fenced.last, contains('event=subscription.realtime.trace'));
      expect(fenced.join(), isNot(contains('errorCode=')));
      expect(logLines.where((line) => line.contains('.blocked')), isEmpty);
      verifyNever(
        () => functions.invoke('sync-subscription', method: HttpMethod.post),
      );
      verifyNever(() => supabase.channel(any()));
    });

    test('another account on the partition still logs an ownership '
        'mismatch', () async {
      when(() => auth.currentUser).thenReturn(user('user-2'));
      final logLines = captureDebugLogs();

      final status = await service.syncStatus();
      await service.writeStatus(SubscriptionStatus.free());
      await service.subscribeToRealtimeUpdates();

      expect(status.userId, 'user-2');
      expect(status.verification, EntitlementVerification.unknown);
      expect(
        logLines.where((line) => line.contains('identity_transition')),
        isEmpty,
      );
      expect(
        logLines,
        contains(
          allOf(
            contains(RegExp(r'\bWARNING\b')),
            contains('event=subscription.sync.blocked'),
            contains('phase=status_read'),
            contains('reason=ownership_mismatch'),
            contains('errorCode=sync_identity_mismatch'),
            contains('operationId='),
            contains('elapsedMs='),
          ),
        ),
      );
      expect(
        logLines,
        contains(
          allOf(
            contains(RegExp(r'\bWARNING\b')),
            contains('event=subscription.sync.blocked'),
            contains('phase=server_refresh'),
            contains('reason=ownership_mismatch'),
          ),
        ),
      );
      expect(
        logLines,
        contains(
          allOf(
            contains(RegExp(r'\bWARNING\b')),
            contains('event=subscription.realtime.blocked'),
            contains('reason=ownership_mismatch'),
          ),
        ),
      );
    });
  });

  test(
    'quiescent owner cannot repopulate cache from a late status read',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final entered = Completer<void>();
      final response = Completer<Map<String, dynamic>?>();
      stubSubscriptionResponse(() {
        entered.complete();
        return response.future;
      });
      final read = service.syncStatus();
      await entered.future;
      await service.quiesce();
      final now = DateTime.now().toUtc();
      response.complete(
        paidBillingRow(
          verifiedAt: now,
          expiresAt: now.add(const Duration(days: 30)),
        ),
      );
      await read;
      expect(await db.select(db.subscriptionCache).get(), isEmpty);
      expect(logs.join(), contains('errorCode=subscription_cache_retired'));
    },
  );

  group('writeStatus lifecycle', () {
    test('quiesce drains an in-flight write', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final response = Completer<FunctionResponse>();
      when(
        () => functions.invoke('sync-subscription', method: HttpMethod.post),
      ).thenAnswer((_) => response.future);

      final write = service.writeStatus(
        callerStatus(EntitlementVerification.unknown),
      );
      var quiesced = false;
      final quiesce = service.quiesce().then((_) => quiesced = true);
      await Future<void>.delayed(Duration.zero);

      expect(quiesced, isFalse);

      response.complete(const FunctionResponse(status: 204, data: null));
      await write;
      await quiesce;
      expect(quiesced, isTrue);
    });

    test('quiesce refuses new writeStatus work', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      var cacheMutations = 0;
      final quiescingService = SubscriptionSyncService(
        supabase,
        db,
        cacheWrite: (_) async => cacheMutations++,
      );
      addTearDown(quiescingService.dispose);
      stubWriteResponse(status: 204, data: null);

      await quiescingService.quiesce();
      await quiescingService.writeStatus(
        callerStatus(EntitlementVerification.store),
      );

      expect(cacheMutations, 0);
      verifyNever(
        () => functions.invoke('sync-subscription', method: HttpMethod.post),
      );
    });

    test('quiesce timeout is bounded and recorded as unknown', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final response = Completer<FunctionResponse>();
      when(
        () => functions.invoke('sync-subscription', method: HttpMethod.post),
      ).thenAnswer((_) => response.future);
      final boundedService = SubscriptionSyncService(
        supabase,
        db,
        writeDrainTimeout: const Duration(milliseconds: 10),
      );
      addTearDown(boundedService.dispose);
      final logger = AppLogger.instance;
      final logLines = <String>[];
      logger.installSessionSink(logLines.add);
      addTearDown(logger.clearSessionSink);
      final write = boundedService.writeStatus(
        callerStatus(EntitlementVerification.unknown),
      );
      addTearDown(() async {
        if (!response.isCompleted) {
          response.complete(const FunctionResponse(status: 204, data: null));
        }
        await write;
      });

      await boundedService.quiesce().timeout(const Duration(milliseconds: 250));

      expect(
        logLines,
        contains(
          allOf(
            contains(LogEvents.subscriptionWriteDrainTimedOut.id),
            contains('timedOut=true'),
          ),
        ),
      );
    });

    test('post-dispose status is visible and dispose is idempotent', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final response = Completer<FunctionResponse>();
      when(
        () => functions.invoke('sync-subscription', method: HttpMethod.post),
      ).thenAnswer((_) => response.future);
      final logger = AppLogger.instance;
      final logLines = <String>[];
      logger.installSessionSink(logLines.add);
      addTearDown(logger.clearSessionSink);
      final now = DateTime.now().toUtc();

      final write = service.writeStatus(
        callerStatus(EntitlementVerification.store),
      );
      service.dispose();
      service.dispose();
      response.complete(
        FunctionResponse(
          status: 200,
          data: <String, dynamic>{
            'subscription': paidBillingRow(
              verifiedAt: now,
              expiresAt: now.add(const Duration(days: 30)),
            ),
          },
        ),
      );

      await expectLater(write, completes);
      expect(
        logLines.where(
          (line) => line.contains(LogEvents.subscriptionServerRefreshFailed.id),
        ),
        isEmpty,
      );
      expect(
        logLines,
        contains(
          allOf(
            contains(LogEvents.subscriptionServerRefreshCancelled.id),
            contains('errorCode=subscription_cache_retired'),
          ),
        ),
      );
    });
  });

  group('writeStatus', () {
    test(
      'concurrent refresh burst shares one request and failure count',
      () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        final pending = Completer<FunctionResponse>();
        var requests = 0;
        when(
          () => functions.invoke('sync-subscription', method: HttpMethod.post),
        ).thenAnswer((_) {
          requests++;
          return pending.future;
        });
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final work = List.generate(
          11,
          (_) =>
              service.writeStatus(callerStatus(EntitlementVerification.store)),
        );
        pending.completeError(const FunctionException(status: 429));
        await Future.wait(work);
        expect(requests, 1, reason: 'eleven triggers must share one refresh');
        final failures = logs.where(
          (line) => line.contains('event=subscription.server_refresh.failed'),
        );
        expect(failures, hasLength(1));
        expect(failures.single, contains('triggerCount=11'));
        expect(failures.single, contains('errorCode=provider_rate_limited'));
        expect(failures.single, contains('backoffMs='));
      },
    );

    for (final throwing in [true, false]) {
      test('429 cooldown and recovery (throwing=$throwing)', () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        final anchor = DateTime.now().toUtc();
        var elapsed = Duration.zero;
        final clock = MonotonicEntitlementClock(
          wallNow: () => anchor,
          monotonicNow: () => elapsed,
        );
        final coolingService = SubscriptionSyncService(
          supabase,
          db,
          entitlementClock: clock,
        );
        final emitted = <SubscriptionStatus>[];
        final listener = coolingService.statusStream.listen(emitted.add);
        addTearDown(listener.cancel);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var requests = 0;
        when(
          () => functions.invoke('sync-subscription', method: HttpMethod.post),
        ).thenAnswer((_) async {
          requests++;
          if (requests == 1) {
            if (throwing) throw const FunctionException(status: 429);
            return const FunctionResponse(status: 429);
          }
          return FunctionResponse(
            status: 200,
            data: {
              'subscription': paidBillingRow(
                verifiedAt: anchor,
                expiresAt: anchor.add(const Duration(days: 30)),
              ),
            },
          );
        });
        final status = callerStatus(EntitlementVerification.store);
        await coolingService.writeStatus(status);
        elapsed = const Duration(seconds: 59);
        await Future.wait(
          List.generate(11, (_) => coolingService.writeStatus(status)),
        );
        expect(
          requests,
          1,
          reason: '429 must prevent requests inside the window',
        );
        expect(emitted, isEmpty);
        expect(
          logs.where(
            (line) => line.contains('event=subscription.server_refresh.failed'),
          ),
          hasLength(1),
        );
        elapsed = const Duration(seconds: 76);
        await coolingService.writeStatus(status);
        await Future<void>.delayed(Duration.zero);
        expect(requests, 2);
        expect(emitted.single.isPro, isTrue);
        expect(await db.select(db.subscriptionCache).get(), hasLength(1));
        expect(logs.join(), contains('suppressedCount=11'));
        // Success resets the rate-limit cooldown; ordinary refreshes still work.
        await coolingService.writeStatus(status);
        expect(requests, 3);
      });
    }

    test(
      'unconfirmed device Pro is never persisted as account authority',
      () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        stubWriteResponse(status: 204, data: null);
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);

        await service.writeStatus(
          callerStatus(
            EntitlementVerification.store,
          ).copyWith(deviceStoreOnly: true),
        );

        expect(await db.select(db.subscriptionCache).get(), isEmpty);
        expect(lines.join('\n'), contains('phase=device_store_only_skipped'));
      },
    );

    testWidgets(
      'server refresh deadline neither retries nor publishes a late success',
      (tester) async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        final pending = Completer<FunctionResponse>();
        when(
          () => functions.invoke('sync-subscription', method: HttpMethod.post),
        ).thenAnswer((_) => pending.future);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final work = service.writeStatus(
          callerStatus(EntitlementVerification.store),
        );
        await tester.pump(const Duration(seconds: 10));
        await work;
        final timeout = logs.singleWhere(
          (line) =>
              line.contains('event=subscription.server_refresh.timed_out'),
        );
        expect(timeout, contains('reason=deadline_exceeded'));
        expect(timeout, contains('errorCode=operation_timed_out'));
        pending.complete(const FunctionResponse(status: 204));
        await tester.pump();
        expect(
          logs.join(),
          isNot(contains('event=subscription.server_refresh.ok')),
        );
        expect(
          logs.join(),
          isNot(contains('event=subscription.server_refresh.failed')),
        );
        verify(
          () => functions.invoke('sync-subscription', method: HttpMethod.post),
        ).called(1);
      },
    );

    for (final entry in <(Object, String, String)>[
      (
        const FunctionException(status: 401, details: 'PRIVATE_REFRESH_CANARY'),
        'failed',
        'provider_authentication_failed',
      ),
      (
        const FunctionException(status: 503, details: 'PRIVATE_REFRESH_CANARY'),
        'failed',
        'provider_service_unavailable',
      ),
      (
        TimeoutException('PRIVATE_REFRESH_CANARY'),
        'timed_out',
        'operation_timed_out',
      ),
      (
        const SocketException(
          'Network is unreachable',
          osError: OSError('private', 101),
        ),
        'degraded',
        'network_unavailable',
      ),
      (
        Exception('PRIVATE_REFRESH_CANARY'),
        'failed',
        'subscription_server_refresh_failed',
      ),
    ]) {
      test(
        'server refresh ${entry.$3} has one truthful terminal outcome',
        () async {
          when(() => auth.currentUser).thenReturn(user('user-1'));
          when(
            () =>
                functions.invoke('sync-subscription', method: HttpMethod.post),
          ).thenThrow(entry.$1);
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          await service.writeStatus(
            callerStatus(EntitlementVerification.store),
          );
          final terminal = logs.where(
            (line) =>
                line.contains('event=subscription.server_refresh.') &&
                !line.contains('event=subscription.server_refresh.started'),
          );
          expect(terminal, hasLength(1));
          expect(
            terminal.single,
            contains('event=subscription.server_refresh.${entry.$2}'),
          );
          expect(terminal.single, contains('errorCode=${entry.$3}'));
          expect(terminal.single, contains('reason='));
          expect(terminal.single, contains('operationId='));
          expect(terminal.single, contains('elapsedMs='));
          expect(logs.join(), isNot(contains('PRIVATE_REFRESH_CANARY')));
          verify(
            () =>
                functions.invoke('sync-subscription', method: HttpMethod.post),
          ).called(1);
        },
      );
    }

    test(
      'nonthrowing HTTP rejection keeps the server status category',
      () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        when(
          () => functions.invoke('sync-subscription', method: HttpMethod.post),
        ).thenAnswer((_) async => const FunctionResponse(status: 403));
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await service.writeStatus(callerStatus(EntitlementVerification.store));
        final failure = logs.singleWhere(
          (line) => line.contains('event=subscription.server_refresh.failed'),
        );
        expect(failure, contains('errorCode=provider_authentication_failed'));
        expect(failure, contains('reason=http_auth_rejected'));
      },
    );

    test('200 and 204 null bodies are acknowledgement-only', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final emitted = <SubscriptionStatus>[];
      final subscription = service.statusStream.listen(emitted.add);
      addTearDown(subscription.cancel);

      for (final responseStatus in [200, 204]) {
        stubWriteResponse(status: responseStatus, data: null);
        await service.writeStatus(
          callerStatus(EntitlementVerification.unknown),
        );
      }
      await Future<void>.delayed(Duration.zero);

      expect(emitted, isEmpty);
      expect(await db.select(db.subscriptionCache).get(), isEmpty);
    });

    test(
      'empty envelope and null subscription are acknowledgement-only',
      () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        final emitted = <SubscriptionStatus>[];
        final subscription = service.statusStream.listen(emitted.add);
        addTearDown(subscription.cancel);

        for (final data in <Object?>[
          <String, dynamic>{},
          <String, dynamic>{'subscription': null},
        ]) {
          stubWriteResponse(status: 200, data: data);
          await service.writeStatus(
            callerStatus(EntitlementVerification.unknown),
          );
        }
        await Future<void>.delayed(Duration.zero);

        expect(emitted, isEmpty);
        expect(await db.select(db.subscriptionCache).get(), isEmpty);
      },
    );

    test(
      'non-map envelope is malformed and diagnostic omits response content',
      () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        final logger = AppLogger.instance;
        final logLines = <String>[];
        logger.installSessionSink(logLines.add);
        addTearDown(logger.clearSessionSink);
        stubWriteResponse(
          status: 200,
          data: 'private-response-content-must-not-appear',
        );

        final emitted = await writeAndCollect(
          service,
          callerStatus(EntitlementVerification.store),
        );

        expect(emitted, isEmpty);
        expect(await db.select(db.subscriptionCache).get(), isEmpty);
        expect(
          logLines.where(
            (line) =>
                line.contains(LogEvents.subscriptionSyncResponseDegraded.id),
          ),
          contains(
            allOf(contains('shape=envelope'), contains('state=wrong_type')),
          ),
        );
        expect(
          logLines.where(
            (line) => line.contains('private-response-content-must-not-appear'),
          ),
          isEmpty,
        );
      },
    );

    test('wrong-typed subscription payload is malformed', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final emitted = <SubscriptionStatus>[];
      final subscription = service.statusStream.listen(emitted.add);
      addTearDown(subscription.cancel);

      for (final payload in <Object>[false, 'subscription', <Object>[]]) {
        stubWriteResponse(
          status: 200,
          data: <String, dynamic>{'subscription': payload},
        );
        await service.writeStatus(callerStatus(EntitlementVerification.store));
      }
      await Future<void>.delayed(Duration.zero);

      expect(emitted, isEmpty);
      expect(await db.select(db.subscriptionCache).get(), isEmpty);
    });

    test('owner-mismatched payload is malformed', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final row = freeBillingRow(DateTime.now().toUtc());
      row['user_id'] = 'user-2';
      stubWriteResponse(
        status: 200,
        data: <String, dynamic>{'subscription': row},
      );

      final emitted = await writeAndCollect(
        service,
        callerStatus(EntitlementVerification.store),
      );

      expect(emitted, isEmpty);
      expect(await db.select(db.subscriptionCache).get(), isEmpty);
    });

    test('owner-matching payload requires every core field', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final emitted = <SubscriptionStatus>[];
      final subscription = service.statusStream.listen(emitted.add);
      addTearDown(subscription.cancel);

      for (final missingField in ['is_pro', 'plan_id', 'status']) {
        final row = freeBillingRow(DateTime.now().toUtc())
          ..remove(missingField);
        stubWriteResponse(
          status: 200,
          data: <String, dynamic>{'subscription': row},
        );
        await service.writeStatus(callerStatus(EntitlementVerification.store));
      }
      await Future<void>.delayed(Duration.zero);

      expect(emitted, isEmpty);
      expect(await db.select(db.subscriptionCache).get(), isEmpty);
    });

    test('wrong field types and malformed timestamps are rejected', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final now = DateTime.now().toUtc();
      final malformedRows = [
        freeBillingRow(now)..['is_pro'] = 'false',
        freeBillingRow(now)..['plan_id'] = 1,
        freeBillingRow(now)..['status'] = false,
        freeBillingRow(now)..['status'] = 'unexpected',
        freeBillingRow(now)..['subscription_expires_at'] = 'not-a-timestamp',
        freeBillingRow(now)..['subscription_started_at'] = 123,
        freeBillingRow(now)..['billing_verified_at'] = 'not-a-timestamp',
        freeBillingRow(now)..['revenuecat_observed_at_ms'] = '123',
      ];
      final emitted = <SubscriptionStatus>[];
      final subscription = service.statusStream.listen(emitted.add);
      addTearDown(subscription.cancel);

      for (final row in malformedRows) {
        stubWriteResponse(
          status: 200,
          data: <String, dynamic>{'subscription': row},
        );
        await service.writeStatus(callerStatus(EntitlementVerification.store));
      }
      await Future<void>.delayed(Duration.zero);

      expect(emitted, isEmpty);
      expect(await db.select(db.subscriptionCache).get(), isEmpty);
    });

    group('server_now_ms', () {
      late DateTime realNow;
      late DateTime farFloor;
      late SharedPreferences preferences;
      late MonotonicEntitlementClock clock;
      late SubscriptionSyncService clockService;

      setUp(() async {
        realNow = DateTime.now().toUtc();
        farFloor = DateTime.fromMillisecondsSinceEpoch(
          realNow.add(const Duration(days: 365)).millisecondsSinceEpoch,
          isUtc: true,
        );
        SharedPreferences.setMockInitialValues({
          MonotonicEntitlementClock.trustedHighWaterPreferencesKey:
              farFloor.millisecondsSinceEpoch,
        });
        preferences = await SharedPreferences.getInstance();
        clock = MonotonicEntitlementClock(
          wallNow: () => DateTime.now().toUtc(),
          preferences: preferences,
        );
        clockService = SubscriptionSyncService(
          supabase,
          db,
          entitlementClock: clock,
        );
        when(() => auth.currentUser).thenReturn(user('user-1'));
      });

      // Monotonic time elapsed during the test may advance the floor a
      // little; it must never fall below the seeded value.
      void expectFloorKept() {
        final now = clock.now();
        expect(now.isBefore(farFloor), isFalse);
        expect(now.difference(farFloor), lessThan(const Duration(seconds: 30)));
        expect(
          preferences.getInt(
            MonotonicEntitlementClock.trustedHighWaterPreferencesKey,
          ),
          greaterThanOrEqualTo(farFloor.millisecondsSinceEpoch),
        );
      }

      test('a verified response lowers a far-future clock floor', () async {
        stubWriteResponse(
          status: 200,
          data: <String, dynamic>{
            'subscription': freeBillingRow(realNow),
            'server_now_ms': realNow.millisecondsSinceEpoch,
          },
        );

        final emitted = await writeAndCollect(
          clockService,
          callerStatus(EntitlementVerification.store),
        );

        expect(emitted, hasLength(1));
        expect(
          clock.now().difference(realNow).abs(),
          lessThan(const Duration(seconds: 30)),
        );
        await Future<void>.delayed(Duration.zero);
        expect(
          preferences.getInt(
            MonotonicEntitlementClock.trustedHighWaterPreferencesKey,
          ),
          lessThan(
            realNow.add(const Duration(seconds: 30)).millisecondsSinceEpoch,
          ),
        );
      });

      test('a response without the field keeps the floor', () async {
        stubWriteResponse(
          status: 200,
          data: <String, dynamic>{'subscription': freeBillingRow(realNow)},
        );

        final emitted = await writeAndCollect(
          clockService,
          callerStatus(EntitlementVerification.store),
        );

        expect(emitted, hasLength(1));
        expectFloorKept();
      });

      test('a malformed value is rejected and keeps the floor', () async {
        final emitted = <SubscriptionStatus>[];
        final subscription = clockService.statusStream.listen(emitted.add);
        addTearDown(subscription.cancel);

        for (final malformed in <Object>['123', 0, -1]) {
          stubWriteResponse(
            status: 200,
            data: <String, dynamic>{
              'subscription': freeBillingRow(realNow),
              'server_now_ms': malformed,
            },
          );
          await clockService.writeStatus(
            callerStatus(EntitlementVerification.store),
          );
        }
        await Future<void>.delayed(Duration.zero);

        expect(emitted, isEmpty);
        expect(await db.select(db.subscriptionCache).get(), isEmpty);
        expectFloorKept();
      });
    });

    test(
      'malformed response preserves cache then valid response recovers once',
      () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        await insertCacheRow(userId: 'user-1', isPro: true);
        var invocation = 0;
        final now = DateTime.now().toUtc();
        when(
          () => functions.invoke('sync-subscription', method: HttpMethod.post),
        ).thenAnswer((_) async {
          invocation++;
          return FunctionResponse(
            status: 200,
            data: invocation == 1
                ? <String, dynamic>{
                    'subscription': <String, dynamic>{'user_id': 'user-1'},
                  }
                : <String, dynamic>{'subscription': freeBillingRow(now)},
          );
        });
        final emitted = <SubscriptionStatus>[];
        final subscription = service.statusStream.listen(emitted.add);
        addTearDown(subscription.cancel);

        await service.writeStatus(callerStatus(EntitlementVerification.store));
        await Future<void>.delayed(Duration.zero);
        expect(await db.select(db.subscriptionCache).get(), hasLength(1));
        expect(emitted, isEmpty);

        await service.writeStatus(callerStatus(EntitlementVerification.store));
        await Future<void>.delayed(Duration.zero);

        expect(await db.select(db.subscriptionCache).get(), isEmpty);
        expect(emitted, hasLength(1));
        expect(
          emitted.single.verification,
          EntitlementVerification.serverBilling,
        );
        expect(emitted.single.effectivelyProAt(now), isFalse);
      },
    );

    test('trusted cache survives missing and malformed responses', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final expiry = DateTime.now().toUtc().add(const Duration(days: 3));
      await insertCacheRow(
        userId: 'user-1',
        isPro: true,
        trialExpiresAt: expiry,
      );
      final initialExpiry =
          (await db.select(db.subscriptionCache).getSingle()).trialExpiresAt;

      stubWriteResponse(status: 200, data: null);
      expect(
        await writeAndCollect(
          service,
          callerStatus(EntitlementVerification.unknown),
        ),
        isEmpty,
      );
      var rows = await db.select(db.subscriptionCache).get();
      expect(rows, hasLength(1));
      expect(rows.single.trialExpiresAt, initialExpiry);

      stubWriteResponse(
        status: 200,
        data: <String, dynamic>{
          'subscription': <String, dynamic>{'user_id': 'user-1'},
        },
      );
      expect(
        await writeAndCollect(
          service,
          callerStatus(EntitlementVerification.store),
        ),
        isEmpty,
      );
      rows = await db.select(db.subscriptionCache).get();
      expect(rows, hasLength(1));
      expect(rows.single.trialExpiresAt, initialExpiry);
    });

    test(
      'acknowledgement caches only trusted caller provenance without promotion',
      () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        final cachedInputs = <SubscriptionStatus>[];
        final capturingService = SubscriptionSyncService(
          supabase,
          db,
          cacheWrite: (status) async => cachedInputs.add(status),
        );
        addTearDown(capturingService.dispose);
        final emitted = <SubscriptionStatus>[];
        final subscription = capturingService.statusStream.listen(emitted.add);
        addTearDown(subscription.cancel);

        for (final verification in [
          EntitlementVerification.store,
          EntitlementVerification.reconciled,
          EntitlementVerification.server,
          EntitlementVerification.unknown,
        ]) {
          stubWriteResponse(status: 204, data: null);
          await capturingService.writeStatus(callerStatus(verification));
        }
        await Future<void>.delayed(Duration.zero);

        expect(cachedInputs.map((status) => status.verification), [
          EntitlementVerification.store,
          EntitlementVerification.reconciled,
        ]);
        expect(emitted, isEmpty);
      },
    );

    test(
      'acknowledged refresh cannot report success after cache failure',
      () async {
        when(() => auth.currentUser).thenReturn(user('user-1'));
        stubWriteResponse(status: 204, data: null);
        final failingService = SubscriptionSyncService(
          supabase,
          db,
          cacheRetryDelay: Duration.zero,
          cacheWrite: (_) async => throw StateError('PRIVATE_CACHE_CANARY'),
        );
        addTearDown(failingService.dispose);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await failingService.writeStatus(
          callerStatus(EntitlementVerification.store),
        );
        final terminal = logs.where(
          (line) =>
              line.contains('event=subscription.server_refresh.') &&
              !line.contains('event=subscription.server_refresh.started'),
        );
        expect(terminal, hasLength(1));
        expect(
          terminal.single,
          contains('event=subscription.server_refresh.failed'),
        );
        expect(terminal.single, contains('reason=cache_inconsistent'));
        expect(
          terminal.single,
          contains('errorCode=subscription_cache_inconsistent'),
        );
      },
    );

    test('authoritative server denial replaces stale caller cache', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final now = DateTime.now().toUtc();
      when(
        () => functions.invoke('sync-subscription', method: HttpMethod.post),
      ).thenAnswer(
        (_) async => FunctionResponse(
          status: 200,
          data: {
            'subscription': {
              'user_id': 'user-1',
              'is_pro': false,
              'plan_id': 'free',
              'status': 'none',
              'billing_source': 'revenuecat',
              'billing_verified_at': now.toIso8601String(),
              'revenuecat_environment': 'production',
              'revenuecat_observed_at_ms': now.millisecondsSinceEpoch,
            },
          },
        ),
      );
      final emitted = service.statusStream.first;

      await service.writeStatus(
        SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
          expiresAt: now.add(const Duration(days: 30)),
          verification: EntitlementVerification.store,
        ),
      );

      expect(await db.select(db.subscriptionCache).get(), isEmpty);
      final status = await emitted;
      expect(status.effectivelyProAt(now), isFalse);
      expect(status.verification, EntitlementVerification.serverBilling);
    });
  });

  group('realtime subscription changes', () {
    test('matching DELETE clears cache and emits verified free', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      await insertCacheRow(userId: 'user-1', isPro: true);
      final emitted = service.statusStream.first;

      await service.handleRealtimeUpdateForTesting(
        realtimePayload(
          event: PostgresChangeEvent.delete,
          oldRecord: const {'user_id': 'user-1'},
        ),
      );

      expect(await db.select(db.subscriptionCache).get(), isEmpty);
      final status = await emitted;
      expect(status.userId, 'user-1');
      expect(status.effectivelyPro, isFalse);
      expect(status.verification, EntitlementVerification.serverBilling);
    });

    test('stale-account DELETE cannot clear the partition cache', () async {
      when(() => auth.currentUser).thenReturn(user('user-2'));
      await insertCacheRow(userId: 'user-1', isPro: true);

      await service.handleRealtimeUpdateForTesting(
        realtimePayload(
          event: PostgresChangeEvent.delete,
          oldRecord: const {'user_id': 'user-1'},
        ),
      );

      final rows = await db.select(db.subscriptionCache).get();
      expect(rows, hasLength(1));
      expect(rows.single.userId, 'user-1');
    });

    test('DELETE for another row cannot clear active account cache', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      await insertCacheRow(userId: 'user-1', isPro: true);

      await service.handleRealtimeUpdateForTesting(
        realtimePayload(
          event: PostgresChangeEvent.delete,
          oldRecord: const {'user_id': 'user-2'},
        ),
      );

      final rows = await db.select(db.subscriptionCache).get();
      expect(rows, hasLength(1));
      expect(rows.single.userId, 'user-1');
    });

    test('realtime cache decision uses the injected trusted clock', () async {
      when(() => auth.currentUser).thenReturn(user('user-1'));
      final deviceNow = DateTime.now().toUtc();
      final expiresAt = deviceNow.add(const Duration(days: 30));
      var wall = expiresAt.add(const Duration(days: 10));
      final clock = MonotonicEntitlementClock(
        wallNow: () => wall,
        monotonicNow: () => Duration.zero,
      );
      clock.now();
      wall = deviceNow;
      final clockedService = SubscriptionSyncService(
        supabase,
        db,
        entitlementClock: clock,
      );
      addTearDown(clockedService.dispose);
      await insertCacheRow(userId: 'user-1', isPro: true);

      await clockedService.handleRealtimeUpdateForTesting(
        realtimePayload(
          event: PostgresChangeEvent.update,
          newRecord: paidBillingRow(
            verifiedAt: deviceNow,
            expiresAt: expiresAt,
          ),
        ),
      );

      expect(await db.select(db.subscriptionCache).get(), isEmpty);
    });
  });
}
