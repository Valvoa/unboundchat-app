// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/shared/widgets/google_sign_in_button.dart';
import 'package:unboundchat/features/settings/presentation/screens/email_auth_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/auth_method_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_settings_screen.dart';

import '../../../helpers/reduced_motion_test_app.dart';
import 'package:unboundchat/shared/utils/legal_document_launcher.dart';
import 'package:unboundchat/features/support/presentation/widgets/contact_developer_sheet.dart';

void main() {
  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        BackendBuildProfile.unconfigured,
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  testWidgets(
    'unconfigured support and legal actions explain the missing URL',
    (tester) async {
      for (final support in [false, true]) {
        await tester.pumpWidget(
          createReducedMotionTestApp(
            overrides: [],
            child: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => support
                      ? showContactDeveloperSheet(context: context)
                      : openLegalDocument(context, LegalDocument.terms),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        expect(find.text('Not configured'), findsOneWidget);
        expect(find.byType(ContactDeveloperSheet), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pump(const Duration(seconds: 3));
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );
  for (final dark in [false, true]) {
    for (final width in [390.0, 1200.0]) {
      testWidgets(
        'local mode explains unavailable auth/sync: dark=$dark width=$width',
        (tester) async {
          await tester.binding.setSurfaceSize(Size(width, 900));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          for (final screen in [
            const AuthMethodScreen(),
            const EmailAuthScreen(),
            const SyncSettingsScreen(),
          ]) {
            await tester.pumpWidget(
              createReducedMotionTestApp(
                child: screen,
                overrides: [],
                theme: dark ? AppTheme.dark : AppTheme.light,
                textScale: 2,
              ),
            );
            await tester.pumpAndSettle();
            expect(find.text('Not configured'), findsOneWidget);
            expect(find.byType(TextFormField), findsNothing);
            expect(find.byType(GoogleSignInButton), findsNothing);
            expect(tester.takeException(), isNull);
            await tester.pumpWidget(const SizedBox.shrink());
          }
        },
      );
    }
  }
}
