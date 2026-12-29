// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/app.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/config/theme_preference_format.dart';
import 'package:unboundchat/core/config/theme_provider.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/navigation/notification_route_admission.dart';
import 'package:unboundchat/core/network/http_client_factory.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_user_footer.dart';
import 'package:unboundchat/features/e2e/data/add_code_provider.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/auth_method_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_settings_screen.dart';
import 'package:unboundchat/features/tasks/data/tasks_providers.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/agent/agent_reminder_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/shared/providers/google_auth_capabilities_provider.dart';
import 'package:unboundchat/shared/providers/pending_identity_action.dart';
import 'package:unboundchat/shared/widgets/open_rail/sync_dot.dart';

import 'fake_departure_auth.dart';
import 'fake_google_sign_in_port.dart';
import 'fake_supabase_adapter.dart';
import 'fake_sync_server.dart';
import 'memory_identity_persistence.dart';
import 'password_recovery_sdk_fixture.dart' show RecoverySdkSecrets;
import 'recording_browser_profile_engine.dart';
import 's7_retention_fixture.dart' show s7Account, s7AccountId, s7Guest;
import 'service_failure_logs.dart';

/// Runs the production Guest CTA against a tombstoned account and SDK transport.
void testGuestWipeSignIn({
  required String method,
  required String grant,
  required String Function(AppLocalizationsEn) authError,
  required String eventId,
  required Future<bool Function(Map<String, dynamic>)> Function(
    WidgetTester tester,
  )
  credentialMatcher,
  required Future<Finder?> Function(
    WidgetTester tester,
    AppLocalizationsEn l10n,
  )
  signIn,
  FakeGoogleSignInPort Function()? googlePort,
  List<Override> overrides = const [],
}) {
  for (final offerReset in [true, false]) {
    testWidgets(
      offerReset
          ? 'Guest $method sign-in to a wiped account returns to the stopped row'
          : 'Guest $method sign-in to a wiped account keeps the existing error',
      (tester) async {
        final logs = captureServiceFailureLogs();
        final l10n = AppLocalizationsEn();
        final session = _session();
        final google = googlePort?.call();
        if (google != null) addTearDown(google.events.close);
        final matchesCredentials = await credentialMatcher(tester);
        final logoutScopes = <String?>[];
        var exchanges = 0;
        await tester.runAsync(() async {
          SharedPreferences.setMockInitialValues({});
          AndroidFlutterLocalNotificationsPlugin.registerWith();
          final storage = SecureSupabaseAuthStorage(
            legacySessionKey: 'guest-wipe-sign-in-fixture',
            secretStore: RecoverySdkSecrets(),
          );
          await Supabase.initialize(
            url: 'https://fixture.invalid',
            publishableKey: 'fixture',
            authOptions: FlutterAuthClientOptions(
              autoRefreshToken: false,
              detectSessionInUri: false,
              localStorage: storage,
              pkceAsyncStorage: storage,
            ),
            httpClient: MockClient((request) async {
              switch (request.url.path) {
                case '/auth/v1/token':
                  final body = jsonDecode(request.body) as Map<String, dynamic>;
                  if (request.url.queryParameters['grant_type'] != grant ||
                      !matchesCredentials(body)) {
                    return http.Response('{}', 400);
                  }
                  exchanges++;
                  return http.Response(
                    jsonEncode(session.toJson()),
                    200,
                    headers: {'content-type': 'application/json'},
                  );
                case '/auth/v1/logout':
                  logoutScopes.add(request.url.queryParameters['scope']);
                  return http.Response('{}', 200);
                default:
                  return http.Response('{}', 503);
              }
            }),
          );
        });
        addTearDown(() => Supabase.instance.dispose());

        final fixture = await _prepareApp(
          tester,
          session,
          offerReset: offerReset,
          google: google,
          overrides: overrides,
        );
        final container = fixture.container;
        await tester.runAsync(() async {
          await fixture.applyBuild434Tombstone();
          expect(
            await container
                .read(syncAuthProvider)
                .ensureCurrentResetGeneration(),
            isFalse,
          );
        });
        expect(logoutScopes, ['local']);
        final stoppedRow = find.text(l10n.syncStoppedForAccount);
        final error = find.text(authError(l10n));
        await _mountApp(tester, fixture);
        try {
          await _openSyncSettings(tester);
          expect(stoppedRow, offerReset ? findsOneWidget : findsNothing);
          await tester.tap(find.text(l10n.signInToSync).hitTestable());
          await guestWipeFrames(tester);
          expect(find.byType(AuthMethodScreen), findsOneWidget);

          final form = await signIn(tester, l10n);
          await _advanceUntil(tester, () => logoutScopes.length == 2);
          await guestWipeFrames(tester);

          expect(exchanges, 1);
          expect(logoutScopes, ['local', 'local']);
          expect(fixture.client.auth.currentUser, isNull);
          expect(
            container.read(localDataPartitionControllerProvider).isReady,
            isTrue,
          );
          expect(container.read(localDataIdentityProvider), s7Guest);
          expect(
            container
                .read(authDepartureCoordinatorProvider)
                .isAccountReplacementActive,
            isFalse,
          );
          expect(
            logs.any(
              (line) =>
                  line.contains('event=$eventId ') ||
                  line.endsWith('event=$eventId'),
            ),
            isTrue,
          );
          expect(find.text(l10n.syncError), findsNothing);
          expect(find.text(l10n.retry), findsNothing);
          if (offerReset) {
            expect(error, findsNothing);
            if (form != null) expect(form, findsNothing);
            expect(
              find.byType(AuthMethodScreen, skipOffstage: false),
              findsNothing,
            );
            expect(find.byType(SyncSettingsScreen), findsOneWidget);
            expect(stoppedRow, findsOneWidget);
            expect(container.read(pendingIdentityActionProvider), isNull);
          } else {
            expect(error, findsOneWidget);
            if (form != null) expect(form, findsOneWidget);
            expect(
              find.byType(AuthMethodScreen, skipOffstage: false),
              findsOneWidget,
            );
            expect(stoppedRow, findsNothing);
          }
        } finally {
          await _unmountApp(tester, fixture);
        }
      },
      timeout: const Timeout(Duration(seconds: 45)),
    );
  }
}

