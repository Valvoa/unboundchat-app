// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/navigation/app_router.dart';
import 'package:unboundchat/features/settings/presentation/screens/desktop_settings_shell.dart';
import 'package:unboundchat/features/settings/presentation/screens/settings_screen.dart';
import 'package:unboundchat/features/subscription/data/providers/device_management_provider.dart';
import 'package:unboundchat/features/subscription/presentation/screens/device_management_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/installation/installation_identity_service.dart';
import 'package:unboundchat/services/subscription/device_management_service.dart'
    show DeviceManagementService;
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../helpers/mock_services.dart';
import '../_harness/scenario_harness.dart';

class _Auth extends Mock implements GoTrueClient {}

class _Store implements InstallationIdentityStore {
  String? marker;

  @override
  Future<String?> read(String key) async => marker;

  @override
  Future<bool> write(String key, String value) async {
    marker = value;
    return true;
  }
}

void main() {
  setUp(initTestPreferences);
  tearDown(() {
    AppLayoutClass.debugOverride = null;
    PlatformUI.debugIsDesktopOverride = null;
  });

  for (final layout in AppLayoutClass.values) {
    final split = layout.isSplit;
    testWidgets('Settings opens old-backend Devices (${layout.name})', (
      tester,
    ) async {
      AppLayoutClass.debugOverride = layout;
      PlatformUI.debugIsDesktopOverride = layout == AppLayoutClass.desktop;
      tester.view.physicalSize = switch (layout) {
        AppLayoutClass.phone => const Size(412, 892),
        AppLayoutClass.splitTouch => const Size(900, 700),
        AppLayoutClass.desktop => const Size(1280, 800),
      };
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final paths = <String>[];
      final transport = (await tester.runAsync(
        () async => SupabaseClient(
          'https://example.supabase.co',
          'anon-key',
          authOptions: const AuthClientOptions(autoRefreshToken: false),
          httpClient: MockClient((request) async {
            paths.add(request.url.path);
            final rpc = request.url.path.contains('/rpc/');
            return http.Response(
              jsonEncode(
                rpc
                    ? {'code': 'PGRST202', 'message': 'Function not found'}
                    : [
                        {
                          'id': 'one',
                          'device_id': '11111111-1111-4111-8111-111111111111',
                          'device_name': 'Samsung S24 Ultra',
                          'platform': 'android',
                        },
                        {
                          'id': 'two',
                          'device_id': 'desktop',
                          'device_name': 'Studio desktop',
                          'platform': 'windows',
                        },
                      ],
              ),
              rpc ? 404 : 200,
              headers: const {'content-type': 'application/json'},
              request: request,
            );
          }),
        ),
      ))!;
      addTearDown(() => tester.runAsync(transport.dispose));
      final supabase = MockSupabaseClient();
      final auth = _Auth();
      when(() => supabase.auth).thenReturn(auth);
      when(() => auth.currentUser).thenReturn(
        const User(
          id: 'user-one',
          appMetadata: {},
          userMetadata: {},
          aud: 'authenticated',
          createdAt: '2026-09-30T00:00:00Z',
        ),
      );
      when(() => supabase.rpc(any(), params: any(named: 'params'))).thenAnswer(
        (call) => transport.rpc(
          call.positionalArguments.single as String,
          params: call.namedArguments[#params] as Map<String, dynamic>?,
        ),
      );
      when(() => supabase.from(any())).thenAnswer(
        (call) => transport.from(call.positionalArguments.single as String),
      );
      final service = DeviceManagementService(
        supabase,
        installationIdentity: InstallationIdentityService(
          store: _Store(),
          uuidGenerator: () => '11111111-1111-4111-8111-111111111111',
        ),
      );
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      final container = ProviderContainer();
      addTearDown(container.dispose);
      // Use the production Settings routes, without app startup side effects.
      final production = container.read(appRouterProvider);
      final shell = production.configuration.routes.single as ShellRoute;
      final settings = shell.routes.whereType<GoRoute>().singleWhere(
        (route) => route.path == '/settings',
      );
      final router = GoRouter(initialLocation: '/settings', routes: [settings]);
      addTearDown(router.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ...overrides,
            ...streamOverrides(settled: true),
            isSyncAuthenticatedProvider.overrideWithValue(true),
            isSyncEncryptionReadyProvider.overrideWithValue(false),
            supabaseReadyProvider.overrideWithValue(false),
            deviceManagementServiceProvider.overrideWithValue(service),
          ],
          child: MaterialApp.router(
            theme: AppTheme.light,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            routerConfig: router,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: child!,
            ),
          ),
        ),
      );
      await _pump(tester);
      expect(
        find.byWidgetPredicate(
          (widget) => widget is Text && widget.data == 'Devices',
        ),
        findsOneWidget,
      );
      expect(find.text('Devices signed in: 2'), findsOneWidget);
      if (layout == AppLayoutClass.desktop) {
        Focus.of(tester.element(find.text('Devices'))).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      } else {
        await tester.tap(
          find.byWidgetPredicate(
            (widget) => widget is Text && widget.data == 'Devices',
          ),
        );
      }
      await _pump(tester);
      expect(find.byType(DeviceManagementScreen), findsOneWidget);
      expect(find.text('Samsung S24 Ultra'), findsOneWidget);
      expect(find.text('Studio desktop'), findsOneWidget);
      expect(find.text('This device'), findsOneWidget);
      expect(find.byIcon(AppIcons.logout), findsNothing);
      expect(
        find.textContaining('Remote sign-out is unavailable'),
        findsOneWidget,
      );
      expect(paths, contains('/rest/v1/user_devices'));
      if (split) {
        expect(find.byType(DesktopSettingsShell), findsOneWidget);
      } else {
        expect(
          GoRouterState.of(
            tester.element(find.byType(DeviceManagementScreen)),
          ).uri.path,
          '/settings/devices',
        );
      }
      await tester.tap(find.byTooltip('Back').last);
      await _pump(tester);
      expect(find.byType(DeviceManagementScreen), findsNothing);
      expect(
        find.byWidgetPredicate(
          (widget) => widget is Text && widget.data == 'Devices',
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await drainAnimations(tester);
    });
  }

  for (final signedIn in [false, true]) {
    testWidgets('Devices entry and search respect sign-in: $signedIn', (
      tester,
    ) async {
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      AppConfig.debugApplePureByokOverride = true;
      addTearDown(() => AppConfig.debugApplePureByokOverride = null);
      await pumpScreen(
        tester,
        child: const SettingsScreen(),
        overrides: [
          ...overrides,
          ...streamOverrides(settled: true),
          isSyncAuthenticatedProvider.overrideWithValue(signedIn),
          isSyncEncryptionReadyProvider.overrideWithValue(false),
          userDevicesProvider.overrideWithValue(const AsyncData([])),
        ],
      );
      expect(
        find.byWidgetPredicate(
          (widget) => widget is Text && widget.data == 'Devices',
        ),
        signedIn ? findsOneWidget : findsNothing,
      );
      await tester.tap(find.byTooltip('Search settings'));
      await _pump(tester);
      await tester.enterText(find.byType(TextField), 'Devices');
      await _pump(tester);
      expect(
        find.byWidgetPredicate(
          (widget) => widget is Text && widget.data == 'Devices',
        ),
        signedIn ? findsOneWidget : findsNothing,
      );
      if (signedIn) {
        await tester.tap(
          find.byWidgetPredicate(
            (widget) => widget is Text && widget.data == 'Devices',
          ),
        );
        await _pump(tester);
        expect(find.byType(DeviceManagementScreen), findsOneWidget);
        expect(find.text('No devices registered'), findsOneWidget);
      }
      await drainAnimations(tester);
    });
  }
}

Future<void> _pump(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}
