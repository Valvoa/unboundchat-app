// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/projects/presentation/screens/projects_screen.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_projects_screen.dart';

import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import 'runtime_projects_test_support.dart';

void main() {
  group('ProjectsScreen', () {
    setUp(() async => initTestPreferences());

    testWidgets('renders empty state', (tester) async {
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            ...runtimeProjectOverrides(store: FakeWorkspaceFileStore()),
          ],
          child: const ProjectsScreen(),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(ProjectsScreen), findsOneWidget);
      expect(find.byType(RuntimeProjectsScreen), findsOneWidget);
      expect(find.text('No projects'), findsOneWidget);
      expect(find.text('Create project'), findsWidgets);
    });

    testWidgets('renders existing projects with counts', (tester) async {
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            ...runtimeProjectOverrides(
              store: FakeWorkspaceFileStore(),
              projects: [testProject(4, 'Client Launch')],
              chatCounts: {4: 0},
              fileCounts: {4: 0},
            ),
          ],
          child: const ProjectsScreen(),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Client Launch'), findsOneWidget);
      expect(find.text('No conversations · 0 files'), findsOneWidget);
    });
  });
}
