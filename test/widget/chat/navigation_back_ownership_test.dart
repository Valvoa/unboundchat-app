// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/navigation/app_router.dart';
import 'package:unboundchat/core/navigation/app_routes.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_soul_editor_screen.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_project_detail_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/desktop_settings_shell.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/reduced_motion_test_app.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../agent/settings/runtime_settings_test_support.dart';
import '../projects/runtime_projects_test_support.dart';

void main() {
  setUp(() async => initTestPreferences());

  Future<GoRouter> openSettings(
    WidgetTester tester, {
    FakeRuntimeSoulStore? soul,
  }) async {
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    AppLayoutClass.debugOverride = AppLayoutClass.splitTouch;
    addTearDown(() => AppLayoutClass.debugOverride = null);
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final configuration = ProviderContainer();
    final actualRouter = configuration.read(appRouterProvider);
    final settingsRoute = actualRouter.configuration
        .findMatch(Uri.parse(SettingsRoute.path))
        .routes
        .whereType<GoRoute>()
        .firstWhere((route) => route.path == SettingsRoute.path);
    // Use the real settings route and its layout choice; unrelated startup
    // services are replaced by a small router home underneath that route.
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const Scaffold(body: Text('router home')),
        ),
        settingsRoute,
      ],
    );
    addTearDown(() {
      router.dispose();
      // appRouterProvider owns actualRouter and disposes it with its container.
      configuration.dispose();
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...overrides,
          ...streamOverrides(),
          if (soul != null) soulStore(soul),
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
    unawaited(router.push<void>(SettingsRoute.path));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    // Account has an independently reported subscription loading loop. A
    // settled About category lets this probe isolate navigation ownership.
    await tester.tap(find.text('About').first);
    await tester.pumpAndSettle();
    expect(find.byType(DesktopSettingsShell), findsOneWidget);
    return router;
  }

  NavigatorState pane(WidgetTester tester) => tester.state<NavigatorState>(
    find
        .descendant(
          of: find.byType(DesktopSettingsShell),
          matching: find.byType(Navigator),
        )
        .first,
  );

  testWidgets('split-touch system Back pops detail before settings', (
    tester,
  ) async {
    final router = await openSettings(tester);
    unawaited(
      pane(tester).push<void>(
        MaterialPageRoute(
          builder: (_) => const Scaffold(body: Text('pane detail')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('pane detail'), findsOneWidget);
    expect(router.routerDelegate.state.fullPath, SettingsRoute.path);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('pane detail'), findsNothing);
    expect(find.byType(DesktopSettingsShell), findsOneWidget);
    expect(router.routerDelegate.state.fullPath, SettingsRoute.path);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(DesktopSettingsShell), findsNothing);
    expect(find.text('router home'), findsOneWidget);
  });

  testWidgets('split-touch system Back preserves the dirty editor guard', (
    tester,
  ) async {
    final store = FakeRuntimeSoulStore(text: 'Original identity');
    await openSettings(tester, soul: store);
    unawaited(
      pane(tester).push<void>(
        MaterialPageRoute(builder: (_) => const RuntimeSoulEditorScreen()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(RuntimeSoulEditorScreen.fieldKey),
      'Unsaved identity',
    );
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Discard changes?'), findsOneWidget);
    await tester.tap(find.text('Keep editing'));
    await tester.pumpAndSettle();
    expect(find.text('Unsaved identity'), findsOneWidget);
    expect(find.byType(DesktopSettingsShell), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    expect(find.byType(RuntimeSoulEditorScreen), findsNothing);
    expect(find.byType(DesktopSettingsShell), findsOneWidget);
    expect(store.text, 'Original identity');
  });

  for (final activeFiles in [true, false]) {
    testWidgets(
      'system Back ${activeFiles ? 'ascends the active Files folder' : 'ignores a hidden Files folder'}',
      (tester) async {
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        final store = FakeWorkspaceFileStore()
          ..seed(
            const WorkspaceScopeBinding(projectId: 1),
            '/project/research/notes.md',
            'Synthetic notes',
          );
        await tester.pumpWidget(
          createReducedMotionTestApp(
            overrides: [
              ...overrides,
              ...runtimeProjectOverrides(
                store: store,
                projects: [testProject(1, 'Project')],
              ),
            ],
            child: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => Navigator.of(context).push<void>(
                    MaterialPageRoute(
                      builder: (_) => const RuntimeProjectDetailScreen(
                        projectId: 1,
                        initialTab: RuntimeProjectTab.files,
                      ),
                    ),
                  ),
                  child: const Text('open project'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open project'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('research'));
        await tester.pumpAndSettle();
        expect(find.text('notes.md'), findsOneWidget);
        if (!activeFiles) {
          await tester.tap(find.text('Chats').first);
          await tester.pumpAndSettle();
          expect(find.text('notes.md'), findsNothing);
        }
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        if (activeFiles) {
          expect(find.byType(RuntimeProjectDetailScreen), findsOneWidget);
          expect(find.text('research'), findsOneWidget);
          expect(find.text('notes.md'), findsNothing);
        } else {
          expect(find.byType(RuntimeProjectDetailScreen), findsNothing);
          expect(find.text('open project'), findsOneWidget);
        }
      },
    );
  }
}
