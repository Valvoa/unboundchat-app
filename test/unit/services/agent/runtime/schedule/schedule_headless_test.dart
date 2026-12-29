// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/domain/conversation_commands.dart';
import 'package:unboundchat/features/ssh/data/ssh_authority_service.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_diagnostics.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_engine.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_headless.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_headless_context.dart';
import 'package:unboundchat/services/agent/runtime/schedule/schedule_provider.dart';
import 'package:unboundchat/services/analytics/analytics_providers.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

class _ForbiddenSessionStore implements SupabaseAuthSecretStore {
  _ForbiddenSessionStore(this.persistedSession);
  final String? persistedSession;
  int accesses = 0;
  Never _forbidden() {
    accesses++;
    fail('Headless attempted session storage access');
  }

  @override
  Future<String?> read(String key) async => _forbidden();
  @override
  Future<void> write(String key, String value) async => _forbidden();
  @override
  Future<void> delete(String key) async => _forbidden();
}

class _ForbiddenAuthClient extends Fake implements SupabaseClient {
  int authAccesses = 0;
  @override
  GoTrueClient get auth {
    authAccesses++;
    fail('Headless attempted refresh, sign-in or sign-out through auth');
  }
}

class _Identity implements LocalDataIdentityPersistence {
  _Identity(this.identity);
  final LocalDataIdentity identity;
  int reads = 0;
  @override
  Future<LocalDataIdentity> read() async {
    reads++;
    return identity;
  }

  @override
  Future<void> write(LocalDataIdentity identity) async =>
      fail('Headless attempted account/partition change');
}

class _Engine extends Fake implements ScheduleEngine {
  int scans = 0;
  ScheduleRunTrigger? trigger;
  Object? failure;
  Future<void> Function()? scan;
  @override
  Future<void> runDue({required ScheduleRunTrigger trigger}) async {
    this.trigger = trigger;
    scans++;
    if (failure case final error?) throw error;
    await scan?.call();
  }

  @override
  Future<void> stop() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  for (final trigger in [
    ScheduleRunTrigger.androidWorker,
    ScheduleRunTrigger.iosBackgroundTask,
  ]) {
    for (final session in ['guest', 'expired', 'valid']) {
      test(
        'local-only $trigger preserves identity; session=$session',
        () async {
          final signedIn = session != 'guest';
          final identity = signedIn
              ? LocalDataIdentity.authenticated('fixture-account')
              : const LocalDataIdentity.guest();
          final persistence = _Identity(identity);
          final db = AppDatabase.forTesting(
            NativeDatabase.memory(),
            localDataIdentity: identity,
          );
          final persistedSession = !signedIn
              ? null
              : jsonEncode({
                  'access_token': 'fixture-access-token',
                  'refresh_token': 'fixture-refresh-token',
                  'expires_at':
                      DateTime.now()
                          .add(Duration(days: session == 'expired' ? -1 : 1))
                          .millisecondsSinceEpoch ~/
                      1000,
                  'user': {'id': identity.userId},
                });
          final secrets = _ForbiddenSessionStore(persistedSession);
          var bootstraps = 0;
          final client = _ForbiddenAuthClient();
          final analytics = AnalyticsService(
            emitRemotely: false,
            authStorageFactory: () => SecureSupabaseAuthStorage(
              legacySessionKey: 'fixture-legacy-session',
              secretStore: secrets,
            ),
            secureAuthBootstrap:
                ({required storage, required onAuthReady}) async {
                  bootstraps++;
                  onAuthReady(client, storage);
                  return client;
                },
          );
          final engine = _Engine();
          var graphs = 0;
          late ProviderContainer container;
          container = createAgentScheduleHeadlessContainer(
            overrides: [
              localDataIdentityPersistenceProvider.overrideWithValue(
                persistence,
              ),
              databaseProvider.overrideWithValue(db),
              analyticsServiceProvider.overrideWithValue(analytics),
              runtimeScheduleGraphProvider.overrideWith((ref) async {
                graphs++;
                expect(ref.read(localDataIdentityProvider), identity);
                expect(ref.read(databaseProvider).localDataIdentity, identity);
                return engine;
              }),
            ],
          );
          addTearDown(() async {
            container.dispose();
            await db.close();
          });
          engine.scan = () async {
            expect(container.read(subscriptionStatusProvider).hasValue, true);
            final repository = container.read(conversationRepositoryProvider);
            final chat = await repository.createConversation(title: 'Fixture');
            await repository.updateTitle(chat.id, 'Scheduled local edit');
            await repository.markAsRead(chat.id);
            await (repository as LocalFirstReadMarker).markReadLocalFirst(
              chat.id,
            );
            final message = await container
                .read(messageRepositoryProvider)
                .createMessage(
                  conversationId: chat.id,
                  content: 'Synthetic scheduled reply',
                  role: MessageRole.assistant,
                );
            expect(message, isNotNull);
            expect(
              (await repository.getConversation(chat.id))!.pendingSync,
              true,
            );
            final queued = await db.select(db.syncQueue).get();
            expect(
              queued.map((row) => row.entityType),
              contains('conversation'),
            );
            expect(queued.map((row) => row.entityType), contains('message'));
            final status = await container.read(
              subscriptionStatusProvider.future,
            );
            expect(status.userId, identity.userId);
            expect(status.verification, EntitlementVerification.unknown);
            expect(container.read(currentUserProvider), isNull);
            expect(container.read(supabaseReadyProvider), false);
            expect(container.exists(syncAuthProvider), false);
            expect(container.exists(syncServiceProvider), false);
            expect(
              () => container.read(sshAuthorityServiceProvider),
              throwsA(
                predicate<Object>((error) {
                  return scheduleUnderlyingError(error)
                      is SshAuthorizationUnavailable;
                }),
              ),
            );
          };
          await runAgentScheduleHeadless(container, trigger: trigger);
          expect(bootstraps, 0);
          expect(client.authAccesses, 0);
          expect(container.exists(supabaseClientProvider), false);
          expect(secrets.accesses, 0);
          expect(secrets.persistedSession, persistedSession);
          expect(persistence.reads, 1);
          expect(container.read(localDataIdentityProvider), identity);
          expect(container.exists(localDataPartitionControllerProvider), false);
          expect(graphs, 1);
          expect(engine.scans, 1);
          expect(engine.trigger, trigger);
        },
      );
    }
  }