Session _session() {
  final payload = base64UrlEncode(utf8.encode(jsonEncode({'exp': 4102444800})));
  return Session(
    accessToken: 'fixture.$payload.fixture',
    refreshToken: 'fixture',
    tokenType: 'bearer',
    user: const User(
      id: s7AccountId,
      appMetadata: {},
      userMetadata: {},
      aud: 'authenticated',
      createdAt: '',
    ),
  );
}

Future<_GuestWipeFixture> _prepareApp(
  WidgetTester tester,
  Session session, {
  required bool offerReset,
  required FakeGoogleSignInPort? google,
  required List<Override> overrides,
}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  PlatformUI.debugIsDesktopOverride = false;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  for (final channel in const [
    MethodChannel('dev.fluttercommunity.plus/charging'),
    MethodChannel('dev.fluttercommunity.plus/connectivity_status'),
    MethodChannel('dexterous.com/flutter/local_notifications'),
  ]) {
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => switch (call.method) {
        'initialize' => true,
        'getNotificationAppLaunchDetails' => {'notificationLaunchedApp': false},
        'pendingNotificationRequests' => <Object>[],
        _ => null,
      },
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }
  const mediaChannel = MethodChannel(
    'com.marko.unboundchat/hermes_media_export',
  );
  messenger.setMockMethodCallHandler(mediaChannel, (call) async {
    final arguments = (call.arguments as Map<Object?, Object?>);
    return switch (call.method) {
      'bindOwner' => {
        ...arguments,
        'session': '11111111-1111-4111-8111-111111111111',
        'canSave': false,
        'canShare': false,
        'canView': false,
      },
      'quiescePartition' || 'closeOwner' => {...arguments, 'settled': true},
      _ => throw MissingPluginException(call.method),
    };
  });
  addTearDown(() => messenger.setMockMethodCallHandler(mediaChannel, null));
  addTearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
  return (await tester.runAsync(() async {
    final sdkAuth = Supabase.instance.client.auth;
    await sdkAuth.setInitialSession(jsonEncode(session.toJson()));
    final fixture = await _GuestWipeFixture.start(
      sdkAuth: sdkAuth,
      google: google,
      preferences: {
        'onboarding_completed': true,
        ThemePreferenceFormat.key: 'dark',
      },
      overrides: [
        httpClientFactoryProvider.overrideWithValue(
          ([options]) => Dio(options)
            ..interceptors.add(
              InterceptorsWrapper(
                onRequest: (options, handler) => handler.resolve(
                  Response<Object?>(requestOptions: options, statusCode: 503),
                ),
              ),
            ),
        ),
        // Offline widget engine has no Android push or inbound pairing.
        hermesAndroidFcmBridgeProvider.overrideWithValue(null),
        hermesRelayClientProvider.overrideWithValue(null),
        addCodeRecoveryProvider.overrideWithValue(null),
        asyncOpenRouterServiceProvider.overrideWith((_) async => null),
        if (google != null) googleSignInPortProvider.overrideWithValue(google),
        if (offerReset)
          syncIdentityResetOfferedProvider.overrideWithValue(true),
        ...overrides,
      ],
    );
    await fixture.container
        .read(themeSettingsProvider.notifier)
        .setThemeMode(AppThemeMode.dark);
    return fixture;
  }))!;
}

