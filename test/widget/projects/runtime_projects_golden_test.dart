// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_project_detail_screen.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_project_instructions_screen.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_projects_screen.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import 'runtime_projects_test_support.dart';

/// Representative fixture data (not live availability): 24 projects with long
/// names, four of them migrated from folders.
final _names = [
  'Croatia trip — Split, Hvar and the Pelješac wine roads',
  'Master’s thesis: federated learning on phones',
  'Kitchen renovation',
  'Tax return 2026',
  'Garden',
  'Startup pitch deck and investor follow-ups',
  'Marathon training',
  'Wedding planning',
  'Home network',
  'Learning Japanese',
  'Book club',
  'Car maintenance log',
  'Grant application for the community library',
  'Photography portfolio',
  'Recipes',
  'Side project: plant-watering bot',
  'Apartment search Zagreb',
  'Podcast notes',
  'Family history research',
  'Client: Adriatic Boats website redesign',
  'Health and appointments',
  'Reading list',
  'Board game night',
  'Volunteering schedule',
];

const _icons = [
  'airplane-tilt',
  'notebook',
  'house',
  'currency-dollar',
  'sparkle',
  'rocket',
  'heartbeat',
  'gift',
  'cpu',
  'books',
  'book-open',
  'gear',
  'file-text',
  'camera',
  'fork-knife',
  'lightning',
  'map-pin',
  'music-note',
  'magnifying-glass',
  'briefcase',
  'pill',
  'books',
  'star',
  'calendar',
];

void main() {
  setUpAll(loadDesignGoldenFonts);

  final projects = [
    for (var i = 0; i < _names.length; i++)
      testProject(
        i + 1,
        _names[i],
        icon: _icons[i],
        legacyFolderId: i < 4 ? 100 + i : null,
      ),
  ];
  final conversations = [
    testConversation(1, 'Ferry times from Split to Stari Grad', projectId: 1),
    testConversation(2, 'Where to taste Plavac Mali on Pelješac', projectId: 1),
    testConversation(
      3,
      'Packing list for a week of island hopping',
      projectId: 1,
    ),
    testConversation(
      4,
      'Budget: apartments vs. hotels in Hvar town',
      projectId: 1,
    ),
  ];

  FakeWorkspaceFileStore tripFiles() {
    const scope = WorkspaceScopeBinding(projectId: 1);
    return FakeWorkspaceFileStore()
      ..seed(
        scope,
        '/project/AGENTS.md',
        '# Croatia trip\n\nTravelling 12–19 October with Ana. Budget about '
            '€1,800 for both, ferries over flights, no rental car on the '
            'islands.\n\n## Preferences\n\n- Quiet apartments, sea view if '
            'cheap\n- Konobas over restaurants\n- Keep each day to one '
            'ferry at most\n',
        mimeType: 'text/markdown',
      )
      ..seed(
        scope,
        '/project/itinerary.md',
        '# Day 1',
        mimeType: 'text/markdown',
      )
      ..seed(
        scope,
        '/project/bookings/ferries.csv',
        'date,route\n',
        mimeType: 'text/csv',
      )
      ..seed(
        scope,
        '/project/bookings/apartment-hvar.pdf',
        '%PDF-1.4',
        mimeType: 'application/pdf',
        actor: WorkspaceActor.user,
      )
      ..seed(
        scope,
        '/project/budget.xlsx',
        'xlsx',
        mimeType:
            'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      )
      ..seed(
        scope,
        '/project/.skills/ferry-times/SKILL.md',
        '---\nname: ferry-times\ndescription: Look up Jadrolinija and '
            'Kapetan Luka timetables and compare the next departures.\n---\n\n'
            'Open the timetable pages and read the next departures.\n',
      );
  }

  Future<void> pumpGolden(
    WidgetTester tester, {
    required Brightness brightness,
    required DesignGoldenFormFactor formFactor,
    required Widget home,
    FakeWorkspaceFileStore? store,
  }) async {
    prepareDesignGoldenViewport(tester, formFactor);
    await initTestPreferences();
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    await pumpDesignGolden(
      tester,
      brightness: brightness,
      formFactor: formFactor,
      overrides: [
        ...overrides,
        ...runtimeProjectOverrides(
          store: store ?? tripFiles(),
          projects: projects,
          conversations: conversations,
          chatCounts: {1: 4, 2: 12, 3: 1, 6: 7},
          fileCounts: {1: 4, 2: 31, 6: 3},
        ),
      ],
      home: home,
      // Riverpod pauses subscriptions under a disabled TickerMode; reduced
      // motion already stills every animation.
      tickerModeEnabled: true,
    );
    await tester.pump(const Duration(milliseconds: 50));
  }

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      final suffix = '${brightness.name}_${formFactor.name}';

      testWidgets('$suffix projects list', (tester) async {
        await pumpGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: const RuntimeProjectsScreen(),
        );
        await expectLater(
          find.byType(RuntimeProjectsScreen),
          matchesGoldenFile('goldens/runtime_projects_$suffix.png'),
        );
      });

      for (final tab in RuntimeProjectTab.values) {
        testWidgets('$suffix project ${tab.name}', (tester) async {
          await pumpGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            home: RuntimeProjectDetailScreen(projectId: 1, initialTab: tab),
          );
          await expectLater(
            find.byType(RuntimeProjectDetailScreen),
            matchesGoldenFile(
              'goldens/runtime_project_${tab.name}_$suffix.png',
            ),
          );
        });
      }

      testWidgets('$suffix instructions editor', (tester) async {
        await pumpGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: RuntimeProjectInstructionsScreen(
            projectId: 1,
            projectName: _names.first,
          ),
        );
        await expectLater(
          find.byType(RuntimeProjectInstructionsScreen),
          matchesGoldenFile(
            'goldens/runtime_project_instructions_editor_$suffix.png',
          ),
        );
      });
    }
  }
}
