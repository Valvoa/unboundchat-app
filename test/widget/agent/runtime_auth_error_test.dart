// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_section.dart';
import 'package:unboundchat/features/settings/presentation/screens/settings_screen.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import 'runtime_activity_test_support.dart';
import '../../unit/features/agent/presentation/runtime_v2/runtime_session_fixtures.dart';

void main() {
  setUp(() async => initTestPreferences());
  for (final brightness in Brightness.values) {
    testWidgets(
      'rejected key explains the error and opens settings ($brightness)',
      (tester) async {
        tester.view.physicalSize = const Size(400, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        await tester.pumpWidget(
          createTestApp(
            theme: brightness == Brightness.dark
                ? AppTheme.dark
                : AppTheme.light,
            overrides: [
              ...overrides,
              ...runtimeActivityOverrides(rows: const []),
            ],
            child: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  disableAnimations: true,
                  textScaler: const TextScaler.linear(1.6),
                ),
                child: Scaffold(
                  body: SingleChildScrollView(
                    child: RuntimeActivitySection(
                      state: v2Timeline(
                        AgentRunStatus.failed,
                        reason: 'apiKeyRejected',
                        extraMetadata: const {'failureCategory': 'network'},
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(find.text('API key rejected — check your key.'), findsOneWidget);
        expect(
          find.text("The model didn't respond, even after retrying."),
          findsNothing,
        );
        await tester.tap(find.byTooltip('Open API keys'));
        for (var frame = 0; frame < 5; frame++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(find.byType(SettingsScreen), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      },
    );
  }

  testWidgets(
    'a free-service credential refusal never blames a key and opens settings',
    (tester) async {
      final l10n = AppLocalizationsEn();
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            ...runtimeActivityOverrides(rows: const []),
          ],
          child: Scaffold(
            body: SingleChildScrollView(
              child: RuntimeActivitySection(
                state: v2Timeline(
                  AgentRunStatus.failed,
                  reason: 'freeTierAppVerificationFailed',
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text(l10n.freeTierAppVerificationError), findsOneWidget);
      expect(find.text(l10n.apiKeyRejected), findsNothing);
      // Its own text points to adding a key in Settings.
      await tester.tap(find.byTooltip(l10n.openApiKeys));
      for (var frame = 0; frame < 5; frame++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.byType(SettingsScreen), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );
}
