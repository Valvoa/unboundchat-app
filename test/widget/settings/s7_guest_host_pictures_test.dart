// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/app.dart';
import 'package:unboundchat/features/e2e/data/add_code_provider.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme_provider.dart';
import 'package:unboundchat/core/network/http_client_factory.dart';
import 'package:unboundchat/core/config/theme_preference_format.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/navigation/notification_route_admission.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_user_footer.dart';
import 'package:unboundchat/shared/widgets/open_rail/sync_dot.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_hero.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_passphrase_dialog.dart';
import 'package:unboundchat/features/support/presentation/widgets/contact_developer_sheet.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/password_recovery_sdk_fixture.dart'
    show RecoverySdkSecrets;
import '../../helpers/s7_retention_fixture.dart'
    show S7Fixture, s7Account, s7AccountId;

const _canvas = ValueKey('s7-picture-canvas');
const _title = 'Cloud Sync is stopped for this account';

void main() {
  setUpAll(() async {
    await loadDesignGoldenFonts();
    SharedPreferences.setMockInitialValues({});
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    final sdkStorage = SecureSupabaseAuthStorage(
      legacySessionKey: 'legacy-session-pictures',
      secretStore: RecoverySdkSecrets(),
    );
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'fixture',
      authOptions: FlutterAuthClientOptions(
        autoRefreshToken: false,
        detectSessionInUri: false,
        localStorage: sdkStorage,
        pkceAsyncStorage: sdkStorage,
      ),
      httpClient: MockClient(
        (request) async => request.url.path == '/auth/v1/logout'
            ? http.Response('{}', 200)
            : http.Response('{}', 503),
      ),
    );
  });
  tearDownAll(() => Supabase.instance.dispose());

  for (final brightness in Brightness.values) {
    final theme = brightness.name;
    testWidgets(
      'real Guest host S7 with sign-in in $theme',
      (tester) async {
        final fixture = await _prepareApp(tester, brightness, offerReset: true);
        await tester.runAsync(() async {
          await fixture.applyBuild434Tombstone();
          expect(
            await fixture.container
                .read(syncAuthProvider)
                .ensureCurrentResetGeneration(),
            isFalse,
          );
        });
        await _mountApp(tester, fixture);
        expect(
          fixture.container.read(syncStoppedAccountFlagProvider),
          SyncStoppedAccountFlag.oldBuildWipe,
        );
        expect(fixture.container.read(isSyncAuthenticatedProvider), isFalse);

        await _openSyncSettings(tester);
        expect(find.text(_title), findsOneWidget);
        expect(
          Theme.of(tester.element(find.byType(SyncHero))).brightness,
          brightness,
        );
        expect(
          tester.widget<SyncHero>(find.byType(SyncHero)).status,
          'Not configured',
        );
        expect(find.text('Sign in to Sync'), findsOneWidget);
        await _picture(tester, 'S7-G-b-$theme');

        if (brightness == Brightness.dark) {
          await tester.tap(find.text(_title));
          await _frames(tester);
          expect(find.byType(ContactDeveloperSheet), findsOneWidget);
          await _picture(tester, 'S7-G-tap-dark');
          Navigator.of(
            tester.element(find.byType(ContactDeveloperSheet)),
          ).pop();
          await _frames(tester);
        }
        await _unmountApp(tester, fixture);
      },
      timeout: const Timeout(Duration(seconds: 45)),
    );
  }

  testWidgets(
    'master wipe sequence through the real app boundary',
    (tester) async {
      final fixture = await _prepareApp(tester, Brightness.light);
      await _mountApp(tester, fixture);
      final container = fixture.container;
      await _openSyncSettings(tester);
      final prompt = find.byType(SyncPassphraseDialog);
      await _advanceUntil(tester, () => prompt.evaluate().isNotEmpty);
      await _frames(tester);
      final cancel = find.descendant(of: prompt, matching: find.text('Cancel'));
      for (
        var promptCount = 0;
        promptCount < 2 && cancel.evaluate().isNotEmpty;
        promptCount++
      ) {
        await tester.tap(cancel.hitTestable());
        await _frames(tester);
      }
      await tester.pump(const Duration(seconds: 4));
      await _frames(tester);
      expect(prompt, findsNothing);
      expect(container.read(isSyncAuthenticatedProvider), isTrue);
      expect(find.text('Sync Account'), findsOneWidget);
      expect(find.text(_title), findsNothing);
      final lease = container
          .read(localDataWorkAdmissionBarrierProvider)
          .acquire(s7Account);
      addTearDown(lease.release);

      late Completer<void> readProfile;
      final checkStarted = Completer<void>();
      final switching = Completer<void>();
      final partitionSubscription = container.listen(
        localDataPartitionControllerProvider,
        (_, partition) {
          if (!partition.isReady && !switching.isCompleted) {
            switching.complete();
          }
        },
      );
      addTearDown(partitionSubscription.close);
      final auth = container.read(syncAuthProvider);
      await tester.runAsync(fixture.applyBuild434Tombstone);
      readProfile = Completer<void>();
      fixture.server
        ..profileReadBarrier = readProfile.future
        ..onProfileReadStarted = () {
          if (!checkStarted.isCompleted) checkStarted.complete();
        };
      final wipe = auth.ensureCurrentResetGeneration();
      await _advanceUntil(tester, () => checkStarted.isCompleted);
      await _frames(tester);
      expect(container.read(isSyncAuthenticatedProvider), isTrue);
      await _picture(tester, 'SEQ-1-light');

      readProfile.complete();
      await _advanceUntil(tester, () => switching.isCompleted);
      await _frames(tester);
      expect(find.byType(LocalDataBoundary), findsOneWidget);
      expect(find.byType(SyncSettingsScreen), findsNothing);
      await _picture(tester, 'SEQ-2-light');

      lease.release();
      var settled = false;
      unawaited(wipe.whenComplete(() => settled = true));
      await _advanceUntil(tester, () => settled);
      expect(await wipe, isFalse);
      await _advanceUntil(
        tester,
        () => find.byType(ConversationsListScreen).evaluate().isNotEmpty,
      );
      await _frames(tester);
      expect(
        container.read(localDataPartitionControllerProvider).isReady,
        isTrue,
      );
      expect(container.read(isSyncAuthenticatedProvider), isFalse);
      expect(find.byType(SyncSettingsScreen), findsNothing);
      expect(find.byType(ConversationsListScreen), findsOneWidget);
      await _picture(tester, 'SEQ-3-light');

      await _openSyncSettings(tester);
      expect(find.text('Sign in to Sync'), findsOneWidget);
      expect(find.text(_title), findsNothing);
      await _unmountApp(tester, fixture);
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );
}