Future<void> _mountApp(WidgetTester tester, _GuestWipeFixture fixture) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: fixture.container,
      child: const ChatApp(),
    ),
  );
  await guestWipeFrames(tester);
  await _advanceUntil(
    tester,
    () => !fixture.container.read(notificationRouteAdmissionProvider).pending,
  );
}

Future<void> _unmountApp(WidgetTester tester, _GuestWipeFixture fixture) async {
  await tester.pumpWidget(const SizedBox.shrink());
  fixture.container.dispose();
  await tester.pump(const Duration(minutes: 6));
  var closed = false;
  final closing = fixture.closeDatabases().then((_) => closed = true);
  await _advanceUntil(tester, () => closed);
  await closing;
}

Future<void> _openSyncSettings(WidgetTester tester) async {
  final footer = find.byType(ConversationsUserFooter);
  await _advanceUntil(tester, () => footer.evaluate().isNotEmpty);
  await tester.tap(find.descendant(of: footer, matching: find.byType(SyncDot)));
  await guestWipeFrames(tester);
  expect(find.byType(SyncSettingsScreen), findsOneWidget);
}

Future<void> guestWipeFrames(WidgetTester tester) async {
  for (var frame = 0; frame < 10; frame++) {
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
  }
}

Future<void> _advanceUntil(WidgetTester tester, bool Function() ready) async {
  for (var attempt = 0; attempt < 300 && !ready(); attempt++) {
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  expect(ready(), isTrue, reason: 'The cutover reaches the expected boundary');
}

final class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.root);

  final Directory root;

  @override
  Future<String?> getApplicationSupportPath() async => root.path;
  @override
  Future<String?> getApplicationDocumentsPath() async => root.path;
  @override
  Future<String?> getTemporaryPath() async => root.path;
}

/// Real auth service with the native port and backend supplied by the test.
final class _GuestWipeFixture {
  _GuestWipeFixture._(
    this.container,
    this.server,
    this.client,
    this._databases,
  );

  final ProviderContainer container;
  final FakeSyncServer server;
  final FakeSupabaseAdapter client;
  final List<AppDatabase> _databases;
  bool _databasesClosed = false;

  Future<void> closeDatabases() async {
    if (_databasesClosed) return;
    for (final database in _databases) {
      await database.close();
    }
    _databasesClosed = true;
  }

