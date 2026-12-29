// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/workspace/presentation/providers/workspace_browser_providers.dart';
import 'package:unboundchat/features/workspace/presentation/screens/home_browser_screen.dart';
import 'package:unboundchat/features/workspace/presentation/screens/workspace_file_viewer_screen.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

const _home = WorkspaceScopeBinding();

/// Representative fixture data (not live availability): what Home holds a
/// few weeks after the upgrade.
FakeWorkspaceFileStore seededHome() {
  final meals = StringBuffer('date,meal,kcal,protein_g,notes\n');
  const dishes = [
    ('Oats with berries', 420, 14, ''),
    ('Pasta, pesto and salad', 640, 21, 'dinner out'),
    ('Chicken wrap', 530, 38, ''),
    ('Greek yoghurt', 180, 17, 'snack'),
    ('Black risotto', 710, 29, 'Split, konoba'),
  ];
  for (var day = 1; day <= 25; day++) {
    final dish = dishes[day % dishes.length];
    meals.writeln(
      '2026-09-${day.toString().padLeft(2, '0')},"${dish.$1}",${dish.$2},'
      '${dish.$3},${dish.$4}',
    );
  }
  final at = DateTime(2026, 9, 27, 21, 4);
  return FakeWorkspaceFileStore(now: DateTime(2026, 9, 28, 10))
    ..seed(
      _home,
      '/home/SOUL.md',
      '# Ada\n\nCalm and precise.',
      mimeType: 'text/markdown',
      actor: WorkspaceActor.user,
      at: DateTime(2026, 9, 2),
    )
    ..seed(
      _home,
      '/home/memory-archive.md',
      '# Memories saved before the upgrade\n\n'
          '## Preferences\n\n'
          '- Prefers window seats on trains and ferries (2026-03-14)\n'
          '- Writes in British English at work (2026-05-02)\n\n'
          '## Facts\n\n'
          '- Allergic to walnuts (2025-11-20)\n'
          '- Works at Adriatic Boats as a product designer (2026-01-08)\n\n'
          '## Decisions\n\n'
          '- Chose the Pelješac route over Dubrovnik for October (2026-08-30)\n',
      mimeType: 'text/markdown',
      actor: WorkspaceActor.migration,
      at: DateTime(2026, 9, 1),
    )
    ..seed(
      _home,
      '/home/trackers/meals.csv',
      meals.toString(),
      mimeType: 'text/csv',
      at: at,
    )
    ..seed(
      _home,
      '/home/trackers/expenses.csv',
      'date,amount\n',
      mimeType: 'text/csv',
      at: at,
    )
    ..seed(
      _home,
      '/home/trackers/running.csv',
      'date,km\n',
      mimeType: 'text/csv',
      at: at,
    )
    ..seed(_home, '/home/cron/ferry-price-watch/last-output.txt', '[SILENT]')
    ..seed(_home, '/home/cron/weekly-review/last-output.txt', 'Done.');
}

void main() {
  setUpAll(loadDesignGoldenFonts);

  Future<void> pumpGolden(
    WidgetTester tester, {
    required Brightness brightness,
    required DesignGoldenFormFactor formFactor,
    required Widget home,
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
        ...workspaceOverrides(seededHome()),
        chatNowProvider.overrideWithValue(DateTime(2026, 9, 28, 10)),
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

      testWidgets('$suffix Home browser', (tester) async {
        await pumpGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: const HomeBrowserScreen(),
        );
        await expectLater(
          find.byType(HomeBrowserScreen),
          matchesGoldenFile('goldens/home_browser_$suffix.png'),
        );
      });

      testWidgets('$suffix CSV preview', (tester) async {
        await pumpGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: WorkspaceFileViewerScreen(
            file: WorkspaceLocation.home(
              WorkspacePath.parse('/home/trackers/meals.csv'),
            ),
            mimeType: 'text/csv',
          ),
        );
        await expectLater(
          find.byType(WorkspaceFileViewerScreen),
          matchesGoldenFile('goldens/home_csv_preview_$suffix.png'),
        );
      });

      testWidgets('$suffix Markdown preview', (tester) async {
        await pumpGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: WorkspaceFileViewerScreen(
            file: WorkspaceLocation.home(
              WorkspacePath.parse('/home/memory-archive.md'),
            ),
            mimeType: 'text/markdown',
          ),
        );
        await expectLater(
          find.byType(WorkspaceFileViewerScreen),
          matchesGoldenFile('goldens/home_markdown_preview_$suffix.png'),
        );
      });
    }
  }
}