  for (final expired in [false, true]) {
    test(
      'headless uses only its own cached subscription; expired=$expired',
      () async {
        final identity = LocalDataIdentity.authenticated('fixture-owner');
        final db = AppDatabase.forTesting(
          NativeDatabase.memory(),
          localDataIdentity: identity,
        );
        final container = createAgentScheduleHeadlessContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            localDataIdentityPersistenceProvider.overrideWithValue(
              _Identity(identity),
            ),
            runtimeScheduleGraphProvider.overrideWith((ref) async => _Engine()),
          ],
        );
        addTearDown(() async {
          container.dispose();
          await db.close();
        });
        final now = DateTime.now();
        await db
            .into(db.subscriptionCache)
            .insert(
              SubscriptionCacheCompanion.insert(
                userId: identity.userId!,
                isPro: const Value(true),
                planId: const Value('promo'),
                status: SubscriptionPlanStatus.active,
                expiresAt: Value(now.add(Duration(days: expired ? -10 : 10))),
                cachedAt: Value(now.subtract(const Duration(days: 30))),
              ),
            );
        await db
            .into(db.subscriptionCache)
            .insert(
              SubscriptionCacheCompanion.insert(
                userId: 'other-account',
                isPro: const Value(true),
                status: SubscriptionPlanStatus.active,
              ),
            );
        await runAgentScheduleHeadless(
          container,
          trigger: ScheduleRunTrigger.androidWorker,
        );
        final statusSubscription = container.listen(
          subscriptionStatusProvider,
          (_, _) {},
        );
        addTearDown(statusSubscription.close);
        final status = await container.read(subscriptionStatusProvider.future);
        expect(status.userId, identity.userId);
        expect(status.verification, EntitlementVerification.cached);
        expect(status.effectivelyProAt(now), !expired);
        expect(container.exists(syncAuthProvider), false);
        expect(container.exists(supabaseClientProvider), false);
        expect(container.exists(subscriptionSyncServiceProvider), false);
        expect(container.exists(revenueCatServiceProvider), false);
      },
    );
  }

  test('refused scan keeps its stage and next wake can retry', () async {
    final engine = _Engine()..failure = const LocalDataWorkAdmissionException();
    final container = createAgentScheduleHeadlessContainer(
      overrides: [
        runtimeScheduleGraphProvider.overrideWith((ref) async => engine),
      ],
    );
    addTearDown(container.dispose);
    await expectLater(
      runAgentScheduleHeadless(
        container,
        trigger: ScheduleRunTrigger.androidWorker,
      ),
      throwsA(
        isA<ScheduleOperationFailure>()
            .having((e) => e.phase, 'phase', 'headless_scan')
            .having(
              (e) => scheduleUnderlyingError(e),
              'cause',
              isA<LocalDataWorkAdmissionException>(),
            ),
      ),
    );
    engine.failure = null;
    await runAgentScheduleHeadless(
      container,
      trigger: ScheduleRunTrigger.androidWorker,
    );
    expect(engine.scans, 2);
  });
}
