// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';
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
import 'package:unboundchat/core/navigation/notification_route_admission.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_user_footer.dart';
import 'package:unboundchat/shared/widgets/open_rail/sync_dot.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_settings_screen.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import 'package:unboundchat/features/settings/presentation/screens/auth_method_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/email_auth_screen.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import '../../helpers/password_recovery_sdk_fixture.dart'
    show RecoverySdkSecrets;
import '../../helpers/s7_retention_fixture.dart' show S7Fixture, s7AccountId;

const _email = 'sync-owner@example.test';
const _password = 'test-password';

void main() {
  for (final offerReset in [true, false]) {
    testWidgets(
      offerReset
          ? 'Guest sign-in to the wiped account returns to the stopped row'
          : 'Guest sign-in to the wiped account keeps the existing error',
      (tester) async {
        final l10n = AppLocalizationsEn();
        final session = _session();
        var passwordExchanges = 0;
        final logoutScopes = <String?>[];
        await tester.runAsync(() async {
          SharedPreferences.setMockInitialValues({});
          AndroidFlutterLocalNotificationsPlugin.registerWith();
          final storage = SecureSupabaseAuthStorage(
            legacySessionKey: 'legacy-session-roundtrip',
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
                  expect(request.url.queryParameters['grant_type'], 'password');
                  final body = jsonDecode(request.body) as Map<String, dynamic>;
                  expect(body['email'], _email);
                  expect(body['password'], _password);
                  passwordExchanges++;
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
        );
        await tester.runAsync(() async {
          await fixture.applyBuild434Tombstone();
          expect(
            await fixture.container
                .read(syncAuthProvider)
                .ensureCurrentResetGeneration(),
            isFalse,
          );
        });
        expect(logoutScopes, ['local']);
        expect(fixture.client.auth.currentUser, isNull);

        final stoppedRow = find.text(l10n.syncStoppedForAccount);
        final authError = find.text(l10n.authProviderFailed);
        await _mountApp(tester, fixture);
        try {
          await _openSyncSettings(tester);
          expect(stoppedRow, offerReset ? findsOneWidget : findsNothing);

          await tester.tap(find.text(l10n.signInToSync).hitTestable());
          await _frames(tester);
          expect(find.byType(AuthMethodScreen), findsOneWidget);
          await tester.tap(find.text(l10n.useEmail).hitTestable());
          await _frames(tester);

          final form = find.byType(EmailAuthScreen);
          expect(form, findsOneWidget);
          final fields = find.descendant(
            of: form,
            matching: find.byType(EditableText),
          );
          await tester.enterText(fields.at(0), _email);
          await tester.enterText(fields.at(1), _password);
          final submit = find.descendant(
            of: form,
            matching: find.byWidgetPredicate(
              (widget) => widget is CtaButton && widget.label == l10n.signIn,
            ),
          );
          await tester.ensureVisible(submit);
          await tester.tap(submit.hitTestable());
          await _advanceUntil(tester, () => logoutScopes.length == 2);
          await _frames(tester);

          expect(passwordExchanges, 1);
          expect(logoutScopes, ['local', 'local']);
          expect(fixture.client.auth.currentUser, isNull);
          expect(find.text(l10n.syncError), findsNothing);
          expect(find.text(l10n.retry), findsNothing);
          if (offerReset) {
            expect(authError, findsNothing);
            expect(form, findsNothing);
            expect(find.byType(AuthMethodScreen), findsNothing);
            expect(find.byType(SyncSettingsScreen), findsOneWidget);
            expect(stoppedRow, findsOneWidget);
          } else {
            expect(authError, findsOneWidget);
            expect(form, findsOneWidget);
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
      email: _email,
      appMetadata: {},
      userMetadata: {},
      aud: 'authenticated',
      createdAt: '',
    ),
  );
}

Future<S7Fixture> _prepareApp(
  WidgetTester tester,
  Session session, {
  required bool offerReset,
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
    final fixture = await S7Fixture.start(
      sdkAuth: sdkAuth,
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
        if (offerReset)
          syncIdentityResetOfferedProvider.overrideWithValue(true),
      ],
    );
    await fixture.container
        .read(themeSettingsProvider.notifier)
        .setThemeMode(AppThemeMode.dark);
    return fixture;
  }))!;
}

Future<void> _mountApp(WidgetTester tester, S7Fixture fixture) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: fixture.container,
      child: const ChatApp(),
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
