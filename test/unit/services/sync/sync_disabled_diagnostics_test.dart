// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/sync/sync_disabled_diagnostics.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_scheduler.dart';

import '../../../helpers/mock_app_lifecycle_service.dart';
import '../../../helpers/mock_secure_storage_service.dart';
import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart' hide MockSecureStorageService;
import '../../../helpers/silent_error_log_capture.dart';

final _checkProvider = Provider(
  (ref) =>
      () => diagnoseDisabledDeviceSync(ref),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late MockSecureStorageService storage;
  late ProviderContainer container;
  late SyncAuthService auth;
  late SilentErrorLogCapture logs;
  String? stored;

  setUp(() {
    stored = null;
    storage = MockSecureStorageService();
    when(() => storage.read('sync_enabled')).thenAnswer((_) async => stored);
    auth = SyncAuthService(
      secureStorage: storage,
      supabaseClient: FakeSupabaseAdapter(
        FakeSyncServer.entitled().newClient(userId: 'owner'),
      ),
    );
    container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(storage),
        syncAuthProvider.overrideWithValue(auth),
        isSyncAuthenticatedProvider.overrideWithValue(true),
        isSyncEncryptionReadyProvider.overrideWithValue(true),
        isSyncReadyProvider.overrideWith(
          (ref) =>
              ref.watch(isSyncAuthenticatedProvider) &&
              ref.watch(isSyncEncryptionReadyProvider),
        ),
      ],
    );
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(
          LocalDataIdentity.authenticated('private-account-canary'),
        );
    logs = SilentErrorLogCapture()..install();
  });
  tearDown(() {
    container.dispose();
    auth.dispose();
    logs.clear();
  });

  test(
    'missing flag warns once with content-free fields and warning level',
    () async {
      await container.read(_checkProvider)();
      await container.read(_checkProvider)();
      expect(logs.lines, hasLength(1));
      expect(logs.lines.single, contains('event=sync.device_sync.degraded'));
      expect(logs.lines.single, contains('reason=flag_missing'));
      expect(logs.lines.single, contains('trigger=startup'));
      expect(logs.lines.single, isNot(contains('private-account-canary')));
      expect(LogEvents.syncDeviceSyncDegraded.level, LogLevel.warning);
    },
  );

  for (final flag in ['false', 'true']) {
    test('exact $flag does not warn or consume the session warning', () async {
      stored = flag;
      await container.read(_checkProvider)();
      expect(logs.lines, isEmpty);
      stored = null;
      await container.read(_checkProvider)();
      expect(logs.lines, hasLength(1));
    });
  }

  test('unrecognized flag is classified without exporting its value', () async {
    stored = 'PRIVATE-KEY-CONTENT-CANARY';
    await container.read(_checkProvider)();
    expect(logs.lines.single, contains('reason=flag_unrecognized'));
    expect(logs.lines.single, isNot(contains(stored!)));
  });

  for (final authenticated in [false, true]) {
    test(
      'no warning when auth=$authenticated and key=${!authenticated}',
      () async {
        container.updateOverrides([
          secureStorageProvider.overrideWithValue(storage),
          syncAuthProvider.overrideWithValue(auth),
          isSyncAuthenticatedProvider.overrideWithValue(authenticated),
          isSyncEncryptionReadyProvider.overrideWithValue(!authenticated),
          isSyncReadyProvider.overrideWith(
            (ref) =>
                ref.watch(isSyncAuthenticatedProvider) &&
                ref.watch(isSyncEncryptionReadyProvider),
          ),
        ]);
        await container.read(_checkProvider)();
        expect(logs.lines, isEmpty);
        verifyNever(() => storage.read('sync_enabled'));
      },
    );
  }

  test(
    'account changes reset warning, including a return to the first account',
    () async {
      await container.read(_checkProvider)();
      for (final account in [
        'second-private-account',
        'private-account-canary',
      ]) {
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(LocalDataIdentity.authenticated(account));
        await container.pump();
        await container.read(_checkProvider)();
        await container.read(_checkProvider)();
      }
      expect(logs.lines, hasLength(3));
      expect(logs.lines.last, contains('trigger=sign_in'));
      expect(logs.lines.join(), isNot(contains('private-account')));
    },
  );

  test('scheduler disabled decision invokes the diagnostic', () async {
    final auth = MockSyncAuthService();
    when(
      () => auth.readSyncEnabledRaw(),
    ).thenAnswer((_) => storage.read('sync_enabled'));
    final lifecycle = MockAppLifecycleService();
    when(() => lifecycle.isInBackground).thenReturn(false);
    when(() => auth.isSyncEnabled()).thenAnswer((_) async => false);
    final schedulerContainer = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(storage),
        isSyncAuthenticatedProvider.overrideWithValue(true),
        isSyncEncryptionReadyProvider.overrideWithValue(true),
        appLifecycleServiceProvider.overrideWithValue(lifecycle),
        syncAuthProvider.overrideWithValue(auth),
        isSyncReadyProvider.overrideWithValue(true),
      ],
    );
    addTearDown(schedulerContainer.dispose);
    await schedulerContainer
        .read(syncSchedulerProvider)
        .checkAndSyncForTesting();
    expect(logs.lines, contains(contains('event=sync.device_sync.degraded')));
  });

  test('concurrent reads emit only one warning', () async {
    final read = Completer<String?>();
    when(() => storage.read('sync_enabled')).thenAnswer((_) => read.future);
    final first = container.read(_checkProvider)();
    final second = container.read(_checkProvider)();
    read.complete(null);
    await Future.wait([first, second]);
    expect(logs.lines, hasLength(1));
  });

  test('read completing across an account boundary is discarded', () async {
    final read = Completer<String?>();
    when(() => storage.read('sync_enabled')).thenAnswer((_) => read.future);
    final pending = container.read(_checkProvider)();
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(const LocalDataIdentity.guest());
    await container.pump();
    read.complete(null);
    await pending;
    expect(logs.lines, isEmpty);
  });

  test(
    'unreadable flag logs stable failure without changing admission',
    () async {
      when(
        () => storage.read('sync_enabled'),
      ).thenThrow(StateError('private-canary'));
      await container.read(_checkProvider)();
      expect(logs.lines.single, contains('event=sync.cycle.failed'));
      expect(logs.lines.single, contains('errorCode=operation_invalid_state'));
      expect(logs.lines.single, isNot(contains('private-canary')));
    },
  );
}
