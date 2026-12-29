// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/attachment_sync_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

class _Encryption extends SyncEncryptionService {
  @override
  SyncEncryptionState build() => const SyncEncryptionState();

  void publish({required bool ready}) {
    state = SyncEncryptionState(key: ready ? SecretKey(Uint8List(32)) : null);
  }
}

class _Attachment extends Mock implements AttachmentSyncService {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase db;
  late ProviderContainer container;
  late _Encryption encryption;
  late Completer<http.Response> remoteRead;
  late Completer<void> readStarted;
  late List<String> logs;
  late ProviderContainer Function({AttachmentSyncService? attachment})
  createContainer;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    remoteRead = Completer<http.Response>();
    readStarted = Completer<void>();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'fixture',
      authOptions: const FlutterAuthClientOptions(
        autoRefreshToken: false,
        detectSessionInUri: false,
      ),
      httpClient: MockClient((request) async {
        if (request.url.path.endsWith('/sync_conversations')) {
          if (!readStarted.isCompleted) readStarted.complete();
          return remoteRead.future;
        }
        return http.Response('{}', 200);
      }),
    );
    db = createTestDatabase();
    final auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn('owner-user');
    when(() => auth.isAuthenticated).thenReturn(true);
    when(() => auth.authStateStream).thenAnswer((_) => const Stream.empty());
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    encryption = _Encryption();
    createContainer = ({AttachmentSyncService? attachment}) =>
        ProviderContainer(
          overrides: [
            if (attachment != null)
              attachmentSyncServiceProvider.overrideWithValue(attachment),
            databaseProvider.overrideWithValue(db),
            syncEncryptionProvider.overrideWith(() => encryption),
            syncAuthProvider.overrideWithValue(auth),
            syncIdentityGuardProvider.overrideWithValue(
              SyncIdentityGuard(
                identity: LocalDataIdentity.authenticated('owner-user'),
                currentSupabaseUserId: () => 'owner-user',
              ),
            ),
            batteryServiceProvider.overrideWithValue(BatteryService()),
            syncHealthMonitorProvider.overrideWithValue(SyncHealthMonitor()),
            sentryServiceProvider.overrideWithValue(
              SentryService(analytics: AnalyticsService()),
            ),
            tasksRepositoryProvider.overrideWithValue(DriftTasksRepository(db)),
            hasPendingSyncEncryptionIdentityProvider.overrideWith(
              (_) async => false,
            ),
          ],
        );
    container = createContainer();
  });
  tearDown(() async {
    container.dispose();
    await Future<void>.delayed(Duration.zero);
    AppLogger.instance.clearSessionSink();
    await db.close();
    await Supabase.instance.dispose();
    BackendBuildProfile.debugSelectedOverride = null;
  });

  test(
    '5u6us encryption publications preserve engine and attachment owner, readiness stays live',
    () async {
      final first = container.read(syncServiceProvider);
      final attachments = container.read(attachmentSyncServiceProvider);
      final readiness = container.listen(
        isSyncEncryptionReadyProvider,
        (_, _) {},
      );
      addTearDown(readiness.close);
      expect(container.read(isSyncEncryptionReadyProvider), isFalse);
      encryption.publish(ready: true);
      expect(container.read(isSyncEncryptionReadyProvider), isTrue);
      expect(container.read(syncServiceProvider), same(first));
      expect(container.read(attachmentSyncServiceProvider), same(attachments));
      encryption.publish(ready: true);
      expect(container.read(syncServiceProvider), same(first));
      encryption.publish(ready: false);
      expect(container.read(isSyncEncryptionReadyProvider), isFalse);
      expect(container.read(syncServiceProvider), same(first));
    },
  );

  test(
    '5u6us obsolete owner blocks work immediately and joins admitted work before closing streams',
    () async {
      container.read(syncEncryptionProvider);
      encryption.publish(ready: true);
      final row = await insertTestConversation(db, syncId: 'retiring-read');
      final service = container.read(syncServiceProvider);
      final streamClosed = Completer<void>();
      final listener = service.statusStream.listen(
        (_) {},
        onDone: streamClosed.complete,
      );
      addTearDown(listener.cancel);
      final active = service.syncLastReadAt(row.id, readAt: DateTime.utc(2026));
      addTearDown(() async {
        if (!remoteRead.isCompleted) {
          remoteRead.complete(
            http.Response(
              '{"message":"fixture_unavailable","code":"fixture_unavailable"}',
              400,
            ),
          );
        }
        await expectLater(active, throwsA(isA<SyncOwnershipException>()));
      });
      await readStarted.future.timeout(const Duration(seconds: 2));
      expect(service.isSyncing, isTrue);
      container.dispose();
      expect(service.isWiping, isTrue);
      expect(
        () => service.subscribeToRealtimeUpdates(),
        throwsA(isA<SyncOwnershipException>()),
      );
      expect(streamClosed.isCompleted, isFalse);
      remoteRead.complete(
        http.Response(
          '{"message":"fixture_unavailable","code":"fixture_unavailable"}',
          400,
        ),
      );
      await expectLater(active, throwsA(isA<SyncOwnershipException>()));
      await streamClosed.future.timeout(const Duration(seconds: 2));
      expect(service.isSyncing, isFalse);
      expect(logs.join('\n'), contains('state=wiping'));
      expect(logs.join('\n'), contains('event=sync.read_status.degraded'));
    },
  );
  test(
    '5u6us retirement failure stays blocked and exports its stable diagnosis',
    () async {
      container.dispose();
      final attachment = _Attachment();
      when(
        () => attachment.setWiping(true),
      ).thenThrow(StateError('fixture retirement refusal'));
      container = createContainer(attachment: attachment);
      final service = container.read(syncServiceProvider);
      final closed = Completer<void>();
      final listener = service.statusStream.listen(
        (_) {},
        onDone: closed.complete,
      );
      addTearDown(listener.cancel);
      container.dispose();
      await Future<void>.delayed(Duration.zero);
      expect(service.isWiping, isTrue);
      expect(closed.isCompleted, isFalse);
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.engine_activity.degraded'),
            contains('step=owner_retirement'),
            contains('errorCode='),
            contains('failureCategory=StateError'),
          ),
        ),
      );
      service.dispose();
    },
  );
}
