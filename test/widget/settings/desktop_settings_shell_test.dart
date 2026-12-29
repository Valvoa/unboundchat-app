// SPDX-License-Identifier: MIT
import '../../helpers/service_failure_logs.dart';
import 'package:flutter/material.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/features/connectors/presentation/google_connector_settings_controller.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_management_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/desktop_settings_shell.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_scaffold.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  group('DesktopSettingsShell', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('rail header fits large text without overflow', (tester) async {
      tester.view.physicalSize = const Size(700, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final (overrides: overrides, db: db) = createTestOverrides();
      addTearDown(db.close);

      await tester.pumpWidget(
        createTestApp(
          overrides: [...overrides, ...streamOverrides()],
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(3)),
              child: const DesktopSettingsShell(
                initialCategory: SettingsCategory.account,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('opens an initial pane while keeping the shell mounted', (
      tester,
    ) async {
      final logs = captureServiceFailureLogs();
      final (overrides: overrides, db: _) = createTestOverrides();

      await tester.pumpWidget(
        createTestApp(
          overrides: [...overrides, ...streamOverrides()],
          child: DesktopSettingsShell(
            initialCategory: SettingsCategory.account,
            initialPaneBuilder: (_) => const _TestPane(),
          ),
        ),
      );

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byType(DesktopSettingsShell), findsOneWidget);
      expect(find.text('Nested Pane'), findsOneWidget);
      expect(find.text('Nested content'), findsOneWidget);
      expect(
        logs,
        contains(
          allOf(
            contains('ui.navigation_stack.observed'),
            contains('navigator=desktop_settings'),
            contains('action=push'),
            contains('depth=2'),
          ),
        ),
      );
      Navigator.of(tester.element(find.text('Nested content'))).pop();
      await tester.pumpAndSettle();
      expect(
        logs,
        contains(
          allOf(
            contains('ui.navigation_stack.observed'),
            contains('navigator=desktop_settings'),
            contains('action=pop'),
            contains('depth=1'),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('desktop-settings-initial-pane')));
    });

    testWidgets('changing categories clears the detail pane', (tester) async {
      final (overrides: overrides, db: db) = createTestOverrides();
      addTearDown(db.close);
      await tester.pumpWidget(
        createTestApp(
          overrides: [...overrides, ...streamOverrides()],
          child: DesktopSettingsShell(
            initialCategory: SettingsCategory.account,
            initialPaneBuilder: (_) => const _TestPane(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Nested content'), findsOneWidget);

      await tester.tap(find.text('About').first);
      await tester.pumpAndSettle();
      expect(find.text('Nested content'), findsNothing);
      expect(find.text('Version'), findsWidgets);
    });

    for (final action in ['About', 'Account', 'Close settings']) {
      testWidgets('$action respects a protected detail route', (tester) async {
        final (overrides: overrides, db: db) = createTestOverrides();
        addTearDown(db.close);
        var attempts = 0;
        final logs = captureServiceFailureLogs();
        await tester.pumpWidget(
          createTestApp(
            overrides: [...overrides, ...streamOverrides()],
            child: DesktopSettingsShell(
              initialPaneBuilder: (_) => PopScope(
                canPop: false,
                onPopInvokedWithResult: (didPop, _) {
                  if (!didPop) attempts++;
                },
                child: const _TestPane(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (action == 'Close settings') {
          await tester.tap(
            find.byWidgetPredicate(
              (widget) =>
                  widget is Interactive && widget.semanticLabel == action,
            ),
          );
        } else {
          await tester.tap(find.text(action).first);
        }
        await tester.pumpAndSettle();
        expect(attempts, 1);
        expect(
          logs,
          contains(
            allOf(
              contains('event=ui.guarded_action.observed'),
              contains('entityKind=desktop_settings_navigation'),
              contains('state=blocked'),
            ),
          ),
        );
        expect(find.text('Nested content'), findsOneWidget);
        expect(find.byType(DesktopSettingsShell), findsOneWidget);
      });
    }

    testWidgets('shows the connectors category with the Google tile', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            ...streamOverrides(),
            googleConnectorSettingsSnapshotProvider.overrideWith(
              (_) => Stream.value(GoogleConnectorSettingsSnapshot.empty),
            ),
          ],
          child: const DesktopSettingsShell(
            initialCategory: SettingsCategory.connectors,
          ),
        ),
      );

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Rail entry and category title share the same label.
      expect(find.text('Connectors'), findsWidgets);
      expect(find.text('Google connectors'), findsOneWidget);
      expect(
        find.textContaining('Let Agent Mode use your Drive'),
        findsOneWidget,
      );
      expect(find.text('Not Connected'), findsOneWidget);
    });

    testWidgets('gives run notifications their own category', (tester) async {
      final (overrides: overrides, db: db) = createTestOverrides();
      addTearDown(db.close);

      await tester.pumpWidget(
        createTestApp(
          overrides: [...overrides, ...streamOverrides()],
          child: const DesktopSettingsShell(
            initialCategory: SettingsCategory.notifications,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Notifications'), findsWidgets);
      expect(find.text('Agent run notifications'), findsOneWidget);
    });

    testWidgets('opens Agents in the detail navigator and keeps the shell', (
      tester,
    ) async {
      final (overrides: overrides, db: db) = createTestOverrides();
      addTearDown(db.close);

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            ...streamOverrides(),
            hermesManagementAccessProvider.overrideWithValue(
              HermesManagementAccess.unconfigured,
            ),
            hermesManagementRemoteRepositoryProvider.overrideWithValue(null),
          ],
          child: const DesktopSettingsShell(
            initialCategory: SettingsCategory.ai,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      await tester.scrollUntilVisible(
        find.text('Agents'),
        250,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.tap(find.text('Agents'));
      await tester.pumpAndSettle();

      expect(find.byType(DesktopSettingsShell), findsOneWidget);
      expect(find.byType(HermesManagementScreen), findsOneWidget);
      expect(find.byKey(const ValueKey('hermes-e2e-pair')), findsOneWidget);
      expect(
        find.textContaining('stock, self-hosted Hermes gateway'),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('hermes-simple-choice')));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('stock, self-hosted Hermes gateway'),
        findsOneWidget,
      );

      // Dispose the watched Drift stream while the fake clock can still flush
      // its zero-delay close callback.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    });

    testWidgets('does not show Agents under the Chat category', (tester) async {
      final (overrides: overrides, db: db) = createTestOverrides();
      addTearDown(db.close);

      await tester.pumpWidget(
        createTestApp(
          overrides: [...overrides, ...streamOverrides()],
          child: const DesktopSettingsShell(
            initialCategory: SettingsCategory.chat,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Hermes moved to the AI category (alongside Self-Hosted Models); the
      // Chat category must no longer render it.
      expect(find.text('Agents'), findsNothing);
    });

    testWidgets(
      'Apple pure BYOK build hides the subscription tile and shows Support',
      (tester) async {
        AppConfig.debugApplePureByokOverride = true;
        addTearDown(() => AppConfig.debugApplePureByokOverride = null);
        final (overrides: overrides, db: _) = createTestOverrides();

        await tester.pumpWidget(
          createTestApp(
            overrides: [...overrides, ...streamOverrides()],
            child: const DesktopSettingsShell(
              initialCategory: SettingsCategory.account,
            ),
          ),
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // Account keeps the profile/sign-in card but loses its only tile —
        // the subscription entry (App Store guideline 3.1.1).
        expect(find.text('Subscription'), findsNothing);
        // The Tip Jar category replaces subscriptions as the sole
        // monetization surface.
        expect(find.text('Support'), findsOneWidget);
      },
    );

    testWidgets(
      'non-Apple build keeps the subscription tile and hides Support',
      (tester) async {
        AppConfig.debugApplePureByokOverride = false;
        addTearDown(() => AppConfig.debugApplePureByokOverride = null);
        final (overrides: overrides, db: _) = createTestOverrides();

        await tester.pumpWidget(
          createTestApp(
            overrides: [...overrides, ...streamOverrides()],
            child: const DesktopSettingsShell(
              initialCategory: SettingsCategory.account,
            ),
          ),
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('Subscription'), findsOneWidget);
        expect(find.text('Support'), findsNothing);
      },
    );
  });
}

class _TestPane extends StatelessWidget {
  const _TestPane();

  @override
  Widget build(BuildContext context) {
    return const SettingsScaffold(
      title: 'Nested Pane',
      child: Center(child: Text('Nested content')),
    );
  }
}
