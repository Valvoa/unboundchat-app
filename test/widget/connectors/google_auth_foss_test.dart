// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/connectors/presentation/google_connector_settings_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/auth_method_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/google_connector_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/connectors_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/shared/providers/google_auth_capabilities_provider.dart';
import 'package:unboundchat/shared/widgets/google_sign_in_button.dart';

import '../../helpers/deployment_fixtures.dart';
import '../../helpers/test_app.dart';
// ignore: avoid_relative_lib_imports
import '../../../packages/platform_foss/lib/unbound_platform.dart' as foss;

void main() {
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    PlatformUI.debugIsDesktopOverride = false;
  });
  tearDown(() {
    BackendBuildProfile.debugSelectedOverride = null;
    PlatformUI.debugIsDesktopOverride = null;
  });

  for (final dark in [false, true]) {
    for (final width in [390.0, 1100.0]) {
      testWidgets(
        'FOSS auth has no Google button: dark=$dark width=$width',
        (tester) async {
          tester.view.physicalSize = Size(width, 1200);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                googleSignInPortProvider.overrideWithValue(
                  foss.platformGoogleAuth.native,
                ),
              ],
              theme: dark ? AppTheme.dark : AppTheme.light,
              child: const MediaQuery(
                data: MediaQueryData(
                  textScaler: TextScaler.linear(1.5),
                  disableAnimations: true,
                ),
                child: AuthMethodScreen(),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.byType(GoogleSignInButton), findsNothing);
          expect(
            find.text('Google authorization is not available on this device.'),
            findsOneWidget,
          );
          expect(find.text('Use Email'), findsOneWidget);
          expect(tester.takeException(), isNull);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );
    }
  }

  testWidgets(
    'FOSS connector entry is plain text with no destination',
    (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            googleSignInPortProvider.overrideWithValue(
              foss.platformGoogleAuth.native,
            ),
            googleConnectorSettingsSnapshotProvider.overrideWith(
              (ref) => throw StateError('Hidden connector must not load'),
            ),
          ],
          child: const Scaffold(body: ConnectorsSection()),
        ),
      );
      await tester.pumpAndSettle();
      final row = tester.widget<SettingsRow>(
        find.ancestor(
          of: find.text(
            'Google authorization is not available on this device.',
          ),
          matching: find.byType(SettingsRow),
        ),
      );
      expect(row.onTap, isNull);
      expect(row.showChevron, isFalse);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'FOSS deep link cannot show connect, refresh or write controls',
    (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            googleSignInPortProvider.overrideWithValue(
              foss.platformGoogleAuth.native,
            ),
            googleConnectorSettingsSnapshotProvider.overrideWith(
              (ref) => throw StateError('Hidden connector must not load'),
            ),
          ],
          child: const GoogleConnectorSettingsScreen(),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Google authorization is not available on this device.'),
        findsOneWidget,
      );
      expect(find.byType(TextButton), findsNothing);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}
