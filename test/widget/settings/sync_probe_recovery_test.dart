// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_settings_screen.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/failure_diagnostics.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_types.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../helpers/deployment_fixtures.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  for (final action in ['Sync Now', 'Retry']) {
    testWidgets('Settings $action restarts both stopped identity probes', (
      tester,
    ) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final events = <String>[];
      var recovered = false;
      final saltRefresh = Completer<Uint8List?>();
      final cloudRefresh = Completer<SyncCloudAccountState>();
      final auth = MockSyncAuthService();
      final sync = MockSyncService();
      final storage = MockSecureStorageService();
      when(
        () => storage.readPendingAnonymousAccountSetup(),
      ).thenAnswer((_) async => null);
      when(
        () => auth.getAttachmentSyncEnabled(),
      ).thenAnswer((_) async => false);
      when(() => sync.setAttachmentSyncEnabled(false)).thenReturn(null);
      when(() => auth.isAuthenticated).thenReturn(true);
      when(() => auth.getStoredSalt()).thenAnswer((_) async {
        events.add('salt');
        if (!recovered) {
          throw const FailureDiagnostic(
            reason: 'bootstrap_refused',
            errorCode: AppErrorCode.syncCloudBootstrapRefused,
          );
        }
        return saltRefresh.future;
      });
      when(() => auth.getCloudAccountState()).thenAnswer((_) async {
        events.add('cloud');
        if (!recovered) {
          throw const FailureDiagnostic(
            reason: 'bootstrap_refused',
            errorCode: AppErrorCode.syncCloudBootstrapRefused,
          );
        }
        return cloudRefresh.future;
      });
      // Only the Sync Now tap is user-requested; Retry keeps the default.
      when(() => sync.sync(userRequested: action == 'Sync Now')).thenAnswer((
        _,
      ) async {
        events.add('sync');
        return SyncResult(success: true);
      });
      final fixture = createTestOverrides();
      addTearDown(fixture.db.close);
      final container = ProviderContainer(
        overrides: [
          ...fixture.overrides.where(
            (override) => !{
              secureStorageProvider,
              syncAuthProvider,
              syncServiceProvider,
              syncAuthStateProvider,
              isSyncReadyProvider,
            }.contains(override.origin),
          ),
          secureStorageProvider.overrideWithValue(storage),
          // Seed local key material without starting storage restoration. The
          // screen, controller and remote probes retain their production paths.
          syncEncryptionProvider.overrideWithBuild(
            (ref, notifier) =>
                SyncEncryptionState(key: SecretKey(List.filled(32, 0))),
          ),
          syncQueueStatsProvider.overrideWith(
            (_) async => SyncQueueStats(
              pendingCount: 0,
              failedCount: 0,
              totalCount: 0,
              countByEntityType: const {},
              countByOperation: const {},
            ),
          ),
          syncAuthProvider.overrideWithValue(auth),
          syncServiceProvider.overrideWithValue(sync),
          syncAuthStateProvider.overrideWithValue(
            const AsyncData(SyncAuthState.authenticated),
          ),
          syncAccessDecisionProvider.overrideWithValue(
            EntitlementDecision.denied,
          ),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
          isSyncAuthenticatedProvider.overrideWithValue(true),
          // A locally ready device can retain a stopped remote probe. Retry is
          // the existing action available when encryption is not ready.
          isSyncReadyProvider.overrideWithValue(action == 'Sync Now'),
          isSyncEncryptionReadyProvider.overrideWithValue(action == 'Sync Now'),
          deviceSyncAdmissionProvider.overrideWithValue(const AsyncData(true)),
          syncEnabledProvider.overrideWithValue(const AsyncData(true)),
          isSyncInProgressProvider.overrideWithValue(false),
          syncUnlockStateProvider.overrideWithValue(
            const SyncUnlockState.unverified(),
          ),
          hasPendingSyncEncryptionIdentityProvider.overrideWithValue(
            const AsyncData(false),
          ),
          passphrasePromptShownProvider.overrideWithBuild(
            (ref, notifier) => true,
          ),
          conflictCountProvider.overrideWithValue(const AsyncData(0)),
        ],
      );
      addTearDown(container.dispose);
      container.listen(hasSyncSaltProvider, (_, _) {});
      container.listen(syncCloudAccountStateProvider, (_, _) {});
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump(const Duration(minutes: 20));
      expect(container.read(hasSyncSaltProvider).hasError, isTrue);
      expect(container.read(syncCloudAccountStateProvider).hasError, isTrue);
      expect(events, ['salt', 'cloud']);
      expect(
        logs.where(
          (line) =>
              line.contains('event=sync.encryption_identity.failed') &&
              line.contains('step=salt_check') &&
              line.contains('errorCode=sync_cloud_bootstrap_refused'),
        ),
        hasLength(1),
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: UncontrolledProviderScope(
            container: container,
            child: const SyncSettingsScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      recovered = true;
      await tester.tap(find.text(action));
      await tester.pump();
      if (action == 'Retry') {
        expect(find.text('Loading...'), findsOneWidget);
        expect(find.text('Sync error'), findsNothing);
        expect(find.text('Retry'), findsNothing);
        expect(find.text('Set Up Encryption'), findsNothing);
      }
      expect(events.where((event) => event == 'salt'), hasLength(2));
      expect(events.where((event) => event == 'cloud'), hasLength(2));
      saltRefresh.complete(Uint8List(16));
      cloudRefresh.complete(SyncCloudAccountState.current);
      await tester.pumpAndSettle();
      expect(container.read(hasSyncSaltProvider).value, isTrue);
      expect(
        container.read(syncCloudAccountStateProvider).value,
        SyncCloudAccountState.current,
      );
      expect(events.where((event) => event == 'salt'), hasLength(2));
      expect(events.where((event) => event == 'cloud'), hasLength(2));
      expect(
        events.where((event) => event == 'sync'),
        hasLength(action == 'Sync Now' ? 1 : 0),
      );
      expect(
        logs.where(
          (line) =>
              line.contains('event=sync.encryption_identity.ok') &&
              line.contains('step=salt_check'),
        ),
        hasLength(1),
      );
      await tester.pumpWidget(const SizedBox());
    });
  }
}
