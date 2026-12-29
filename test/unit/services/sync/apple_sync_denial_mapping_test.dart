// SPDX-License-Identifier: MIT
/// Write-denial mapping on builds that sell no subscription.
///
/// A server RLS/42501 denial naming `can_user_sync` normally means "buy a
/// subscription". On a build where [AppConfig.kSubscriptionsEnabled] is false
/// — Apple pure-BYOK today — that copy is a dead end and an App Store 3.1.1
/// risk, so the denial must surface as the neutral
/// [SyncBlockReason.serverWriteDenied] instead.
///
/// The switch is deliberately `kSubscriptionsEnabled` and not the platform:
/// should Apple subscriptions ever ship, flipping it restores the Android
/// behaviour on Apple with no change to the sync layer. Both directions are
/// pinned here.
library;

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_pipeline/push_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart'
    show
        SyncBlockReason,
        SyncStatusReason,
        pausesSyncForSubscription,
        resolveWriteDenialBlockReason,
        writeDenialStatusReason;

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/test_database.dart';

/// The shape PostgREST returns when `can_user_sync` refuses the write.
PostgrestException _canUserSyncDenial() => const PostgrestException(
  message: 'permission denied: can_user_sync returned false',
  code: '42501',
);

/// A policy denial that never names the entitlement function.
PostgrestException _plainRlsDenial() => const PostgrestException(
  message: 'new row violates row-level security policy',
  code: '42501',
);

void main() {
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  const userId = 'apple-denial-user';

  late AppDatabase db;
  late FakeSyncServer server;
  late FakeSupabaseAdapter adapter;
  late MockSyncAuthService auth;
  late MockSyncEncryptionService encryption;
  late SyncQueueManager queueManager;
  late SyncStateMachine state;

  PushPipeline buildPipeline() => PushPipeline(
    db: db,
    encryption: encryption,
    auth: auth,
    queueManager: queueManager,
    supabase: adapter,
    state: state,
  );

  /// Queues one row and fails its upsert with [denial], returning the block
  /// reason the pipeline reports.
  Future<String?> pushDenialReason(PostgrestException denial) async {
    final costEventId = await db
        .into(db.costEvents)
        .insert(
          CostEventsCompanion.insert(
            apiKeyHash: 'key-hash',
            modelId: 'test/model',
            cost: 0.01,
            generationId: const Value('generation-1'),
          ),
        );
    await queueManager.enqueueCostEvent(costEventId: costEventId);
    adapter.afterUpsert = (table) {
      if (table == 'sync_cost_events') throw denial;
    };
    final result = await buildPipeline().drain();
    expect(result.success, isFalse);
    return result.error;
  }

  setUp(() {
    db = createTestDatabase();
    server = FakeSyncServer.entitled();
    adapter = FakeSupabaseAdapter(
      server.newClient(userId: userId),
      userEmail: '$userId@test.com',
    );
    auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn(userId);
    encryption = MockSyncEncryptionService();
    queueManager = SyncQueueManager(db);
    state = SyncStateMachine(SentryService(analytics: AnalyticsService()));
  });

  tearDown(() async {
    AppConfig.debugApplePureByokOverride = null;
    AppConfig.debugSubscriptionsEnabledOverride = null;
    state.dispose();
    await (adapter.auth as dynamic).dispose();
    await db.close();
  });

  group('push pipeline classification of a 42501 denial', () {
    test(
      'Apple pure BYOK: can_user_sync denial is not a subscription block',
      () async {
        AppConfig.debugApplePureByokOverride = true;

        expect(
          await pushDenialReason(_canUserSyncDenial()),
          SyncBlockReason.serverWriteDenied,
        );
      },
    );

    test(
      'non-Apple: can_user_sync denial still asks for a subscription',
      () async {
        AppConfig.debugApplePureByokOverride = false;

        expect(
          await pushDenialReason(_canUserSyncDenial()),
          SyncBlockReason.subscriptionRequired,
        );
      },
    );

    test(
      'Apple with subscriptions enabled behaves exactly like Android',
      () async {
        AppConfig.debugApplePureByokOverride = true;
        AppConfig.debugSubscriptionsEnabledOverride = true;

        expect(
          await pushDenialReason(_canUserSyncDenial()),
          SyncBlockReason.subscriptionRequired,
        );
      },
    );

    test('a plain RLS denial is server-write-denied on every build', () async {
      AppConfig.debugApplePureByokOverride = false;

      expect(
        await pushDenialReason(_plainRlsDenial()),
        SyncBlockReason.serverWriteDenied,
      );
    });
  });

  group('resolveWriteDenialBlockReason', () {
    test('remaps only when nothing is for sale', () {
      AppConfig.debugSubscriptionsEnabledOverride = false;
      expect(
        resolveWriteDenialBlockReason(
          SyncBlockReason.subscriptionRequired,
          source: 'test',
        ),
        SyncBlockReason.serverWriteDenied,
      );

      AppConfig.debugSubscriptionsEnabledOverride = true;
      expect(
        resolveWriteDenialBlockReason(
          SyncBlockReason.subscriptionRequired,
          source: 'test',
        ),
        SyncBlockReason.subscriptionRequired,
      );
    });

    test('never rewrites a reason that is not a subscription block', () {
      AppConfig.debugSubscriptionsEnabledOverride = false;

      for (final reason in [
        SyncBlockReason.serverWriteDenied,
        SyncBlockReason.entitlementUnverified,
        SyncBlockReason.writesPaused,
        SyncBlockReason.changeHorizonUnavailable,
      ]) {
        expect(resolveWriteDenialBlockReason(reason, source: 'test'), reason);
      }
    });
  });

  group('downstream projections', () {
    test('writeDenialStatusReason projects the resolved block reason', () {
      expect(
        writeDenialStatusReason(SyncBlockReason.subscriptionRequired),
        SyncStatusReason.subscriptionRequired,
      );
      expect(
        writeDenialStatusReason(SyncBlockReason.serverWriteDenied),
        SyncStatusReason.serverWriteDenied,
      );
      expect(writeDenialStatusReason(null), SyncStatusReason.serverWriteDenied);
    });

    test('the scheduler never pauses for a subscription it cannot sell', () {
      AppConfig.debugSubscriptionsEnabledOverride = false;
      expect(
        pausesSyncForSubscription(SyncStatusReason.subscriptionRequired),
        isFalse,
      );

      AppConfig.debugSubscriptionsEnabledOverride = true;
      expect(
        pausesSyncForSubscription(SyncStatusReason.subscriptionRequired),
        isTrue,
      );
      expect(
        pausesSyncForSubscription(SyncStatusReason.serverWriteDenied),
        isFalse,
      );
      expect(pausesSyncForSubscription(null), isFalse);
    });
  });

  group('encryption-identity error code', () {
    test('the neutral code is not mapped to subscription copy', () {
      // sync_settings_screen switches on the subscription code and falls
      // through to the generic sync error for anything else, so a distinct
      // constant is what keeps the paywall string unreachable.
      expect(
        SyncAuthService.syncServerWriteDeniedErrorCode,
        isNot(SyncAuthService.syncRequiresSubscriptionErrorCode),
      );
    });
  });
}