Future<S7Fixture> _prepareApp(
  WidgetTester tester,
  Brightness brightness, {
  bool offerReset = false,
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
    final payload = base64UrlEncode(
      utf8.encode(jsonEncode({'exp': 4102444800})),
    );
    await sdkAuth.setInitialSession(
      jsonEncode(
        Session(
          accessToken: 'fixture.$payload.fixture',
          refreshToken: 'fixture',
          tokenType: 'bearer',
          user: const User(
            id: s7AccountId,
            email: 'sync-owner@example.test',
            appMetadata: {},
            userMetadata: {},
            aud: 'authenticated',
            createdAt: '',
          ),
        ).toJson(),
      ),
    );
    final fixture = await S7Fixture.start(
      sdkAuth: sdkAuth,
      preferences: {
        'onboarding_completed': true,
        ThemePreferenceFormat.key: brightness.name,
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
        if (offerReset)
          syncIdentityResetOfferedProvider.overrideWithValue(true),
      ],
    );
    await fixture.container
        .read(themeSettingsProvider.notifier)
        .setThemeMode(
          brightness == Brightness.light
              ? AppThemeMode.light
              : AppThemeMode.dark,
        );
    return fixture;
  }))!;
}

Future<void> _mountApp(WidgetTester tester, S7Fixture fixture) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: fixture.container,
      child: const RepaintBoundary(key: _canvas, child: ChatApp()),
    ),
  );
  await _frames(tester);
  await _advanceUntil(
    tester,
    () => !fixture.container.read(notificationRouteAdmissionProvider).pending,
  );
}

Future<void> _unmountApp(WidgetTester tester, S7Fixture fixture) async {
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
  await _frames(tester);
  expect(find.byType(SyncSettingsScreen), findsOneWidget);
}

Future<void> _frames(WidgetTester tester) async {
  for (var frame = 0; frame < 10; frame++) {
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
  }
}

Future<void> _advanceUntil(WidgetTester tester, bool Function() ready) async {
  for (var attempt = 0; attempt < 100 && !ready(); attempt++) {
    await tester.pump(const Duration(milliseconds: 100));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  expect(ready(), isTrue, reason: 'The cutover reaches the expected boundary');
}

Future<void> _picture(WidgetTester tester, String name) async {
  final directory = Platform.environment['UNBOUNDCHAT_S7G_PICS_DIR'];
  if (directory == null) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_canvas),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      expect((image.width, image.height), (390, 844));
      final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      final output = File('$directory/$name.png');
      await output.parent.create(recursive: true);
      await output.writeAsBytes(png.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}