  static Future<_GuestWipeFixture> start({
    List<Override> overrides = const [],
    Map<String, Object> preferences = const {},
    required GoTrueClient sdkAuth,
    required FakeGoogleSignInPort? google,
  }) async {
    SharedPreferences.setMockInitialValues(preferences);
    FlutterSecureStorage.setMockInitialValues({});
    final root = await Directory.systemTemp.createTemp('s7-cutover-');
    final previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(root);
    AppDirectories.clearCache();

    final server = FakeSyncServer.entitled();
    final updated = server.newClient(userId: s7AccountId);
    await updated.writeProfile({
      'id': s7AccountId,
      'encryption_salt': 'AAECAwQFBgcICQoLDA0ODw==',
      'is_deleted': false,
    });
    final client = AuthOverrideSupabaseAdapter(updated, (_) => sdkAuth);
    final files = {
      for (final identity in [s7Account, s7Guest])
        identity: await AppDatabase.getDatabaseFile(identity: identity),
    };
    final databases = <AppDatabase>[];
    late final ProviderContainer container;
    container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        supabaseClientProvider.overrideWithValue(client),
        connectivityStreamProvider.overrideWith(
          (_) => Stream.value(NetworkStatus.online),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(
          MemoryIdentityPersistence()..value = s7Account,
        ),
        localDataPartitionHooksProvider.overrideWith(
          RiverpodLocalDataPartitionHooks.new,
        ),
        agentBrowserSessionEngineProvider.overrideWithValue(
          RecordingBrowserProfileEngine(),
        ),
        taskReminderServiceProvider.overrideWithValue(
          AgentReminderService(
            channelName: () => 'Test reminders',
            channelDescription: () => 'Test reminders',
            platform: TargetPlatform.linux,
          ),
        ),
        databaseProvider.overrideWith((ref) {
          final identity = ref.watch(localDataIdentityProvider);
          final file = files[identity]!;
          final database = AppDatabase.forTesting(
            NativeDatabase(file),
            localDataIdentity: identity,
            databaseFileOverride: file,
          );
          databases.add(database);
          ref.onDispose(() => unawaited(database.close()));
          return database;
        }),
        syncAuthProvider.overrideWith((ref) {
          final coordinator = ref.watch(authDepartureCoordinatorProvider);
          final service = SyncAuthService(
            supabaseClient: client,
            onWipedAccountSignOut: ref
                .read(syncStoppedAccountFlagProvider.notifier)
                .recordWipedAccountSignOut,
            secureStorage: ref.watch(secureStorageProvider),
            accountReplacementCoordinator: coordinator,
            prepareAuthDeparture: coordinator.prepare,
            googleSignInPort: google,
            useDesktopGoogleSignIn: google == null ? null : false,
            activateLocalDataIdentityWithAuthority:
                (userId, {required isCurrent}) => activateAuthLocalDataIdentity(
                  container.read,
                  userId,
                  isCurrent: isCurrent,
                ),
          );
          ref.onDispose(service.dispose);
          return service;
        }),
        ...overrides,
      ],
    );
    final fixture = _GuestWipeFixture._(container, server, client, databases);
    addTearDown(() async {
      container.dispose();
      await fixture.closeDatabases().timeout(const Duration(seconds: 5));
      AppDirectories.clearCache();
      PathProviderPlatform.instance = previousPaths;
      await root.delete(recursive: true);
    });
    await container
        .read(localDataIdentityProvider.notifier)
        .activate(s7Account);
    await container
        .read(localDataSyncConfirmationProvider.notifier)
        .activate(s7Account);
    container
        .read(authDepartureCoordinatorProvider)
        .followAuthenticatedIdentity(
          container.read(localDataPartitionControllerProvider.notifier),
          client.auth,
        );
    return fixture;
  }

  Future<void> applyBuild434Tombstone() async {
    final legacy = server.newClient(userId: s7AccountId);
    await legacy.writeProfileAsClient({
      'encryption_salt': 'DELETED',
      'is_deleted': true,
      'sync_version': 0,
      'failed_decryption_attempts': 0,
    });
  }
}
