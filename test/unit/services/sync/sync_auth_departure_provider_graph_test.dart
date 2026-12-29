// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/services/agent/agent_orchestrator_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/browser_visited_site_store.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/deep_link/deep_link_service.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/e2e/protocol/secure_protocol_store.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import 'package:unboundchat/services/hermes/hermes_preview_veto.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';
import 'package:unboundchat/services/subscription/device_management_service.dart';
import 'package:unboundchat/services/subscription/revenuecat_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/sync/google_sign_in_initialization.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_service.dart';

// ignore: avoid_relative_lib_imports
import '../../../../packages/platform_foss/lib/unbound_platform.dart' as foss;
import '../../../helpers/account_storage.dart';
import '../../../helpers/controlled_deadline_clock.dart';
import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/fake_billing_port.dart';
import '../../../helpers/fake_departure_auth.dart';
import '../../../helpers/fake_google_sign_in_port.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/hermes_send_fixture.dart';
import '../../../helpers/password_recovery_sdk_fixture.dart';
import '../../../helpers/memory_identity_persistence.dart';
import '../../../helpers/mock_agent_orchestrator_service.dart';
import '../../../helpers/mock_attachment_sync_service.dart';
import '../../../helpers/mock_backup_scheduler.dart';
import '../../../helpers/mock_device_management_service.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/recording_browser_profile_engine.dart';
import '../../../helpers/recording_partition_hooks.dart';
import '../../../helpers/reminder_tasks_repository.dart';
import '../../../helpers/silent_error_log_capture.dart';

String _session([String owner = 'owner']) => jsonEncode(
  Session(
    accessToken: 'synthetic-access',
    refreshToken: 'synthetic-refresh',
    tokenType: 'bearer',
    user: User(
      id: owner,
      appMetadata: {},
      userMetadata: {},
      aud: 'authenticated',
      createdAt: '',
    ),
  ).toJson(),
);

class _LiveIntentStorage extends Mock implements FlutterSecureStorage {
  _LiveIntentStorage() {
    when(() => read(key: any(named: 'key'))).thenAnswer((_) async {
      reads++;
      final override = readOverride;
      return override == null ? record : await override();
    });
    when(
      () => write(
        key: any(named: 'key'),
        value: any(named: 'value'),
      ),
    ).thenAnswer((invocation) async {
      writes++;
      record = invocation.namedArguments[#value] as String;
      await afterWrite?.call();
    });
    when(() => delete(key: any(named: 'key'))).thenAnswer((_) async {
      if (record case final saved?) {
        clears.add(jsonDecode(saved) as Map<String, dynamic>);
      }
      record = null;
    });
  }

  String? record;
  Future<String?> Function()? readOverride;
  Future<void> Function()? afterWrite;
  int reads = 0;
  int writes = 0;
  final clears = <Map<String, dynamic>>[];

  void replace(String owner) {
    record = jsonEncode({
      'version': 1,
      'user_id': owner,
      'capability': base64Encode(List<int>.filled(32, 7)),
    });
  }
}

http.Response _deletionReply(int status, Map<String, Object> body) =>
    http.Response(
      jsonEncode(body),
      status,
      headers: {'content-type': 'application/json'},
    );

Future<void> _depart(SyncAuthService service, String path) => switch (path) {
  'device' => service.signOut(),
  'global' => service.signOutAllDevices(),
  'revoked' => service.handleRevokedSession(),
  _ => service.handleCloudAccountWiped(),
};

class _PreviewPlatform implements HermesAndroidFcmPlatform {
  final closeEntered = Completer<void>();
  final releaseClose = Completer<void>();
  final order = <String>[];
  Future<Object?>? heldAdmission;
  bool admit = false;
  bool provideToken = false;
  int nativeCalls = 0;
  int enabledRequests = 0;

  @override
  Stream<Object?> get events => const Stream.empty();

  @override
  Future<Object?> invokeMethod(String method, [Object? arguments]) async {
    nativeCalls++;
    if (provideToken && method == 'currentInstallationId') {
      return 'c012345678901234567890';
    }
    if (method == 'clearPreviewCredential' && arguments is Map) {
      if (arguments['departure'] == true) {
        order.add('scoped close');
        if (!closeEntered.isCompleted) closeEntered.complete();
        await releaseClose.future;
      } else if (arguments.isEmpty) {
        order.add('legacy clear');
      }
    }
    if (method == 'setE2ePreviewContext' &&
        arguments is Map &&
        arguments.containsKey('terminal')) {
      order.add('preview reconciliation');
      if (admit && arguments['enabled'] == true) {
        enabledRequests++;
        return {
          'ownerLifetime': arguments['ownerLifetime'],
          'terminal': arguments['terminal'],
          'enabled': true,
        };
      }
      return heldAdmission;
    }
    return null;
  }

  @override
  Future<void> dispose() async {}
}

final class _RegistrationObserver extends ProviderObserver {
  int builds = 0;
  int disposals = 0;

  @override
  void didUpdateProvider(
    ProviderObserverContext context,
    Object? previous,
    Object? next,
  ) {
    if (context.provider == hermesPreviewRegistrationProvider) builds++;
  }

  @override
  void didDisposeProvider(ProviderObserverContext context) {
    if (context.provider == hermesPreviewRegistrationProvider) disposals++;
  }
}

class _AdmissionPlatform extends _PreviewPlatform {
  final calls = StreamController<Map<Object?, Object?>>.broadcast();
  final replies = <Completer<Object?>>[];

  @override
  Future<Object?> invokeMethod(String method, [Object? arguments]) {
    if (method != 'setE2ePreviewContext' ||
        arguments is! Map ||
        !arguments.containsKey('terminal')) {
      return super.invokeMethod(method, arguments);
    }
    final reply = Completer<Object?>();
    replies.add(reply);
    calls.add(Map<Object?, Object?>.from(arguments));
    return reply.future;
  }

