// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/subscription/data/providers/device_management_provider.dart';
import 'package:unboundchat/features/subscription/presentation/screens/device_management_screen.dart';
import 'package:unboundchat/services/installation/installation_identity_service.dart';
import 'package:unboundchat/services/subscription/device_management_service.dart'
    show DeviceManagementService;

import '../../helpers/design_golden_harness.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/test_app.dart';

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
  setUpAll(loadDesignGoldenFonts);
  for (final brightness in Brightness.values) {
    testWidgets('old backend lists devices safely in ${brightness.name}', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 780);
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
                    ? {
                        'code': 'PGRST202',
                        'message': 'Could not find the function',
                      }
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
      await tester.pumpWidget(
        createTestApp(
          theme: brightness == Brightness.light
              ? AppTheme.light
              : AppTheme.dark,
          overrides: [
            supabaseReadyProvider.overrideWithValue(false),
            deviceManagementServiceProvider.overrideWithValue(service),
          ],
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: const DeviceManagementScreen(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Failed to load devices'), findsNothing);
      expect(find.text('Samsung S24 Ultra'), findsOneWidget);
      expect(find.text('Studio desktop'), findsOneWidget);
      expect(find.text('This device'), findsOneWidget);
      expect(
        find.text(
          "Couldn't confirm this device. Remote sign-out is unavailable. Try again.",
        ),
        findsOneWidget,
      );
      expect(find.byIcon(AppIcons.logout), findsNothing);
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(paths.where((path) => path.contains('/register_')), hasLength(1));
      expect(paths.where((path) => path.contains('/list_')), hasLength(1));
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byType(DeviceManagementScreen),
        matchesGoldenFile('goldens/devices_legacy_${brightness.name}.png'),
      );
    });
  }
}