  @override
  Future<void> dispose() async {
    for (final reply in replies) {
      if (!reply.isCompleted) reply.complete(null);
    }
    await calls.close();
  }
}

class _PreviewDirectories extends PathProviderPlatform {
  _PreviewDirectories(this.path);

  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

Future<void> _deleteAfterPreviewMarkerWrites(
  HermesPreviewVeto? veto,
  FutureOr<void> Function() delete,
) async {
  // Join queued marker writes after the providers have stopped enqueueing them.
  await veto?.reconcile(
    savedOn: false,
    isCurrent: () => false,
    admit: (_, _, _) => fail('Teardown must not attempt preview admission'),
  );
  await delete();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Use the gate's production profile with Hermes off. Without it, the plain
  // runner's unconfigured profile disables backend services these departure
  // graphs exercise.
  setUp(() {
    if (!BackendBuildProfile.selected.isConfigured) {
      final previous = BackendBuildProfile.debugSelectedOverride;
      BackendBuildProfile.debugSelectedOverride =
          BackendBuildProfile.fromValues({
            ...DeploymentFixtures.values('production'),
            BackendBuildProfileDefines.hermesEnvironment: 'off',
          });
      addTearDown(() => BackendBuildProfile.debugSelectedOverride = previous);
    }
  });

  test(
    'preview marker write completes before teardown enters delete',
    () async {
      final root = await Directory.systemTemp.createTemp('preview-teardown-');
      addTearDown(() => root.delete(recursive: true));
      final writeEntered = Completer<void>();
      final releaseWrite = Completer<void>();
      final writeCompleted = Completer<void>();
      final veto = HermesPreviewVeto(
        resolveRoot: () async => root.path,
        replace: (_, _) async {
          writeEntered.complete();
          await releaseWrite.future;
          writeCompleted.complete();
        },
      );
      veto.completedCutover();
      await writeEntered.future;

      bool? writeCompletedAtDelete;
      scheduleMicrotask(releaseWrite.complete);
      await _deleteAfterPreviewMarkerWrites(veto, () {
        writeCompletedAtDelete = writeCompleted.isCompleted;
      });
      await writeCompleted.future;

      expect(writeCompletedAtDelete, isTrue);
    },
  );

  for (final startAsGuest in [false, true]) {
    test(
      startAsGuest
          ? 'Guest returns after a skipped account admission'
          : 'same account returns after a skipped Guest admission',
      () async {
        SharedPreferences.setMockInitialValues({});
        HermesPreviewVeto? veto;
        final root = await Directory.systemTemp.createTemp('preview-return-');
        addTearDown(
          () => _deleteAfterPreviewMarkerWrites(
            veto,
            () => root.delete(recursive: true),
          ),
        );
        final marker = File('${root.path}/hermes_preview_veto');
        await marker.writeAsString('on\nnone\n');
        final account = LocalDataIdentity.authenticated('owner');
        const guest = LocalDataIdentity.guest();
        final first = startAsGuest ? guest : account;
        final middle = startAsGuest ? account : guest;
        final barrier = LocalDataWorkAdmissionBarrier(first);
        const user = User(
          id: 'owner',
          appMetadata: {},
          userMetadata: {},
          aud: 'authenticated',
          createdAt: '',
        );
        final sdk = StateProvider<User?>((_) => startAsGuest ? null : user);
        final platform = _AdmissionPlatform();
        final bridge = HermesAndroidFcmBridge(platform: platform);
        addTearDown(bridge.dispose);
        final reopened = Completer<void>();
        veto = HermesPreviewVeto(
          resolveRoot: () async => root.path,
          replace: (_, text) async {
            await marker.writeAsString(text);
            if (text == 'on\nnone\n') reopened.complete();
          },
        );
        final container = ProviderContainer(
          overrides: [
            currentUserProvider.overrideWith((ref) => ref.watch(sdk)),
            localDataWorkAdmissionBarrierProvider.overrideWithValue(barrier),
            hermesAndroidFcmBridgeProvider.overrideWithValue(bridge),
            hermesPreviewVetoProvider.overrideWithValue(veto),
          ],
        );
        addTearDown(container.dispose);
        final identity = container.read(localDataIdentityProvider.notifier);
        identity.setForTesting(first);
        Future<void> publishReady(LocalDataIdentity next) async {
          await barrier.closeAndWait();
          identity.setForTesting(next);
          container.invalidate(localDataPartitionControllerProvider);
          barrier.open(next);
          await container.pump();
        }

        const bound = Duration(seconds: 10);
        final opened = Completer<void>();
        container.listen(hermesAdmittedPreviewOwnerProvider, (_, owner) {
          if (owner != null && !opened.isCompleted) opened.complete();
        });
        final firstCall = platform.calls.stream.first;
        container.listen(hermesPreviewRegistrationProvider, (_, _) {});
        final original = await firstCall.timeout(bound);
        Map<String, Object?> receipt(Map<Object?, Object?> request) => {
          'ownerLifetime': request['ownerLifetime'],
          'terminal': request['terminal'],
          'enabled': request['enabled'],
        };
        platform.replies.single.complete(receipt(original));
        await opened.future.timeout(bound);

        final intermediate = platform.calls.stream.first;
        container.read(sdk.notifier).state = startAsGuest ? user : null;
        await publishReady(middle);
        final displaced = await intermediate.timeout(bound);
        expect(displaced['terminal'], isTrue);
        final latest = platform.calls.stream.first;
        container.read(sdk.notifier).state = startAsGuest ? null : user;
        await publishReady(first);
        final returning = await latest.timeout(bound);
        expect(returning['terminal'], isTrue);
        expect(
          returning['ownerLifetime'] == original['ownerLifetime'],
          isFalse,
        );
        platform.replies[1].complete(receipt(displaced));
        expect(await marker.readAsBytes(), utf8.encode('on\nterminal\n'));
        expect(
          returning.containsKey('predecessorLifetime'),
          isFalse,
          reason: 'native may have committed either displaced candidate',
        );
        platform.replies[2].complete(receipt(returning));
        await reopened.future.timeout(bound);
        expect(await marker.readAsBytes(), utf8.encode('on\nnone\n'));
      },
    );
  }

  for (final (path, distribution) in [
    ('retired auth facade', null),
    ('local release', 'FOSS'),
    ('failed sign-out preparation', 'FOSS'),
    ('failed global preparation', 'FOSS'),
    ('dirty registration', 'FOSS'),
    ('queue', 'FOSS'),
    ('retained identity', 'FOSS'),
    ('no registration', 'FOSS'),
    ('no admitted owner', 'FOSS'),
    ('reversible', null),
    ('deletion', null),
    ('delete: initial withdrawal', null),
    ('delete: initial replacement', null),
    ('delete: initial other owner', null),
    ('delete: automatic retry replacement', null),
    ('delete: capability retries after Auth retirement', null),
    ('delete: Try again replacement', null),
    ('delete: Try again repairs unreadable Hermes intent', null),
    ('delete: Try again restarts Hermes after a gateway failure', null),
    ('delete: authenticated fallback replacement', null),
    ('delete: authenticated fallback unchanged', null),
    ('delete: owner changes while dispatch reads', null),
    ('delete: provider retires while dispatch reads', null),
    ('delete: owner changes after publishing pending', null),
    ('delete: provider retires after publishing pending', null),
    ('delete: confirmed replacement before auth clear', null),
    ('delete: confirmed absent intent finishes', null),
    ('delete: confirmed replacement before data erase', null),
    ('delete: confirmed unreadable intent repairs without resend', null),
    ('delete: storage deadline before resend', null),
    ('delete: storage deadline refuses a replacement before resend', null),
    ('delete: storage deadline before confirmation pin', null),
    ('delete: storage deadline after provider retirement', null),
    ('delete: storage selection deadline before intent write', null),
    ('delete: storage selection deadline after intent write', null),
    ('delete: storage lifetime after a late selection read', null),
    ('delete: storage lifetime through read retry backoff', null),
    ('delete: storage lifetime after a late pre-send read', null),
    ('delete: storage lifetime refuses a late replacement', null),
    ('delete: storage recovery before any write', null),
    ('delete: storage recovery refuses a new record', null),
    ('delete: storage recovery refuses a retired retry', null),
    ('delete: storage recovery after write reply error', null),
    ('delete: storage recovery after verification error', null),
    ('delete: storage recovery during late write', null),
    ('delete: storage recovery retires a Windows write retry', null),
    ('device', 'Play'),
    ('device', 'FOSS'),
    ('global', 'Play'),
    ('global', 'FOSS'),
    ('revoked', null),
    ('wiped', null),
  ]) {
    final dirtyRelease = path == 'dirty registration';
    final queued = path == 'queue';
    final retained = path == 'retained identity';
    final effects = path == 'no registration' || path == 'no admitted owner';
    final releaseProbe = queued || retained || effects;
    final testsRetiredFacade = path == 'retired auth facade';
    final liveDeletion = path.startsWith('delete: ');
    final retireWindowsRetry = path.endsWith('retires a Windows write retry');
    final storageLifetime = path.startsWith('delete: storage lifetime');
    final lateReadError = path.endsWith('through read retry backoff');
    const readRetryDelay = Duration(milliseconds: 125);
    test(
      switch (path) {
        'queue' => 'B1-b queued facade failures release only after final grant',
        'retained identity' =>
          'B1-b retained identity changed refuses local release',
        'dirty registration' =>
          'B1-b dirty registration declines without provider or native work',
        'no registration' =>
          'B1-b real signOut reports unavailable preview registration',
        'no admitted owner' =>
          'B1-b real signOut reports declined preview rearm',
        'local release' => 'unowned preparation failure keeps the fence',
        'failed global preparation' =>
          'B1-a global signOut retains the session after failed preparation',
        'failed sign-out preparation' =>
          'B1-a signOut retains the session after failed preparation',
        'retired auth facade' =>
          'a retired auth facade still prepares departure through the coordinator',
        'reversible' =>
          'reversible replacement reaches credential exchange while preview close is held',
        'deletion' => 'B1-a ordinary deletion emits zero local release events',
        _ when liveDeletion => path,
        'device' when distribution == 'FOSS' =>
          'B1-a ordinary sign-out emits zero local release events',
        'revoked' =>
          'remote revocation clears legacy authority and marks ready Guest terminal',
        'wiped' => 'B1-a ordinary wipe emits zero local release events',
        'global' =>
          '$distribution global departure reaches logout with native close and discovery held',
        _ =>
          '$distribution $path real graph departure joins admitted key write',
      },
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        SharedPreferences.setMockInitialValues({});
        FlutterSecureStorage.setMockInitialValues({});
        final previousPaths = PathProviderPlatform.instance;
        HermesPreviewVeto? veto;
        final root = await Directory.systemTemp.createTemp('preview-cutover-');
        addTearDown(
          () => _deleteAfterPreviewMarkerWrites(veto, () async {
            AppDirectories.clearCache();
            PathProviderPlatform.instance = previousPaths;
            await root.delete(recursive: true);
          }),
        );
        PathProviderPlatform.instance = _PreviewDirectories(root.path);
        AppDirectories.clearCache();
        await AppDirectories.getAppDataDirectory();
        final marker = File('${root.path}/hermes_preview_veto');
        await marker.writeAsString('on\nnone\n', flush: true);
        final google = FakeGoogleSignInPort();
        addTearDown(google.events.close);
        if (distribution == 'Play') {
          google.initializeReply = Future<void>.error(
            StateError('synthetic cached initialization failure'),
          );
          await expectLater(
            GoogleSignInInitialization.ownerFor(google).ensureInitialized(),
            throwsStateError,
          );
          google.calls.clear();
        }
        final discoveryEntered = Completer<void>();
        final releaseDiscovery = Completer<Map<String, dynamic>>();
        addTearDown(() {
          if (!releaseDiscovery.isCompleted) releaseDiscovery.complete({});
        });
        final previewPlatform = _PreviewPlatform();
        final releaseAdmission = Completer<Object?>();
        previewPlatform.heldAdmission = releaseAdmission.future;
        addTearDown(() => releaseAdmission.complete(null));
        final releaseVeto = Completer<void>();
        final vetoEntered = Completer<void>();
        final terminalWritten = Completer<void>();
        addTearDown(() {
          if (!releaseVeto.isCompleted) releaseVeto.complete();
        });
        previewPlatform.admit = dirtyRelease || queued || retained;
        previewPlatform.provideToken = releaseProbe;
        final registrationObserver = _RegistrationObserver();
        final previewBridge = HermesAndroidFcmBridge(platform: previewPlatform);
        addTearDown(previewBridge.dispose);
        addTearDown(() {
          if (!previewPlatform.releaseClose.isCompleted) {
            previewPlatform.releaseClose.complete();
          }
        });
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        final stages = <String>[];
        logs.observe = (line) {
          if (!line.contains('event=recovery.provider_rebuild.ok')) return;
          for (final (provider, stage) in [
            ('closed_identity_resources', 'closed:released'),
            ('account_graph_invalidation', 'graph:invalidated'),
            ('backup_service', 'guest:recovered'),
          ]) {
            if (line.contains('provider=$provider ')) stages.add(stage);
          }
        };
        final backupsEntered = Completer<void>();
        final backupsDone = Completer<void>();
        final writeEntered = Completer<void>();
        final releaseWrite = Completer<void>();
        var holdWrite = false;
        var keyDeletes = 0;
        addTearDown(() {
          if (!releaseWrite.isCompleted) releaseWrite.complete();
        });
        final engine = RecordingBrowserProfileEngine()
          ..observe = stages.add
          ..releaseClose = Completer<void>()
          ..releaseErasure = Completer<void>();
        addTearDown(() {
          if (!engine.releaseClose!.isCompleted) {
            engine.releaseClose!.complete();
          }
          if (!engine.releaseErasure!.isCompleted) {
            engine.releaseErasure!.complete();
          }
        });
        final logoutEntered = Completer<void>();
        final releaseLogout = Completer<void>();
        addTearDown(() {
          if (!releaseLogout.isCompleted) releaseLogout.complete();
        });
        final logoutScopes = <String?>[];
        final intentStorage = liveDeletion ? _LiveIntentStorage() : null;
        final readBackoffEntered = Completer<void>();
        final authenticatedBodies = <Map<String, dynamic>>[];
        final secrets = RecoverySdkSecrets();
        final persistence = SecureSupabaseAuthStorage(
          legacySessionKey: 'departure-graph',
          secretStore: secrets,
        );
        await Supabase.initialize(
          url: 'http://127.0.0.1:1',
          publishableKey: 'fixture',
          authOptions: FlutterAuthClientOptions(
            autoRefreshToken: false,
            detectSessionInUri: false,
            localStorage: persistence,
            pkceAsyncStorage: persistence,
          ),
          httpClient: MockClient((request) async {
            if (path == 'reversible' && request.url.path == '/auth/v1/token') {
              previewPlatform.order.add('credential exchange');
              expect(previewPlatform.releaseClose.isCompleted, isFalse);
              return http.Response(
                '{"msg":"Fixture refusal","code":"invalid_credentials"}',
                400,
              );
            }
            if (liveDeletion &&
                request.url.path == '/functions/v1/delete-user') {
              authenticatedBodies.add(
                jsonDecode(request.body) as Map<String, dynamic>,
              );
              return _deletionReply(200, {
                'success': true,
                'status': 'completed',
              });
            }
            expect(request.url.path, '/auth/v1/logout');
            previewPlatform.order.add('logout');
            logoutScopes.add(request.url.queryParameters['scope']);
            if (request.url.queryParameters['scope'] != 'global') {
              if (!logoutEntered.isCompleted) logoutEntered.complete();
              await releaseLogout.future;
            }
            return http.Response('{}', 200);
          }),
        );
        addTearDown(() => Supabase.instance.dispose());
        final auth = Supabase.instance.client.auth;
        await auth.setInitialSession(_session());
        final backup = MockBackupService();
        when(() => backup.recoverPendingRestore()).thenAnswer((_) async {});
        when(
          () => backup.protectCommittedMediaRestore(),
        ).thenAnswer((_) async {});
        final scheduler = MockBackupScheduler();
        when(() => scheduler.unbindActiveIdentity()).thenAnswer((_) async {});
        when(() => scheduler.rebindActiveIdentity()).thenAnswer((_) async {});
        final disk = <String, String>{};
        final databases = <AppDatabase>[];
        final closed = <Future<void>>[];
        late ProviderContainer container;
        late SyncService departingSync;
        final syncAuth = MockSyncAuthService();
        when(() => syncAuth.userId).thenReturn('owner');
        when(() => syncAuth.isAuthenticated).thenReturn(true);
        when(
          () => syncAuth.getCloudAccountState(),
        ).thenAnswer((_) async => SyncCloudAccountState.current);
        final backend = FakeSyncServer.entitled().newClient(userId: 'owner');
        await backend.writeProfile({
          'encryption_salt': 'synthetic',
          'sync_version': 0,
        });
        final syncTransport = AuthOverrideSupabaseAdapter(backend, (_) => auth);
        final billing = FakeBillingPort()..identity = 'owner';
        final revenueCat = RevenueCatService(syncTransport, billing: billing);
        await revenueCat.initialize();
        addTearDown(revenueCat.dispose);
        final deviceManagement = MockDeviceManagementService();
        when(() => deviceManagement.registerDevice()).thenAnswer((_) async {});
        var statusGeneration = 0;
        var cachedGeneration = 0;
        final attachments = MockAttachmentSyncService();
        final analytics = AnalyticsService(emitRemotely: false);
        final sentry = SentryService(analytics: analytics);
        final battery = BatteryService();
        final health = SyncHealthMonitor();
        final queue = MockSyncQueueManager();
        final streams = MockChatStreamingService();
        when(() => streams.cancelAllSessionsAndWait()).thenAnswer((_) async {});
        final runs = MockAgentOrchestratorService();
        when(() => runs.cancelAllRunsAndWait()).thenAnswer((_) async {});
        addTearDown(() {
          if (!(syncTransport.releaseRemoval?.isCompleted ?? true)) {
            syncTransport.releaseRemoval!.complete();
          }
          sentry.dispose();
          battery.dispose();
          health.dispose();
        });
        var deletes = 0;
        var restarts = 0;
        final preparationFailure = StateError('synthetic preparation failure');
        var deviceIdFailureInjected = false;
        Completer<void>? pendingPreview;
        veto = HermesPreviewVeto(
          resolveRoot: () async => root.path,
          replace: (_, text) async {
            if (text.endsWith('terminal\n')) {
              if (!vetoEntered.isCompleted) vetoEntered.complete();
              await releaseVeto.future;
            }
            await marker.writeAsString(text);
            if (text == 'enablePending\nnone\n') pendingPreview?.complete();
            if (text == 'on\nterminal\n' && !terminalWritten.isCompleted) {
              terminalWritten.complete();
            }
          },
        );
        final transport = releaseProbe ? HermesSendFixture() : null;
        if (transport != null) {
          addTearDown(transport.dispose);
          final binding = WidgetsBinding.instance;
          binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
          addTearDown(binding.resetInternalState);
        }
        var online = false;
        var management = 0;
        var push = 0;
        transport
          ?..dio.interceptors.clear()
          ..dio.interceptors.add(
            InterceptorsWrapper(
              onRequest: (request, handler) {
                final endpoint = request.uri.pathSegments.last;
                final reply = switch (endpoint) {
                  'protocol' =>
                    '{"protocolVersion":1,"capabilities":[],'
                        '"actions":["send_text"],"eventTypes":["message_created","message_edited"]}',
                  'gateways' =>
                    '{"gateways":[{"gatewayId":"gateway","state":"active",'
                        '"connected":true,"createdAt":0,"channelCount":0,"deviceCount":0,'
                        '"queuedMessageCount":0,"undeliveredEventCount":0,"undeliveredBytes":0}]}',
                  'channels' => '{"channels":[]}',
                  'devices' =>
                    '{"deviceId":"$hermesSendDeviceId","createdAt":0}',
                  'events' => '{"events":[],"nextCursor":0}',
                  'enrollment-tokens' =>
                    '{"enrollmentToken":"synthetic-enrollment","expiresAt":2000000000}',
                  'preview-credential' || 'push-token' => '{}',
                  _ => fail('Unexpected synthetic relay request: $endpoint'),
                };
                if (endpoint == 'enrollment-tokens') management++;
                if (endpoint == 'push-token' && request.method == 'PUT') {
                  expect(request.uri.pathSegments[5], hermesSendDeviceId);
                  push++;
                }
                handler.resolve(
                  Response(
                    requestOptions: request,
                    statusCode: endpoint == 'preview-credential' ? 404 : 200,
                    data: endpoint == 'events'
                        ? ResponseBody.fromString(reply, 200)
                        : jsonDecode(reply),
                  ),
                );
              },
            ),
          );
        if (path == 'no registration') veto = null;
        container = ProviderContainer(
          observers: [if (dirtyRelease) registrationObserver],
          overrides: [
            chatStreamingServiceProvider.overrideWithValue(streams),
            if (releaseProbe) ...[
              ...transport!.overrides,
              networkStatusProvider.overrideWith(
                (_) => online ? NetworkStatus.online : NetworkStatus.offline,
              ),
              syncIdentityGuardProvider.overrideWithValue(
                SyncIdentityGuard(
                  identity: LocalDataIdentity.authenticated('owner'),
                  currentSupabaseUserId: () => auth.currentUser?.id,
                ),
              ),
              hermesPushTokenSourceProvider.overrideWithValue(
                HermesAndroidFcmPushTokenSource(previewBridge),
              ),
            ],
            if (distribution == null)
              hermesRelayClientProvider.overrideWithValue(null)
            else ...[
              supabaseReadyProvider.overrideWithValue(true),
              hermesRelayBaseUriProvider.overrideWithValue(
                Uri.parse('https://relay.example.test'),
              ),
              hermesE2eGatewaysProvider.overrideWith((ref) {
                if (!discoveryEntered.isCompleted) discoveryEntered.complete();
                return releaseDiscovery.future;
              }),
              syncGoogleSignInPortProvider.overrideWithValue(
                distribution == 'FOSS'
                    ? foss.platformGoogleAuth.native
                    : google,
              ),
            ],
            hermesAndroidFcmBridgeProvider.overrideWithValue(previewBridge),
            if (dirtyRelease)
              hermesRelayLocalDeviceIdProvider.overrideWith(
                (_) async => throw preparationFailure,
              ),
            if (releaseProbe)
              hermesRelayLocalDeviceIdProvider.overrideWith(
                (_) async => hermesSendDeviceId,
              ),
            if (path == 'local release') ...[
              hermesRelaySessionRestartProvider.overrideWithValue(
                (_, {refresh = false}) => restarts++,
              ),
              hermesRelayLocalDeviceIdProvider.overrideWith(
                (_) async => throw StateError('synthetic preparation failure'),
              ),
            ],
            if (path == 'failed sign-out preparation') ...[
              hermesRelaySessionRestartProvider.overrideWithValue(
                (_, {refresh = false}) => restarts++,
              ),
              hermesRelayLocalDeviceIdProvider.overrideWith(
                (_) async => throw preparationFailure,
              ),
            ],
            if (path == 'failed global preparation') ...[
              hermesRelaySessionRestartProvider.overrideWithValue(
                (_, {refresh = false}) => restarts++,
              ),
              hermesRelayLocalDeviceIdProvider.overrideWith((_) async {
                deviceIdFailureInjected = true;
                throw preparationFailure;
              }),
            ],
            hermesPreviewVetoProvider.overrideWithValue(veto),
            agentOrchestratorServiceProvider.overrideWithValue(runs),
            supabaseClientProvider.overrideWithValue(syncTransport),
            revenueCatServiceProvider.overrideWithValue(revenueCat),
            deviceManagementServiceProvider.overrideWithValue(deviceManagement),
            subscriptionStatusProvider.overrideWith((ref) {
              statusGeneration++;
              return Stream.value(SubscriptionStatus.free());
            }),
            cachedSubscriptionProvider.overrideWith((ref) async {
              cachedGeneration++;
              return SubscriptionStatus.free();
            }),
            localDataIdentityPersistenceProvider.overrideWithValue(
              MemoryIdentityPersistence(),
            ),
            if (intentStorage != null)
              localDataAccountErasureIntentPersistenceProvider
                  .overrideWithValue(
                    SecureStorageLocalDataAccountErasureIntentPersistence(
                      storage: intentStorage,
                      retryTransientFailures:
                          retireWindowsRetry || lateReadError,
                      retryDelay: (_) {
                        if (!lateReadError) return Duration.zero;
                        if (!readBackoffEntered.isCompleted) {
                          readBackoffEntered.complete();
                        }
                        return readRetryDelay;
                      },
                    ),
                  ),
            // Keep the production controller, follower, invalidation hooks and
            // syncAuthProvider factory. Only platform/HTTP edges are substituted.
            localDataPartitionHooksProvider.overrideWith(
              (ref) => RecordingPartitionHooks(
                ref,
                delegate: RiverpodLocalDataPartitionHooks(ref),
                observe: (stage) {
                  if (stage == 'streams:entered') {
                    expect(
                      () => container
                          .read(localDataWorkAdmissionBarrierProvider)
                          .acquire(LocalDataIdentity.authenticated('owner')),
                      throwsA(isA<LocalDataWorkAdmissionException>()),
                    );
                  }
                  stages.add(stage);
                  if (stage == 'backups:entered' &&
                      !backupsEntered.isCompleted) {
                    backupsEntered.complete();
                  }
                  if (stage == 'backups:done' && !backupsDone.isCompleted) {
                    backupsDone.complete();
                  }
                },
              ),
            ),
            secureStorageProvider.overrideWith((ref) {
              return accountStorage(
                disk,
                ref.watch(localDataIdentityProvider),
                beforeDelete: (key) {
                  if (key.startsWith('sync_key_') ||
                      key == 'sync_derived_key') {
                    keyDeletes++;
                  }
                  final partition = container.read(
                    localDataPartitionControllerProvider,
                  );
                  if (liveDeletion) {
                    stages.add('auth_clear');
                    if (path ==
                        'delete: confirmed replacement before data erase') {
                      intentStorage!.replace('other');
                    }
                    return;
                  }
                  if (path == 'deletion') {
                    expect(partition.isReady, isFalse);
                    expect(partition.activeIdentity.isAuthenticated, isTrue);
                    expect(previewPlatform.order, contains('remote deletion'));
                    return;
                  }
                  expect(auth.currentSession, isNull);
                  expect(partition.isReady, isTrue);
                  expect(partition.activeIdentity.isGuest, isTrue);
                  deletes++;
                },
                beforeWrite: (key) async {
                  if (holdWrite && key == 'sync_key_material_v2') {
                    if (!writeEntered.isCompleted) writeEntered.complete();
                    await releaseWrite.future;
                  }
                },
              );
            }),
            databaseProvider.overrideWith((ref) {
              final db = AppDatabase.forTesting(
                NativeDatabase.memory(),
                localDataIdentity: ref.watch(localDataIdentityProvider),
              );
              databases.add(db);
              ref.onDispose(() => closed.add(db.close()));
              return db;
            }),
            syncServiceProvider.overrideWith((ref) {
              final sync = SyncService(
                db: ref.watch(databaseProvider),
                encryption: ref.watch(syncEncryptionProvider.notifier),
                auth: syncAuth,
                queueManager: queue,
                batteryService: battery,
                healthMonitor: health,
                sentry: sentry,
                supabase: syncTransport,
                attachmentSyncService: attachments,
              );
              ref.onDispose(sync.dispose);
              return sync;
            }),
            backupServiceProvider.overrideWithValue(backup),
            settingsBackupSchedulerProvider.overrideWithValue(scheduler),
            tasksRepositoryProvider.overrideWithValue(
              ReminderTasksRepository(),
            ),
            deepLinkServiceProvider.overrideWithValue(DeepLinkService()),
            agentBrowserSessionEngineProvider.overrideWithValue(engine),
          ],
        );
        addTearDown(() async {
          container.dispose();
          await Future.wait(closed);
          for (final db in databases) {
            await db.close();
          }
        });
        final account = LocalDataIdentity.authenticated('owner');
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(account);
        final join = RegExp(
          r'Future.wait[^\n]*\n'
          r'[^\n]*_HermesRelayDepartureBinding._stopAndDrainLiveSessions[^\n]*\n'
          r'[^\n]*HermesPushRegistrationDeparture._prepare',
        );
        Future<void> failPreparation(Future<void> Function() depart) =>
            expectLater(
              runZoned(
                depart,
                zoneSpecification: ZoneSpecification(
                  registerUnaryCallback: <R, T>(self, parent, zone, callback) {
                    if (join.hasMatch(StackTrace.current.toString())) {
                      throw preparationFailure;
                    }
                    return parent.registerUnaryCallback(zone, callback);
                  },
                ),
              ),
              throwsA(same(preparationFailure)),
            );

        Future<void> probeRelease(bool allowed) async {
          online = true;
          container.invalidate(networkStatusProvider);
          final before = (management, push);
          final remote = container.read(
            hermesManagementRemoteRepositoryProvider,
          )!;
          if (allowed) {
            final operation = remote.beginOperation();
            try {
              expect(
                (await operation.issueEnrollmentCode()).code,
                'synthetic-enrollment',
              );
            } finally {
              operation.close();
            }
          } else {
            expect(
              remote.beginOperation,
              throwsA(
                isA<HermesManagementRepositoryException>().having(
                  (error) => error.failure.name,
                  'failure',
                  'departureFenced',
                ),
              ),
            );
          }
          container.invalidate(hermesRelaySessionProvider);
          final session = await container.read(
            hermesRelaySessionProvider.future,
          );
          expect(session, allowed ? isNotNull : isNull);
          await session?.waitForIdle();
          final delta = allowed ? 1 : 0;
          expect((management - before.$1, push - before.$2), (delta, delta));
          if (effects) {
            final reason = veto == null
                ? 'released_no_bridge'
                : 'released_preview_declined';
            debugPrint(
              'B1B-EFFECTS $reason management=${management - before.$1} push=${push - before.$2}',
            );
          }
        }

        if (dirtyRelease) {
          final admitted = Completer<HermesPreviewOwner>();
          container.listen(hermesAdmittedPreviewOwnerProvider, (_, owner) {
            if (owner != null && !admitted.isCompleted) {
              admitted.complete(owner);
            }
          });
          container.listen(hermesRelaySessionProvider, (_, _) {});
          releaseDiscovery.complete({});
          await container.read(hermesRelaySessionProvider.future);
          await admitted.future.timeout(const Duration(seconds: 10));
          final service = container.read(syncAuthProvider);
          (int, int)? before;
          (int, int, String)? observed;
          logs.observe = (line) {
            if (!line.contains('stage=local_departure_release')) return;
            if (line.contains('event=sync.authentication.started ')) {
              final disposed = registrationObserver.disposals;
              container.invalidate(hermesPreviewRegistrationProvider);
              expect(registrationObserver.disposals - disposed, 1);
              before = (
                registrationObserver.builds,
                previewPlatform.nativeCalls,
              );
            } else {
              final reason = RegExp(
                r'reason=([a-z_]+)',
              ).firstMatch(line)!.group(1)!;
              observed = (
                registrationObserver.builds - before!.$1,
                previewPlatform.nativeCalls - before!.$2,
                reason,
              );
            }
          };
          await expectLater(
            service.signOut(),
            throwsA(same(preparationFailure)),
          );
          expect(observed, isNotNull);
          final (builds, native, reason) = observed!;
          debugPrint('B1B-DIRTY builds=$builds native=$native reason=$reason');
          expect(observed, (
            0,
            0,
            'released_preview_declined',
          ), reason: 'dirty release observations');
          return;
        }
        if (queued || retained) {
          final opened = Completer<HermesPreviewOwner>();
          container.listen(hermesAdmittedPreviewOwnerProvider, (_, owner) {
            if (owner != null && !opened.isCompleted) opened.complete(owner);
          });
          container.listen(hermesRelaySessionProvider, (_, _) {});
          releaseDiscovery.complete({});
          final initial = await container.read(
            hermesRelaySessionProvider.future,
          );
          await initial?.waitForIdle();
          final owner = await opened.future.timeout(
            const Duration(seconds: 10),
          );
          final service = container.read(syncAuthProvider);
          final partition = container.read(
            localDataPartitionControllerProvider,
          );
          final before = previewPlatform.enabledRequests;
          Future<void> probeClosed() async {
            await probeRelease(false);
            final pending = pendingPreview = Completer<void>();
            await marker.delete();
            container
                .read(hermesPreviewRegistrationProvider)!
                .reconcile!
                .call();
            await pending.future.timeout(const Duration(seconds: 10));
            await _deleteAfterPreviewMarkerWrites(veto, () {});
            expect(previewPlatform.enabledRequests, before);
            pendingPreview = null;
          }

          if (retained) {
            logs.observe = (line) {
              if (!line.contains('stage=local_departure_release')) return;
              if (line.contains('event=sync.authentication.started ')) {
                unawaited(
                  auth.setInitialSession(
                    _session().replaceFirst('"owner"', '"different"'),
                  ),
                );
                expect(auth.currentUser?.id, 'different');
              } else {
                unawaited(auth.setInitialSession(_session()));
              }
            };
            await failPreparation(service.signOut);
            expect(
              logs.lines,
              contains(contains('reason=retained_identity_changed ')),
            );
            await probeClosed();
            return;
          }
          final deferred = <void Function()>[];
          var allowSecondGrant = false;
          final first = failPreparation(service.signOut);
          final last = runZoned(
            () => failPreparation(service.signOut),
            zoneSpecification: ZoneSpecification(
              scheduleMicrotask: (self, parent, zone, callback) {
                void schedule() => parent.scheduleMicrotask(zone, callback);
                if (allowSecondGrant) {
                  schedule();
                } else {
                  deferred.add(schedule);
                }
              },
            ),
          );
          try {
            await first;
            expect(deferred, isNotEmpty);
            expect(
              logs.lines,
              isNot(contains(contains('stage=local_departure_release'))),
            );
            expect(previewBridge.previewAccountRetired(account.userId), isTrue);
            await probeClosed();
          } finally {
            allowSecondGrant = true;
            for (final schedule in deferred) {
              schedule();
            }
            await last;
          }
          expect(
            logs.lines,
            contains(contains('reason=released_preview_rearmed ')),
          );
          await probeRelease(true);
          final fresh = Completer<HermesPreviewOwner>();
          container.listen(hermesAdmittedPreviewOwnerProvider, (_, next) {
            if (next != null && !identical(next, owner)) fresh.complete(next);
          });
          await marker.delete();
          container.read(hermesPreviewRegistrationProvider)!.reconcile!.call();
          await fresh.future.timeout(const Duration(seconds: 10));
          expect(previewPlatform.enabledRequests - before, 1);
          expect(auth.currentUser?.id, account.userId);
          expect(
            container.read(localDataPartitionControllerProvider),
            same(partition),
          );
          expect(logoutScopes, isEmpty);
          return;
        }
        if (path == 'no registration' || path == 'no admitted owner') {
          final hasBridge = path == 'no admitted owner';
          final relay = container.listen(hermesRelaySessionProvider, (_, _) {});
          addTearDown(relay.close);
          releaseDiscovery.complete({});
          expect(
            await container.read(hermesRelaySessionProvider.future),
            isNull,
          );
          expect(
            container.read(hermesPreviewRegistrationProvider),
            hasBridge ? isNotNull : isNull,
          );
          expect(container.read(hermesAdmittedPreviewOwnerProvider), isNull);
          final service = container.read(syncAuthProvider);
          int? releaseNative;
          int? releaseNativeDelta;
          logs.observe = (line) {
            if (!line.contains('stage=local_departure_release')) return;
            if (line.contains('event=sync.authentication.started ')) {
              releaseNative = previewPlatform.nativeCalls;
            } else {
              releaseNativeDelta = previewPlatform.nativeCalls - releaseNative!;
            }
          };
          await failPreparation(service.signOut);
          expect(releaseNativeDelta, 0);
          await container.pump();
          expect(logoutScopes, isEmpty);
          expect(auth.currentSession?.user.id, account.userId);
          final events = logs.lines.where(
            (line) => line.contains('stage=local_departure_release'),
          );
          final reason = hasBridge
              ? 'released_preview_declined'
              : 'released_no_bridge';
          expect(events, [
            contains('event=sync.authentication.started '),
            allOf(
              contains('event=sync.authentication.ok '),
              contains('reason=$reason '),
            ),
          ]);
          expect(container.read(hermesAdmittedPreviewOwnerProvider), isNull);
          expect(
            container.read(hermesManagementAccessProvider).name,
            isNot('departureFenced'),
          );
          await probeRelease(true);
          return;
        }
        if (path == 'local release') {
          final service = container.read(syncAuthProvider);
          final coordinator = container.read(authDepartureCoordinatorProvider);
          final relay = container.listen(hermesRelaySessionProvider, (_, _) {});
          addTearDown(relay.close);
          releaseDiscovery.complete({});
          expect(
            await container.read(hermesRelaySessionProvider.future),
            isNull,
          );
          final earlier = coordinator.tryBeginAccountReplacement()!;
          final queued = coordinator.beginAuthDeparture();
          final later = coordinator.beginAuthDeparture();
          earlier.release();
          final previewCount = previewPlatform.order
              .where((entry) => entry == 'preview reconciliation')
              .length;
          for (final pending in [queued, later]) {
            final lease = await pending;
            expect(
              container.read(hermesManagementAccessProvider).name,
              'departureFenced',
            );
            await expectLater(
              service.prepareForAuthDeparture(),
              throwsStateError,
            );
            lease.release();
            await container.pump();
          }
          expect(previewPlatform.order, contains('scoped close'));
          expect(auth.currentUser?.id, account.userId);
          expect(restarts, 0);
          expect(
            previewPlatform.order.where(
              (entry) => entry == 'preview reconciliation',
            ),
            hasLength(previewCount),
          );
          expect(
            container.read(hermesManagementAccessProvider).name,
            'departureFenced',
            reason: 'unowned preparation failure keeps the fence',
          );
          expect(
            logs.lines.join('\n'),
            isNot(contains('stage=local_departure_release')),
          );
          coordinator.tryBeginAccountReplacement()!.release();
          return;
        }
        if (path == 'failed sign-out preparation') {
          final service = container.read(syncAuthProvider);
          final relay = container.listen(hermesRelaySessionProvider, (_, _) {});
          addTearDown(relay.close);
          releaseDiscovery.complete({});
          expect(
            await container.read(hermesRelaySessionProvider.future),
            isNull,
          );
          final session = auth.currentSession;
          expect(session?.user.id, account.userId);
          final partition = container.read(
            localDataPartitionControllerProvider,
          );
          expect(partition.activeIdentity, account);
          expect(partition.isReady, isTrue);
          final previewCount = previewPlatform.order
              .where((entry) => entry == 'preview reconciliation')
              .length;
          await expectLater(
            service.signOut(),
            throwsA(same(preparationFailure)),
          );
          expect(logoutScopes, isEmpty);
          expect(auth.currentSession, same(session));
          expect(
            container.read(localDataPartitionControllerProvider),
            same(partition),
          );
          expect(restarts, 0);
          expect(
            previewPlatform.order.where(
              (entry) => entry == 'preview reconciliation',
            ),
            hasLength(previewCount),
          );
          expect(
            container.read(hermesManagementAccessProvider).name,
            isNot('departureFenced'),
            reason: 'signOut retained account fence is released',
          );
          return;
        }
        if (path == 'failed global preparation') {
          final service = container.read(syncAuthProvider);
          final relay = container.listen(hermesRelaySessionProvider, (_, _) {});
          addTearDown(relay.close);
          releaseDiscovery.complete({});
          expect(
            await container.read(hermesRelaySessionProvider.future),
            isNull,
          );
          expect(
            deviceIdFailureInjected,
            isTrue,
            reason:
                'relay initialization must reach the injected device-ID failure',
          );
          final session = auth.currentSession;
          expect(session?.user.id, account.userId);
          final partition = container.read(
            localDataPartitionControllerProvider,
          );
          expect(partition.activeIdentity, account);
          expect(partition.isReady, isTrue);
          final previewCount = previewPlatform.order
              .where((entry) => entry == 'preview reconciliation')
              .length;
          await expectLater(
            service.signOutAllDevices(),
            throwsA(same(preparationFailure)),
          );
          expect(logoutScopes, isEmpty);
          expect(auth.currentSession, same(session));
          expect(
            container.read(localDataPartitionControllerProvider),
            same(partition),
          );
          expect(restarts, 0);
          expect(
            previewPlatform.order.where(
              (entry) => entry == 'preview reconciliation',
            ),
            hasLength(previewCount),
          );
          expect(
            container.read(hermesManagementAccessProvider).name,
            isNot('departureFenced'),
            reason: 'global signOut retained account fence is released',
          );
          return;
        }
        if (testsRetiredFacade) {
          final coordinator = container.read(authDepartureCoordinatorProvider);
          var prepared = false;
          await coordinator.bind(
            owner: Object(),
            prepare: () async {
              prepared = true;
            },
          );
          final service = container.read(syncAuthProvider);
          container.invalidate(syncAuthProvider);
          expect(container.read(syncAuthProvider), isNot(same(service)));

          await service.prepareForAuthDeparture();

          expect(prepared, isTrue);
          expect(
            logs.lines,
            contains(
              endsWith(
                'event=api.hermes_preview.degraded '
                'reason=departure_close_failed '
                'errorRuntimeType=ApplicationError',
              ),
            ),
          );
          return;
        }
        if (path == 'reversible') {
          final service = container.read(syncAuthProvider);
          await container
              .read(authDepartureCoordinatorProvider)
              .bind(
                owner: Object(),
                prepare: () async =>
                    previewPlatform.order.add('coordinator prepare'),
              );
          final result = await service
              .signInWithEmail(
                email: 'fixture@example.test',
                password: 'fixture',
              )
              .timeout(const Duration(seconds: 30));
          expect(result.success, isFalse);
          expect(
            previewPlatform.order,
            containsAllInOrder([
              'scoped close',
              'coordinator prepare',
              'credential exchange',
            ]),
          );
          return;
        }
        if (liveDeletion) {
          await container
              .read(localDataSyncConfirmationProvider.notifier)
              .confirm(account);
          engine.releaseClose!.complete();
          engine.releaseErasure!.complete();
          releaseLogout.complete();
          releaseVeto.complete();
          final hooks = container.read(localDataPartitionHooksProvider);
          final other = LocalDataIdentity.authenticated('other');
          final activeData = {account, other};
          final closedData = {account, other};
          for (final identity in [account, other]) {
            when(() => hooks.eraseActiveAccountData(identity)).thenAnswer((
              _,
            ) async {
              activeData.remove(identity);
            });
            when(() => hooks.eraseClosedAccountDatabase(identity)).thenAnswer((
              _,
            ) async {
              closedData.remove(identity);
            });
          }
          final accountStorage = container.read(secureStorageProvider);
          await accountStorage.write('sync_encryption_salt', 'owner-salt');
          final otherStorage = SecureStorageService(localDataIdentity: other);
          final otherSalt = otherStorage.physicalKeyForTesting(
            'sync_encryption_salt',
          );
          disk[otherSalt] = 'other-salt';
          final service = container.read(syncAuthProvider);
          final partition = container.read(
            localDataPartitionControllerProvider.notifier,
          );
          final store = intentStorage!;
          final capabilityBodies = <Map<String, dynamic>>[];
          final readEntered = Completer<void>();
          final releaseRead = Completer<void>();
          final storageProbe = path.startsWith('delete: storage ');
          final selectionDeadline = path.startsWith(
            'delete: storage selection deadline',
          );
          final deadlineProbe = path.startsWith('delete: storage deadline');
          final deadlineBeforePin = path.endsWith('before confirmation pin');
          final deadlineReplacement = path.endsWith(
            'refuses a replacement before resend',
          );
          final deadlineAfterRetirement = path.endsWith(
            'deadline after provider retirement',
          );
          final clock = ControlledDeadlineClock();
          // Each send owns a function client whose isolate starts in real time.
          final clientIsolates = <SendPort>{};
          final resendClientReady = Completer<void>();
          final retireAfterPending = path.endsWith('after publishing pending');
          final holdRead =
              retireAfterPending || path.endsWith('while dispatch reads');
          if (retireAfterPending) {
            container
                .read(authDepartureCoordinatorProvider)
                .followAuthenticatedIdentity(partition, auth);
          }
          final initial = path.startsWith('delete: initial ');
          final paused = path.startsWith('delete: Try again');
          final gatewayFailure = path.endsWith('after a gateway failure');
          final unreadable = path.contains('unreadable');
          var readable = true;

          store.readOverride = () async {
            final snapshot = store.record;
            if (store.reads == 2 && initial) {
              // Return the create verification's snapshot, then change the
              // record before the first independent dispatch read.
              if (path.endsWith('withdrawal')) {
                store.record = null;
              } else {
                store.replace(path.endsWith('other owner') ? 'other' : 'owner');
              }
            }
            if (holdRead && store.reads == (retireAfterPending ? 4 : 3)) {
              readEntered.complete();
              await releaseRead.future;
            }
            if (!readable) throw StateError('synthetic read failure');
            return snapshot;
          };
          addTearDown(() {
            if (!releaseRead.isCompleted) releaseRead.complete();
          });
          const completed = {'success': true, 'status': 'completed'};
          const exhausted = {
            'pending': true,
            'retryable': false,
            'reason': 'automatic_retries_exhausted',
          };
          final authRetired =
              path == 'delete: capability retries after Auth retirement';
          final automatic =
              authRetired ||
              retireAfterPending ||
              (deadlineProbe && !deadlineBeforePin) ||
              path == 'delete: automatic retry replacement';
          final fallback = path.startsWith('delete: authenticated fallback');
          final confirmedAbsent =
              path == 'delete: confirmed absent intent finishes';
          final authClearRefused =
              path == 'delete: confirmed replacement before auth clear';
          final immediateSuccess =
              (fallback && path.endsWith('unchanged')) ||
              authRetired ||
              confirmedAbsent;
          const bound = Duration(seconds: 30);
          Future<void> exerciseSelectionDeadline() async {
            final beforeWrite = path.endsWith('before intent write');
            final heldRead = beforeWrite ? 2 : 3;
            store.readOverride = () async {
              final snapshot = store.record;
              if (store.reads == 1) {
                throw PlatformException(code: 'storage_unavailable');
              }
              if (store.reads == heldRead) {
                readEntered.complete();
                await releaseRead.future;
              }
              return snapshot;
            };
            final initial = await container
                .read(settingsSyncControllerProvider)
                .deleteAccount()
                .timeout(bound);
            expect(initial.success, isFalse);
            expect(store.writes, 0);
            expect(capabilityBodies, isEmpty);

            var settled = false;
            final retry = partition.retryFailedOperation().whenComplete(() {
              settled = true;
            });
            String? snapshot;
            try {
              expect(
                await Future.any([
                  readEntered.future.then((_) => true),
                  retry.then((_) => false),
                ]).timeout(bound),
                isTrue,
              );
              expect(
                container.read(localDataPartitionAccessProvider),
                LocalDataPartitionAccess.switching,
              );
              snapshot = store.record;
              expect(store.writes, beforeWrite ? 0 : 1);
              if (beforeWrite) {
                expect(snapshot, isNull);
              } else {
                expect(snapshot, isNotNull);
              }
              clock.elapse(
                InteractionBudgets.storage - const Duration(milliseconds: 1),
              );
              await Future<void>.delayed(Duration.zero);
              expect(settled, isFalse);
              clock.elapse(const Duration(milliseconds: 1));
              await Future<void>.delayed(Duration.zero);
              expect(
                settled,
                isTrue,
                reason: 'Retry must settle with the read held',
              );
              expect(await retry, isTrue);
              expect(
                container.read(localDataPartitionAccessProvider),
                LocalDataPartitionAccess.error,
              );
              expect(capabilityBodies, isEmpty);
              expect(
                logs.lines,
                contains(
                  allOf(
                    contains('event=storage.secure_storage_read.timed_out'),
                    contains(
                      beforeWrite
                          ? 'step=intent_selection'
                          : 'step=intent_verification',
                    ),
                  ),
                ),
              );
            } finally {
              if (!settled) {
                // Retire the base path before releasing the held read.
                container.invalidate(syncAuthProvider);
                container.read(syncAuthProvider);
              }
              releaseRead.complete();
              await retry.timeout(bound);
            }

            await Future<void>.delayed(Duration.zero);
            expect(store.writes, beforeWrite ? 0 : 1);
            expect(store.record, snapshot);
            expect(capabilityBodies, isEmpty);
            expect(authenticatedBodies, isEmpty);
            expect(engine.erasures, 0);
            expect(activeData, {account, other});
            expect(closedData, {account, other});
            expect(logoutScopes, isEmpty);
            expect(store.clears, isEmpty);
            expect(container.read(localDataIdentityProvider), account);

            expect(
              await partition.retryFailedOperation().timeout(bound),
              beforeWrite,
            );
            expect(store.writes, 1);
            if (beforeWrite) {
              expect(capabilityBodies, hasLength(1));
              expect(store.clears, [
                {
                  'version': 1,
                  'user_id': capabilityBodies.single['user_id'],
                  'capability': capabilityBodies.single['deletion_capability'],
                },
              ]);
              expect(container.read(localDataIdentityProvider).isGuest, isTrue);
            } else {
              expect(capabilityBodies, isEmpty);
              expect(store.record, snapshot);
              expect(store.clears, isEmpty);
            }
          }

          Future<void> exerciseStorageLifetime() async {
            final preSend = path.endsWith('late pre-send read');
            final replace = path.endsWith('refuses a late replacement');
            final heldRead = preSend ? 3 : 1;
            final expectedWrites = preSend ? 1 : 0;
            final backendMarkers = {'read-side-effect': 'present'};
            final originalReadReplied = Completer<void>();
            final backendRetryReplied = Completer<void>();
            store.readOverride = () async {
              final snapshot = store.record;
              if (store.reads == heldRead) {
                readEntered.complete();
                await releaseRead.future;
                backendMarkers.remove('read-side-effect');
                if (replace) store.replace('other');
                originalReadReplied.complete();
                if (lateReadError) {
                  throw PlatformException(code: 'storage_unavailable');
                }
              } else if (lateReadError &&
                  readBackoffEntered.isCompleted &&
                  !backendRetryReplied.isCompleted) {
                backendRetryReplied.complete();
              }
              return snapshot;
            };

            // A second persistence instance can have its own storage wrapper
            // while addressing the exact same fake backend.
            final secondWrapper = _LiveIntentStorage();
            when(() => secondWrapper.read(key: any(named: 'key'))).thenAnswer(
              (invocation) =>
                  store.read(key: invocation.namedArguments[#key] as String),
            );
            final secondPersistence =
                SecureStorageLocalDataAccountErasureIntentPersistence(
                  storage: secondWrapper,
                  retryTransientFailures: false,
                );

            void expectNoDispatchOrCleanup() {
              expect(store.writes, expectedWrites);
              expect(capabilityBodies, isEmpty);
              expect(authenticatedBodies, isEmpty);
              expect(store.clears, isEmpty);
              expect(logoutScopes, isEmpty);
              expect(engine.erasures, 0);
              expect(activeData, {account, other});
              expect(closedData, {account, other});
              expect(container.read(localDataIdentityProvider), account);
            }

            Future<void> expectRetryRefused() async {
              final readsBeforeRetry = store.reads;
              final logsBeforeRetry = logs.lines.length;
              await partition.retryFailedOperation().timeout(bound);
              expectNoDispatchOrCleanup();
              expect(store.reads, readsBeforeRetry);
              expect(
                container.read(localDataPartitionAccessProvider),
                LocalDataPartitionAccess.error,
              );
              expect(
                logs.lines.skip(logsBeforeRetry),
                contains(
                  contains('event=storage.account_deletion_cutover.failed'),
                ),
              );
            }

            var settled = false;
            final deletion = container
                .read(settingsSyncControllerProvider)
                .deleteAccount()
                .whenComplete(() => settled = true);
            try {
              await readEntered.future.timeout(bound);
              clock.elapse(
                InteractionBudgets.storage - const Duration(milliseconds: 1),
              );
              await Future<void>.delayed(Duration.zero);
              expect(settled, isFalse);
              clock.elapse(const Duration(milliseconds: 1));
              expect((await deletion.timeout(bound)).success, isFalse);
              expectNoDispatchOrCleanup();
              expect(backendMarkers, {'read-side-effect': 'present'});
              expect(
                logs.lines,
                contains(
                  contains('event=storage.secure_storage_read.timed_out'),
                ),
              );

              await expectRetryRefused();
              final readsBeforeSecondInstance = store.reads;
              await expectLater(
                secondPersistence.read().timeout(bound),
                throwsA(isNot(isA<TimeoutException>())),
              );
              expect(store.reads, readsBeforeSecondInstance);

              releaseRead.complete();
              await originalReadReplied.future.timeout(bound);
              if (lateReadError) {
                await readBackoffEntered.future.timeout(bound);
                await expectRetryRefused();
                clock.elapse(readRetryDelay);
                await backendRetryReplied.future.timeout(bound);
              }
              await Future<void>.delayed(Duration.zero);
              expect(backendMarkers, isEmpty);
              expectNoDispatchOrCleanup();

              expect(
                await partition.retryFailedOperation().timeout(bound),
                isTrue,
              );
              if (replace) {
                expectNoDispatchOrCleanup();
                expect(store.record, contains('"user_id":"other"'));
                expect(await partition.retryFailedOperation(), isFalse);
              } else {
                expect(store.writes, 1);
                expect(capabilityBodies, hasLength(1));
                expect(store.clears, hasLength(1));
                expect(
                  container.read(localDataIdentityProvider).isGuest,
                  isTrue,
                );
              }
            } finally {
              if (!releaseRead.isCompleted) releaseRead.complete();
              if (lateReadError && readEntered.isCompleted) {
                await readBackoffEntered.future.timeout(bound);
                clock.elapse(readRetryDelay);
              }
            }
          }

          Future<void> exerciseStorageRecovery() async {
            final retireRetry = path.endsWith('refuses a retired retry');
            final writeError = path.endsWith('after write reply error');
            final verificationError = path.endsWith('after verification error');
            final lateWrite =
                retireWindowsRetry || path.endsWith('during late write');
            final selectionFailure =
                !deadlineProbe &&
                !writeError &&
                !verificationError &&
                !lateWrite;
            final storageError = PlatformException(code: 'storage_unavailable');
            final heldRead = deadlineProbe
                ? 4
                : retireRetry
                ? 2
                : null;

            store.readOverride = () async {
              final snapshot = store.record;
              if ((selectionFailure && store.reads == 1) ||
                  (verificationError && store.reads == 2)) {
                throw storageError;
              }
              if (store.reads == heldRead) {
                readEntered.complete();
                await releaseRead.future;
              }
              return snapshot;
            };
            if (writeError || lateWrite) {
              store.afterWrite = () async {
                if (writeError) throw storageError;
                if (store.writes == 1) {
                  readEntered.complete();
                  await releaseRead.future;
                  if (retireWindowsRetry) throw storageError;
                }
              };
            }

            void expectNoLocalCleanup() {
              expect(engine.erasures, 0);
              expect(stages, isNot(contains('auth_clear')));
              expect(activeData, {account, other});
              expect(closedData, {account, other});
              expect(logoutScopes, isEmpty);
              expect(store.clears, isEmpty);
              expect(container.read(localDataIdentityProvider), account);
            }

            void retireProvider() {
              container.invalidate(syncAuthProvider);
              expect(container.read(syncAuthProvider), isNot(same(service)));
            }

            var settled = false;
            final deletion = container
                .read(settingsSyncControllerProvider)
                .deleteAccount()
                .whenComplete(() {
                  settled = true;
                });
            if (deadlineProbe || lateWrite) {
              try {
                await readEntered.future.timeout(bound);
                if (deadlineAfterRetirement || lateWrite) retireProvider();
                final saved = store.record;
                expect(saved, isNotNull);
                expect(store.writes, 1);
                expect(capabilityBodies, hasLength(lateWrite ? 0 : 1));
                if (deadlineProbe && !deadlineBeforePin) {
                  expect(
                    container
                        .read(localDataPartitionControllerProvider)
                        .isAccountDeletionPending,
                    isTrue,
                  );
                  // Closing the client joins its isolate. With that startup
                  // done, the refusal must settle on the deadline tick.
                  await resendClientReady.future.timeout(bound);
                }
                clock.elapse(
                  InteractionBudgets.storage - const Duration(milliseconds: 1),
                );
                await Future<void>.delayed(Duration.zero);
                expect(settled, isFalse);
                clock.elapse(const Duration(milliseconds: 1));
                await Future<void>.delayed(Duration.zero);
                expect(settled, deadlineProbe);
                if (lateWrite || deadlineAfterRetirement) {
                  expect(await partition.retryFailedOperation(), isFalse);
                }
              } finally {
                if (!releaseRead.isCompleted) {
                  if (!settled && !lateWrite && !deadlineAfterRetirement) {
                    retireProvider();
                  }
                  releaseRead.complete();
                }
              }
              await Future<void>.delayed(Duration.zero);
            }
            expect((await deletion.timeout(bound)).success, isFalse);
            expectNoLocalCleanup();
            expect(authenticatedBodies, isEmpty);
            expect(
              container.read(localDataPartitionAccessProvider),
              LocalDataPartitionAccess.error,
            );

            final original = store.record;
            if (deadlineProbe) {
              expect(capabilityBodies, hasLength(1));
              expect(
                logs.lines,
                contains(
                  contains('event=storage.secure_storage_read.timed_out'),
                ),
              );
              expect(
                logs.lines,
                contains(
                  allOf([
                    contains('event=storage.account_deletion_cutover.failed'),
                    if (!deadlineAfterRetirement) ...[
                      contains('intentState=timed_out'),
                      contains(
                        deadlineBeforePin
                            ? 'step=remote_send'
                            : 'step=pre_send',
                      ),
                    ],
                  ]),
                ),
              );
              if (deadlineAfterRetirement) {
                expect(await partition.retryFailedOperation(), isFalse);
                expect(store.record, original);
                return;
              }
              if (deadlineReplacement) store.replace('owner');
              final retryRecord = store.record;
              expect(await partition.retryFailedOperation(), isTrue);
              if (deadlineReplacement) {
                expect(capabilityBodies, hasLength(1));
                expect(store.record, retryRecord);
                expect(store.writes, 1);
                expectNoLocalCleanup();
                expect(await partition.retryFailedOperation(), isFalse);
                return;
              }
              expect(capabilityBodies, hasLength(deadlineBeforePin ? 1 : 2));
              expect(capabilityBodies.last, capabilityBodies.first);
              expect(store.writes, 1);
            } else if (selectionFailure) {
              expect(store.writes, 0);
              expect(original, isNull);
              expect(capabilityBodies, isEmpty);
              final replacement = path.endsWith('refuses a new record');
              if (replacement) store.replace('owner');
              final retryRecord = store.record;
              final retry = partition.retryFailedOperation();
              if (retireRetry) {
                try {
                  expect(
                    await Future.any([
                      readEntered.future.then((_) => true),
                      retry.then((_) => false),
                    ]).timeout(bound),
                    isTrue,
                  );
                  retireProvider();
                } finally {
                  releaseRead.complete();
                }
              }
              expect(await retry.timeout(bound), isTrue);
              expect(
                logs.lines,
                contains(
                  allOf(
                    contains('event=storage.account_deletion_cutover.failed'),
                    contains(
                      'errorCode=${AppErrorCode.localAccountDeletionPersistenceUnavailable}',
                    ),
                  ),
                ),
              );
              if (replacement || retireRetry) {
                expect(store.writes, 0);
                expect(store.record, retryRecord);
                expect(capabilityBodies, isEmpty);
                expect(await partition.retryFailedOperation(), isFalse);
                expectNoLocalCleanup();
                return;
              }
              expect(store.writes, 1);
              expect(capabilityBodies, hasLength(1));
            } else {
              expect(store.writes, 1);
              expect(original, isNotNull);
              expect(capabilityBodies, isEmpty);
              expect(await partition.retryFailedOperation(), isFalse);
              expect(store.record, original);
              return;
            }

            expect(container.read(localDataIdentityProvider).isGuest, isTrue);
            expect(activeData, {other});
            expect(closedData, {other});
            expect(store.clears, [
              {
                'version': 1,
                'user_id': capabilityBodies.first['user_id'],
                'capability': capabilityBodies.first['deletion_capability'],
              },
            ]);
          }

          Future<void> exercise() async {
            final deletion = container
                .read(settingsSyncControllerProvider)
                .deleteAccount();
            String? pendingRecord;
            if (holdRead) {
              final reachedRead = await Future.any([
                readEntered.future.then((_) => true),
                deletion.then((_) => false),
              ]).timeout(bound);
              expect(reachedRead, isTrue);
              if (retireAfterPending) {
                expect(
                  container
                      .read(localDataPartitionControllerProvider)
                      .isAccountDeletionPending,
                  isTrue,
                );
                pendingRecord = store.record;
                expect(pendingRecord, isNotNull);
                expect(capabilityBodies, hasLength(1));
              }
              if (path.startsWith('delete: provider retires')) {
                container.invalidate(syncAuthProvider);
                expect(container.read(syncAuthProvider), isNot(same(service)));
              } else {
                await auth.setInitialSession(_session('other'));
              }
              releaseRead.complete();
            }
            final result = await deletion.timeout(bound);
            expect(result.success, immediateSuccess);
            if (retireAfterPending) {
              final state = container.read(
                localDataPartitionControllerProvider,
              );
              expect(state.isAccountDeletionPending, isFalse);
              expect(state.status, LocalDataPartitionStatus.error);
              expect(
                container.read(localDataPartitionAccessProvider),
                LocalDataPartitionAccess.error,
              );
              expect(state.activeIdentity, account);
              expect(
                state.errorCode,
                AppErrorCode.localDataWorkAdmissionBlocked,
              );
              expect(await partition.retryFailedOperation(), isFalse);
              expect(store.record, pendingRecord);
              expect(engine.erasures, 0);
              expect(
                () => container
                    .read(localDataWorkAdmissionBarrierProvider)
                    .acquire(account),
                throwsA(isA<LocalDataWorkAdmissionException>()),
              );
            }
            if (fallback && immediateSuccess) {
              expect(authenticatedBodies, capabilityBodies);
              expect(authenticatedBodies, hasLength(1));
            }
            if (authRetired) {
              expect(capabilityBodies, hasLength(2));
              expect(capabilityBodies.last, capabilityBodies.first);
              expect(authenticatedBodies, isEmpty);
            }

            if (paused || unreadable) {
              final attempts = capabilityBodies.length;
              final replacement = path == 'delete: Try again replacement';
              if (replacement) store.replace('owner');
              if (paused && unreadable) readable = false;
              final retryRecord = store.record;
              if (paused) {
                expect(await partition.retryFailedOperation(), isTrue);
              }
              if (replacement) {
                expect(await partition.retryFailedOperation(), isFalse);
                expect(capabilityBodies, hasLength(attempts));
                expect(service.isAccountDeletionPending, isFalse);
              } else if (gatewayFailure) {
                expect(capabilityBodies, hasLength(2));
                expect(
                  container
                      .read(localDataPartitionControllerProvider)
                      .errorCode,
                  AppErrorCode.accountDeletionFailed,
                );
                expect(
                  logs.lines,
                  contains(
                    allOf(
                      contains('event=storage.account_deletion_cutover.failed'),
                      contains(
                        'errorCode=${AppErrorCode.accountDeletionFailed}',
                      ),
                    ),
                  ),
                );
                expect(store.record, retryRecord);
                expect(store.clears, isEmpty);
                expect(activeData, {account, other});
                expect(closedData, {account, other});
                expect(engine.erasures, 0);
                expect(await partition.retryFailedOperation(), isTrue);
                expect(capabilityBodies[2]['retry_hermes_cleanup'], isTrue);
                expect(capabilityBodies, [
                  capabilityBodies.first,
                  {...capabilityBodies.first, 'retry_hermes_cleanup': true},
                  {...capabilityBodies.first, 'retry_hermes_cleanup': true},
                  capabilityBodies.first,
                ]);
              } else if (paused) {
                expect(capabilityBodies, hasLength(attempts));
                readable = true;
                expect(await partition.retryFailedOperation(), isTrue);
                expect(capabilityBodies, hasLength(attempts + 1));
                expect(capabilityBodies.last['retry_hermes_cleanup'], isTrue);
                expect(
                  capabilityBodies.last['deletion_capability'],
                  capabilityBodies.first['deletion_capability'],
                );
              } else {
                // The first pass failed *after* server confirmation.
                expect(stages, isNot(contains('auth_clear')));
                expect(activeData, {account, other});
                expect(closedData, {account, other});
                expect(
                  await accountStorage.read('sync_encryption_salt'),
                  'owner-salt',
                );
                readable = true;
                expect(await partition.retryFailedOperation(), isTrue);
                expect(capabilityBodies, hasLength(attempts));
              }
            }

            final succeeds = immediateSuccess || unreadable || gatewayFailure;
            expect(store.writes, 1);
            expect(disk[otherSalt], 'other-salt');
            if (succeeds) {
              expect(activeData, {other});
              expect(closedData, {other});
              expect(container.read(localDataIdentityProvider).isGuest, isTrue);
              expect(store.clears, [
                if (!confirmedAbsent)
                  {
                    'version': 1,
                    'user_id': capabilityBodies.first['user_id'],
                    'capability': capabilityBodies.first['deletion_capability'],
                  },
              ]);
            } else {
              expect(activeData, {account, other});
              expect(closedData, {account, other});
              expect(store.clears, isEmpty);
              expect(logoutScopes, isEmpty);
              expect(container.read(localDataIdentityProvider), account);
              if (!path.endsWith('before data erase')) {
                expect(stages, isNot(contains('auth_clear')));
                expect(
                  await accountStorage.read('sync_encryption_salt'),
                  'owner-salt',
                );
              }
              expect(
                capabilityBodies,
                hasLength(initial || (holdRead && !retireAfterPending) ? 0 : 1),
              );
              if (initial || automatic || paused || fallback) {
                expect(engine.erasures, 0);
              }
              expect(authenticatedBodies, isEmpty);
            }

            if (holdRead) {
              expect(
                logs.lines,
                contains(
                  contains('event=storage.account_deletion_cutover.failed'),
                ),
              );
            } else if (!succeeds || unreadable) {
              final intentState = unreadable
                  ? 'unreadable'
                  : path.endsWith('withdrawal')
                  ? 'absent'
                  : path.endsWith('other owner') ||
                        path.endsWith('before data erase')
                  ? 'other_account'
                  : 'replaced';
              expect(
                logs.lines,
                contains(
                  allOf(
                    contains('event=storage.account_deletion_cutover.failed'),
                    contains('intentState=$intentState'),
                  ),
                ),
              );
            }
          }

          await http.runWithClient(
            () => runZoned(
              selectionDeadline
                  ? exerciseSelectionDeadline
                  : storageLifetime
                  ? exerciseStorageLifetime
                  : storageProbe
                  ? exerciseStorageRecovery
                  : exercise,
              zoneSpecification: ZoneSpecification(
                runUnary: <R, T>(self, parent, zone, callback, argument) {
                  // An isolate announces itself by sending its command port.
                  if (argument is SendPort &&
                      clientIsolates.add(argument) &&
                      clientIsolates.length == 2) {
                    resendClientReady.complete();
                  }
                  return parent.runUnary(zone, callback, argument);
                },
                createTimer: (self, parent, zone, delay, callback) {
                  if (lateReadError && delay == readRetryDelay) {
                    return clock.timer(delay, zone.bindCallback(callback));
                  }
                  if (storageProbe && delay == InteractionBudgets.storage) {
                    return clock.timer(delay, zone.bindCallback(callback));
                  }
                  return parent.createTimer(
                    zone,
                    // The server's retry delay is skipped; a wait added once
                    // the deadline read is held is not.
                    (automatic || gatewayFailure) &&
                            !(deadlineProbe && readEntered.isCompleted) &&
                            delay == const Duration(seconds: 1)
                        ? Duration.zero
                        : delay,
                    callback,
                  );
                },
              ),
            ),
            () => MockClient((request) async {
              expect(request.method, 'POST');
              expect(request.url.path, '/functions/v1/delete-user');
              capabilityBodies.add(
                jsonDecode(request.body) as Map<String, dynamic>,
              );
              if (capabilityBodies.length == 1) {
                if (automatic) {
                  if (authRetired) {
                    await auth.signOut(scope: SignOutScope.local);
                    expect(auth.currentUser, isNull);
                  } else if (!retireAfterPending && !deadlineProbe) {
                    store.replace('owner');
                  }
                  return _deletionReply(202, {
                    'pending': true,
                    'retry_after_seconds': 1,
                  });
                }
                if (paused) return _deletionReply(202, exhausted);
                if (fallback) {
                  if (path.endsWith('replacement')) store.replace('owner');
                  return _deletionReply(401, {'error': 'valid_jwt_required'});
                }
                if (authClearRefused) store.replace('owner');
                if (confirmedAbsent) store.record = null;
                if (unreadable) readable = false;
              }
              if (gatewayFailure) {
                switch (capabilityBodies.length) {
                  case 2:
                    return _deletionReply(502, {'error': 'bad_gateway'});
                  case 3:
                    if (capabilityBodies.last['retry_hermes_cleanup'] != true) {
                      return _deletionReply(202, exhausted);
                    }
                    return _deletionReply(202, {
                      'pending': true,
                      'retry_after_seconds': 1,
                    });
                }
              }
              return _deletionReply(200, completed);
            }),
          );
          return;
        }
        if (path == 'deletion') {
          await container
              .read(localDataSyncConfirmationProvider.notifier)
              .confirm(account);
          final observer = container.listen(
            hermesPreviewRegistrationProvider,
            (_, _) {},
          );
          addTearDown(observer.close);
          engine.releaseClose!.complete();
          engine.releaseErasure!.complete();
          final hooks = container.read(localDataPartitionHooksProvider);
          when(
            () => hooks.eraseActiveAccountData(account),
          ).thenAnswer((_) async {});
          when(
            () => hooks.eraseClosedAccountDatabase(account),
          ).thenAnswer((_) async {});
          final service = container.read(syncAuthProvider);
          final deletion = http.runWithClient(
            service.deleteAccount,
            () => MockClient((request) async {
              expect(request.method, 'POST');
              expect(request.url.path, '/functions/v1/delete-user');
              previewPlatform.order.add('remote deletion');
              return http.Response(
                '{"success":true,"status":"completed"}',
                200,
                headers: {'content-type': 'application/json'},
              );
            }),
          );
          const bound = Duration(seconds: 30);
          final reachedLogout = await Future.any([
            logoutEntered.future.then((_) => true),
            deletion.then((_) => false),
          ]).timeout(bound);
          if (!reachedLogout) {
            fail(
              'Deletion finished before logout with ${(await deletion).errorCode}',
            );
          }
          expect(
            previewPlatform.order,
            containsAllInOrder(['scoped close', 'remote deletion', 'logout']),
          );
          releaseLogout.complete();
          await vetoEntered.future.timeout(bound);
          expect((await deletion.timeout(bound)).success, isTrue);
          expect(previewPlatform.releaseClose.isCompleted, isFalse);
          expect(terminalWritten.isCompleted, isFalse);
          releaseVeto.complete();
          await terminalWritten.future.timeout(bound);
          expect(await marker.readAsBytes(), utf8.encode('on\nterminal\n'));
          expect(
            logs.lines.join('\n'),
            isNot(contains('stage=local_departure_release')),
          );
          return;
        }
        final storage = container.read(secureStorageProvider);
        final accountDb = container.read(databaseProvider);
        final statusSubscription = container.listen(
          subscriptionStatusProvider,
          (_, _) {},
        );
        final cachedSubscription = container.listen(
          cachedSubscriptionProvider,
          (_, _) {},
        );
        addTearDown(statusSubscription.close);
        addTearDown(cachedSubscription.close);
        expect(syncTransport.auth, same(auth));
        final lifecycleSubscription = container.listen(
          subscriptionAuthLifecycleProvider,
          (_, _) {},
        );
        addTearDown(lifecycleSubscription.close);
        final initialAuth = container.read(supabaseAuthStateProvider.future);
        await auth.setInitialSession(_session());
        await initialAuth.timeout(const Duration(seconds: 30));
        await container.pump();
        await revenueCat.onAuthStateChange(
          AuthState(AuthChangeEvent.initialSession, auth.currentSession),
        );
        revenueCat.handleCustomerInfoUpdate(
          BillingCustomer(
            activeEntitlements: {
              RevenueCatService.proEntitlementId: const BillingEntitlement(
                productIdentifier: RevenueCatService.proAndroidSubscriptionId,
                productPlanIdentifier:
                    RevenueCatService.proAndroidMonthlyPlanId,
                store: BillingStore.playStore,
                storeName: 'playStore',
                isActive: true,
                willRenew: true,
                isSandbox: false,
                originalPurchaseDate: '2026-01-01T00:00:00.000Z',
                expirationDate: '2099-01-01T00:00:00.000Z',
              ),
            },
            originalAppUserId: 'owner',
            requestDate: '2090-01-01T00:00:00.000Z',
          ),
        );
        expect(revenueCat.isPro, isTrue, reason: 'seed row #53 entitlement');
        final statusBefore = statusGeneration;
        final cachedBefore = cachedGeneration;
        final subscriptionOwner = container.read(
          subscriptionSyncServiceProvider,
        );
        await subscriptionOwner.subscribeToRealtimeUpdates();
        await accountDb.customStatement(
          "INSERT INTO subscription_cache (user_id, status) VALUES ('owner', 'active')",
        );
        expect(
          await accountDb.select(accountDb.subscriptionCache).get(),
          hasLength(1),
        );
        await accountDb
            .into(accountDb.agentTraceRecords)
            .insert(
              AgentTraceRecordsCompanion.insert(
                runId: 'departing-run',
                seq: 1,
                at: DateTime.utc(2026),
                elapsedMs: 0,
                kind: 'test',
                bytes: 2,
                json: '{}',
              ),
            );
        accountDb.addPrivateTraceCleanupHook(
          (_, _) => stages.add('traces:invalidated'),
        );
        accountDb.addBeforeCloseHook(() async {
          expect(
            await accountDb.select(accountDb.agentTraceRecords).get(),
            isEmpty,
            reason: 'row #26 deletes rows before closing the account database',
          );
          expect(
            await accountDb.select(accountDb.subscriptionCache).get(),
            isEmpty,
            reason: 'row #52 erases the departing cache sentinel',
          );
          stages.add('traces:erased');
          expect(departingSync.isWiping, isTrue, reason: 'row #20');
          expect(syncTransport.activeChannels, isEmpty, reason: 'row #21');
          stages.add('database:closing');
        });
        const platformSecrets = DeviceKeyStore.platformStorage;
        final prefix = 'unboundchat.${account.namespace}.';
        final erasedE2e = [
          '${prefix}e2e_device_keys_v1',
          '${prefix}e2e_v1.binding.state',
          '${prefix}e2e_gateways_v1',
        ];
        for (final key in erasedE2e) {
          await platformSecrets.write(key: key, value: 'private-sentinel');
        }
        final tombstone = '${prefix}e2e_v1.retired.state';
        await platformSecrets.write(
          key: tombstone,
          value: '{"v":1,"retired":true}',
        );
        final otherPrefix =
            'unboundchat.${LocalDataIdentity.authenticated('another').namespace}.';
        final otherE2e = [
          '${otherPrefix}e2e_device_keys_v1',
          '${otherPrefix}e2e_v1.binding.state',
          '${otherPrefix}e2e_gateways_v1',
          'e2e_device_keys_v1',
          'unboundchat.guest.e2e_v1.binding.state',
          'unboundchat.guest.e2e_gateways_v1',
        ];
        for (final key in otherE2e) {
          await platformSecrets.write(key: key, value: 'retained');
        }
        final oldProtocolHandle = SecureProtocolStore(
          identity: account,
          binding: 'gw-departure',
          requireCurrent: () {},
        );
        final preferences = await SharedPreferences.getInstance();
        final visited =
            <LocalDataIdentity, SharedPreferencesBrowserVisitedSiteStore>{};
        for (final identity in [
          account,
          const LocalDataIdentity.guest(),
          LocalDataIdentity.authenticated('another'),
        ]) {
          visited[identity] = SharedPreferencesBrowserVisitedSiteStore(
            identity: identity,
            preferences: () async => preferences,
          );
          await visited[identity]!.remember('sentinel.example');
        }
        final browser = container.read(agentBrowserSessionServiceProvider);
        final opened = await browser.openUrl(
          runId: 1,
          url: 'https://example.com',
        );
        expect(opened.isSuccess, isTrue);
        await persistence.setItem(
          key: 'supabase.auth.token-code-verifier',
          value: 'synthetic-verifier',
        );
        const keys = [
          'sync_enabled',
          'sync_encryption_salt',
          'sync_pending_encryption_identity',
          'sync_key_material_v2',
          'sync_derived_key',
          'sync_key_salt',
        ];
        for (final key in keys) {
          await storage.write(key, 'synthetic');
        }
        await storage.write(
          'sync_key_material_v2',
          jsonEncode({
            'version': 3,
            'kdf': 'ARGON2ID',
            'current_key': base64Encode(List<int>.filled(32, 7)),
            'salt': base64Encode(List<int>.filled(32, 9)),
            'memory_kib': 19456,
            'iterations': 2,
            'parallelism': 1,
            'key_length': 32,
          }),
        );
        final encryptionBefore = container.read(
          syncEncryptionProvider.notifier,
        );
        await encryptionBefore.tryRestoreKey();
        expect(encryptionBefore.isInitialized, isTrue);
        final untouched = <String, String>{};
        for (final identity in [
          const LocalDataIdentity.guest(),
          LocalDataIdentity.authenticated('another'),
        ]) {
          final other = accountStorage(disk, identity);
          for (final key in keys) {
            await other.write(key, 'retained');
            untouched[other.physicalKeyForTesting(key)] = 'retained';
          }
        }
        container.read(backupServiceProvider);
        container.read(chatStreamingServiceProvider);
        container.read(agentOrchestratorServiceProvider);
        departingSync = container.read(syncServiceProvider);
        expect(await departingSync.subscribeToRealtimeUpdates(), isTrue);
        expect(syncTransport.activeChannels, isNotEmpty);
        syncTransport.removalEntered = Completer<void>();
        syncTransport.releaseRemoval = Completer<void>();
        syncTransport.heldChannelPrefix = 'profile_changes_';
        final transactionEntered = Completer<void>();
        final releaseTransaction = Completer<void>();
        addTearDown(() {
          if (!releaseTransaction.isCompleted) releaseTransaction.complete();
        });
        final transaction = accountDb.transaction(() async {
          transactionEntered.complete();
          await releaseTransaction.future;
        });
        await transactionEntered.future;
        final activeSync = departingSync.forceResync();
        await container.pump();
        expect(departingSync.isSyncing, isTrue);
        holdWrite = true;
        final pendingKeyWrite = encryptionBefore.initializeWithPassphrase(
          'synthetic-passphrase',
          Uint8List.fromList(List.filled(32, 9)),
        );
        await writeEntered.future.timeout(const Duration(seconds: 60));
        final service = container.read(syncAuthProvider);
        final previewObserver = container.listen(
          hermesPreviewRegistrationProvider,
          (_, _) {},
        );
        addTearDown(previewObserver.close);
        if (distribution != null) {
          expect(container.read(hermesRelayClientProvider), isNotNull);
          final relay = container.listen(hermesRelaySessionProvider, (_, _) {});
          addTearDown(relay.close);
          await discoveryEntered.future.timeout(const Duration(seconds: 10));
        }
        final erasureOwner = container.read(
          departedAccountErasureLedgerProvider,
        );
        final retired = Completer<void>();
        final stream = service.authStateStream.listen(
          (_) {},
          onDone: retired.complete,
        );
        addTearDown(stream.cancel);
        final controller = container.read(
          localDataPartitionControllerProvider.notifier,
        );
        container
            .read(authDepartureCoordinatorProvider)
            .followAuthenticatedIdentity(controller, auth);
        final backupLifecycle = container.read(
          backupPartitionLifecycleProvider,
        );
        final backupLease = backupLifecycle.begin(account)!;
        final exportLease = container
            .read(localDataExportOperationBarrierProvider)
            .begin();
        final admitted = container
            .read(localDataWorkAdmissionBarrierProvider)
            .acquire(account);
        addTearDown(admitted.release);
        final admissionClosed = Completer<void>();
        var guestSwitches = 0;
        final guestReady = Completer<void>();
        final subscription = container.listen(
          localDataPartitionControllerProvider,
          (_, next) {
            if (!next.isReady &&
                next.activeIdentity == account &&
                next.targetIdentity?.isGuest == true) {
              guestSwitches++;
              stages.add('admission:closed');
              if (!admissionClosed.isCompleted) admissionClosed.complete();
            }
            if (next.isReady &&
                next.activeIdentity.isGuest &&
                !guestReady.isCompleted) {
              stages.add('guest:ready');
              guestReady.complete();
            }
          },
        );
        addTearDown(subscription.close);
        // Attach the error expectation immediately: the held /logout response
        // guarantees invalidation precedes the departure continuation.
        addTearDown(() {
          admitted.release();
          backupLifecycle.complete(backupLease);
          exportLease.release();
          for (final release in [
            releaseTransaction,
            releaseWrite,
            releaseLogout,
            engine.releaseClose!,
            engine.releaseErasure!,
            syncTransport.releaseRemoval!,
          ]) {
            if (!release.isCompleted) release.complete();
          }
        });
        var finished = false;
        final departure = expectLater(
          _depart(service, path).then((_) {
            finished = true;
          }),
          completes,
        );
        final checksPreviewClose =
            path == 'device' || path == 'global' || path == 'wiped';
        await logoutEntered.future.timeout(const Duration(seconds: 30));
        if (checksPreviewClose) {
          final order = previewPlatform.order;
          expect(order, contains('scoped close'));
          expect(
            order.indexOf('scoped close'),
            lessThan(order.indexOf('logout')),
          );
          expect(previewPlatform.releaseClose.isCompleted, isFalse);
        }
        if (distribution != null) expect(releaseDiscovery.isCompleted, isFalse);

        await admissionClosed.future.timeout(const Duration(seconds: 30));
        expect(stages, [
          'admission:closed',
        ], reason: 'row #12 drains admitted work');
        admitted.release();
        await backupsEntered.future.timeout(const Duration(seconds: 30));
        expect(
          backupLifecycle.begin(account),
          isNull,
          reason: 'row #16 fences backup admission',
        );
        expect(stages, isNot(contains('sync:entered')));
        backupLifecycle.complete(backupLease);
        await backupsDone.future.timeout(const Duration(seconds: 30));
        expect(
          stages,
          isNot(contains('sync:entered')),
          reason: 'row #18 joins export lease',
        );
        exportLease.release();
        await syncTransport.removalEntered.future.timeout(
          const Duration(seconds: 30),
        );
        expect(
          departingSync.isWiping,
          isTrue,
          reason: 'row #20 closes sync admission',
        );
        verify(() => attachments.setWiping(true)).called(1);
        expect(
          (await departingSync.sync()).success,
          isFalse,
          reason: 'row #20 rejects new sync',
        );
        expect(
          stages,
          isNot(contains('database:entered')),
          reason: 'row #21 joins realtime unsubscribe',
        );
        expect(
          revenueCat.isPro,
          isFalse,
          reason: 'row #53 immediate entitlement fence',
        );
        syncTransport.releaseRemoval!.complete();
        await container.pump();
        expect(
          stages,
          isNot(contains('sync:done')),
          reason: 'row #22 joins held database work',
        );
        releaseTransaction.complete();
        await transaction;
        await activeSync;
        await engine.closeEntered.future.timeout(const Duration(seconds: 30));
        expect(engine.erasures, 0, reason: 'row #9 joins browser closes');
        expect(finished, isFalse);
        engine.releaseClose!.complete();
        await Future.any([
          engine.erasureEntered.future,
          guestReady.future,
        ]).timeout(const Duration(seconds: 30));
        final erasuresBeforeGuest = engine.erasures;
        final readyBeforeErasure = container
            .read(localDataPartitionControllerProvider)
            .isReady;
        engine.releaseErasure!.complete();
        await guestReady.future.timeout(const Duration(seconds: 30));
        await vetoEntered.future.timeout(const Duration(seconds: 30));
        final guestLease = container
            .read(localDataWorkAdmissionBarrierProvider)
            .acquire(const LocalDataIdentity.guest());
        guestLease.release();
        expect(
          container.read(databaseProvider).localDataIdentity.isGuest,
          isTrue,
        );
        final domainsAtGuest = Set.of(engine.domains);
        await retired.future.timeout(const Duration(seconds: 30));
        expect(deletes, 0);
        verify(() => streams.cancelAllSessionsAndWait()).called(1);
        verify(() => runs.cancelAllRunsAndWait()).called(1);
        verify(() => scheduler.unbindActiveIdentity()).called(1);
        verify(() => scheduler.rebindActiveIdentity()).called(1);
        verify(() => backup.protectCommittedMediaRestore()).called(1);
        verify(() => backup.recoverPendingRestore()).called(1);
        expect(container.read(syncAuthProvider), isNot(same(service)));
        expect(
          container.read(departedAccountErasureLedgerProvider),
          same(erasureOwner),
          reason: 'fix 3: the pending-erasure owner outlives the rebuild',
        );
        expect(
          container.read(secureStorageProvider).localDataIdentity.isGuest,
          isTrue,
        );
        expect(
          auth.currentSession,
          isNull,
          reason: 'row #45 before HTTP completion',
        );
        expect(
          await persistence.getItem(key: 'supabase.auth.token-code-verifier'),
          isNull,
          reason: 'row #46 removes canonical PKCE storage',
        );
        expect(engine.closedSessions, [opened.sessionId], reason: 'row #9');
        expect(await visited[account]!.hosts(), isEmpty, reason: 'row #11');
        for (final identity in visited.keys.where((id) => id != account)) {
          expect(await visited[identity]!.hosts(), ['sentinel.example']);
        }
        // The Guest switch only quiesces. An explicit departure
        // erases after its switch finished; the server-driven ones never do.
        for (final key in erasedE2e) {
          expect(
            await platformSecrets.read(key: key),
            'private-sentinel',
            reason: 'the partition switch never erases device keys',
          );
        }
        expect(
          await platformSecrets.read(key: tombstone),
          '{"v":1,"retired":true}',
        );
        for (final key in otherE2e) {
          expect(await platformSecrets.read(key: key), 'retained');
        }
        expect(
          guestSwitches,
          1,
          reason: 'rows #12–41 run one departing switch',
        );
        expect(stages, [
          'admission:closed',
          'streams:entered',
          'streams:done',
          'runs:entered',
          'runs:done',
          'backups:entered',
          'backups:done',
          'sync:entered',
          'sync:done',
          'browser_close:entered',
          'browser_close:done',
          'browser_erase:entered',
          'browser_erase:done',
          'database:entered',
          'traces:invalidated',
          'traces:erased',
          'database:closing',
          'database:done',
          'rebuild:entered',
          'closed:released',
          'graph:invalidated',
          'guest:recovered',
          'rebuild:done',
          'guest:ready',
        ]);
        releaseLogout.complete();
        await container.pump();
        final finishedBeforeWriteSettled = finished;
        final keyDeletesBeforeWriteSettled = keyDeletes;
        releaseWrite.complete();
        await pendingKeyWrite;
        await departure;
        if (path == 'device' || path == 'wiped') {
          expect(
            logs.lines.join('\n'),
            isNot(contains('stage=local_departure_release')),
          );
        }
        if (!testsRetiredFacade) {
          await container.pump();
          expect(terminalWritten.isCompleted, isFalse);
          expect(previewPlatform.releaseClose.isCompleted, isFalse);
          if (path == 'revoked') {
            expect(previewPlatform.order, contains('legacy clear'));
            expect(previewPlatform.order, isNot(contains('scoped close')));
          }
          releaseVeto.complete();
          await terminalWritten.future.timeout(const Duration(seconds: 30));
          expect(await marker.readAsBytes(), utf8.encode('on\nterminal\n'));
        }
        // Sign out and Sign out everywhere erase A's E2E records once their
        // switch finished. A session revoked from another device or a cloud
        // wiped from another device keeps them.
        final explicit = path == 'device' || path == 'global';
        for (final key in erasedE2e) {
          expect(
            await platformSecrets.read(key: key),
            explicit ? isNull : 'private-sentinel',
            reason: explicit ? 'rows #31–32' : 'Q61: $path keeps the keys',
          );
        }
        expect(
          await platformSecrets.read(key: tombstone),
          '{"v":1,"retired":true}',
        );
        for (final key in otherE2e) {
          expect(await platformSecrets.read(key: key), 'retained');
        }
        if (explicit) {
          // The erasure fences every retained handle of the departed account.
          await expectLater(
            oldProtocolHandle.transaction(
              (state) async => state['stale'] = true,
            ),
            throwsA(isA<Exception>()),
          );
        }
        for (final key in [
          'sync_key_material_v2',
          'sync_derived_key',
          'sync_key_salt',
        ]) {
          expect(
            await storage.read(key),
            isNull,
            reason:
                'row #57 key absence after admitted write and departure settle',
          );
        }
        expect(
          finishedBeforeWriteSettled,
          isFalse,
          reason: 'row #57 joins admitted key write',
        );
        expect(
          keyDeletesBeforeWriteSettled,
          0,
          reason: 'row #57 shares encryption mutation serializer',
        );
        expect(logoutScopes, [
          if (path == 'global') 'global',
          'local',
        ], reason: 'row #48');
        expect(
          billing.calls,
          contains('logout'),
          reason: 'row #53 anonymous unlink',
        );
        expect(billing.identity, startsWith(r'$RCAnonymousID:'));
        expect(statusGeneration, greaterThan(statusBefore), reason: 'row #54');
        expect(cachedGeneration, greaterThan(cachedBefore), reason: 'row #54');
        expect(
          syncTransport.activeChannels.values,
          isNot(contains('user_subscriptions:owner')),
          reason: 'row #51',
        );
        expect(
          syncTransport.removedChannels,
          contains('user_subscriptions:owner'),
        );
        expect(erasuresBeforeGuest, 1, reason: 'erase before publishing Guest');
        expect(readyBeforeErasure, isFalse);
        expect(domainsAtGuest, isEmpty);
        expect(engine.erasures, 1);
        expect(
          await activateAuthLocalDataIdentity(
            container.read,
            null,
            isCurrent: () => true,
          ),
          isTrue,
        );
        expect(engine.erasures, 1, reason: 'Guest to Guest is a no-op');
        expect(deletes, keys.length);
        expect(disk, untouched);
        for (final key in keys) {
          expect(await storage.read(key), isNull, reason: 'account $key');
        }
        expect(
          logs.lines.join('\n'),
          allOf(
            contains(
              'event=sync.${path == 'wiped' ? 'cloud_account' : 'auth_session'}.ok',
            ),
            isNot(contains('UnmountedRefException')),
          ),
        );
        if (distribution != null) {
          expect(google.calls, isEmpty);
          expect(previewPlatform.releaseClose.isCompleted, isFalse);
        }
        // A real SDK sign-in drives the same follower back to the account. Its
        // rebuilt encryption service must find neither the v2 nor legacy key.
        engine.domains.add('guest-login.example');
        final accountReady = Completer<void>();
        var erasuresAtAccount = 0;
        var domainsAtAccount = <String>{};
        final accountSubscription = container.listen(
          localDataPartitionControllerProvider,
          (_, next) {
            if (next.isReady &&
                next.activeIdentity == account &&
                !accountReady.isCompleted) {
              erasuresAtAccount = engine.erasures;
              domainsAtAccount = Set.of(engine.domains);
              accountReady.complete();
            }
          },
        );
        addTearDown(accountSubscription.close);
        await auth.setInitialSession(_session());
        await accountReady.future.timeout(const Duration(seconds: 30));
        expect(erasuresAtAccount, 2, reason: 'erase before account is ready');
        expect(domainsAtAccount, isEmpty, reason: 'Guest cookies are gone');
        final encryption = container.read(syncEncryptionProvider.notifier);
        expect(
          await encryption.tryRestoreKey(),
          SyncKeyRestoreOutcome.materialAbsent,
        );
        expect(encryption.isInitialized, isFalse);
        expect(await container.read(syncAuthProvider).isSyncEnabled(), isFalse);
        expect(
          engine.erasures,
          2,
          reason: 'Guest to account erases exactly once',
        );
        engine.domains.add('another-login.example');
        final nextAccount = LocalDataIdentity.authenticated('another');
        final followerSwitch = controller.switchTo(nextAccount);
        final activation = activateAuthLocalDataIdentity(
          container.read,
          'another',
          isCurrent: () => true,
        );
        expect((await followerSwitch).isReady, isTrue);
        expect(await activation, isTrue);
        expect(engine.erasures, 3, reason: 'A to B erases exactly once');
        expect(engine.domains, isEmpty);
        expect(
          await activateAuthLocalDataIdentity(
            container.read,
            'another',
            isCurrent: () => true,
          ),
          isTrue,
        );
        expect(engine.erasures, 3, reason: 'B to B is a no-op');
      },
    );
  }
}
