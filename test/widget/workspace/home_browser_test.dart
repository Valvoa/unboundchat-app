// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/workspace/presentation/screens/home_browser_screen.dart';
import 'package:unboundchat/features/workspace/presentation/widgets/csv_table_view.dart';

import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/service_failure_logs.dart';
import '../../helpers/reduced_motion_test_app.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

const _home = WorkspaceScopeBinding();

FakeWorkspaceFileStore seededHome() => FakeWorkspaceFileStore()
  ..seed(
    _home,
    '/home/SOUL.md',
    '# Ada\n\nCalm and precise.',
    mimeType: 'text/markdown',
  )
  ..seed(
    _home,
    '/home/memory-archive.md',
    '# Memories before the upgrade\n\n## Preferences\n\n- Likes window seats',
    mimeType: 'text/markdown',
    actor: WorkspaceActor.migration,
  )
  ..seed(
    _home,
    '/home/trackers/meals.csv',
    'date,meal,kcal\n2026-09-27,"Pasta, pesto",640\n2026-09-28,Salad,320\n',
    mimeType: 'text/csv',
  )
  ..seed(_home, '/home/cron/job-1/last-output.txt', 'All quiet.');

void main() {
  setUp(() async => initTestPreferences());

  Future<FakeTransferPort> pumpHome(
    WidgetTester tester,
    FakeWorkspaceFileStore store,
  ) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final transfer = FakeTransferPort();
    await tester.pumpWidget(
      createReducedMotionTestApp(
        overrides: [
          ...overrides,
          ...workspaceOverrides(store, transfer: transfer),
          chatNowProvider.overrideWithValue(DateTime(2026, 9, 28, 12)),
        ],
        child: const HomeBrowserScreen(),
      ),
    );
    await tester.pumpAndSettle();
    return transfer;
  }

  testWidgets('lists Home with plain-language hints, folders first', (
    tester,
  ) async {
    await pumpHome(tester, seededHome());

    expect(find.text('cron'), findsOneWidget);
    expect(find.text('trackers'), findsOneWidget);
    expect(find.text('SOUL.md'), findsOneWidget);
    expect(
      find.text('Agent identity: who the agent is in every chat'),
      findsOneWidget,
    );
    expect(
      find.text('Things you log, one spreadsheet per topic'),
      findsOneWidget,
    );
    expect(
      tester.getTopLeft(find.text('cron')).dy,
      lessThan(tester.getTopLeft(find.text('SOUL.md')).dy),
    );
  });

  testWidgets('opens a tracker folder and shows the CSV as a table', (
    tester,
  ) async {
    await pumpHome(tester, seededHome());
    await tester.tap(find.text('trackers'));
    await tester.pumpAndSettle();
    expect(find.text('meals.csv'), findsOneWidget);

    await tester.tap(find.text('meals.csv'));
    await tester.pumpAndSettle();
    expect(find.byType(CsvTableView), findsOneWidget);
    expect(find.text('kcal'), findsOneWidget);
    expect(find.text('Pasta, pesto'), findsOneWidget);
    expect(find.text('640'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('media-preview-close')));
    await tester.pumpAndSettle();
    // The breadcrumb leads back to Home.
    expect(find.text('meals.csv'), findsOneWidget);
    await tester.tap(
      find.ancestor(
        of: find.text('Home').first,
        matching: find.byType(Interactive),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('SOUL.md'), findsOneWidget);
  });

  testWidgets('renders Markdown files', (tester) async {
    await pumpHome(tester, seededHome());
    await tester.tap(find.text('memory-archive.md'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Likes window seats'), findsOneWidget);
    expect(find.textContaining('# Memories'), findsNothing);
  });

  testWidgets('deleting a file asks first and says what is lost', (
    tester,
  ) async {
    final store = seededHome();
    await pumpHome(tester, store);

    await tester.tap(find.byTooltip('More actions for SOUL.md'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Delete this file?'), findsOneWidget);
    expect(
      find.textContaining("The agent can't read what you delete here"),
      findsOneWidget,
    );
    await tester.tap(find.text('Delete').last);
    await tester.pumpAndSettle();

    expect(store.calls, contains('delete:/home/SOUL.md'));
    expect(find.text('SOUL.md'), findsNothing);
  });

  testWidgets('delete confirmation refuses a replacement lifetime', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    final store = seededHome();
    await pumpHome(tester, store);
    await tester.tap(find.byTooltip('More actions for SOUL.md'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    await store.delete(
      _home,
      WorkspacePath.parse('/home/SOUL.md'),
      actor: WorkspaceActor.agent,
    );
    store.seed(_home, '/home/SOUL.md', 'replacement');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete').last);
    await tester.pumpAndSettle();
    expect(
      await store.readBytes(_home, WorkspacePath.parse('/home/SOUL.md')),
      'replacement'.codeUnits,
    );
    expect(
      logs,
      contains(
        allOf(
          contains('event=agent.runtime_workspace_file_action.failed'),
          contains('errorCode=workspace_revision_conflict'),
        ),
      ),
    );
  });

  testWidgets('deleting a folder deletes every file in it', (tester) async {
    final store = seededHome();
    await pumpHome(tester, store);

    await tester.tap(find.byTooltip('More actions for trackers'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Delete this folder?'), findsOneWidget);
    expect(find.textContaining('the file in it'), findsOneWidget);
    await tester.tap(find.text('Delete').last);
    await tester.pumpAndSettle();
    expect(store.calls, contains('delete:/home/trackers/meals.csv'));
    expect(find.text('trackers'), findsNothing);
  });

  testWidgets('renames within the folder', (tester) async {
    final store = seededHome();
    await pumpHome(tester, store);
    await tester.tap(find.byTooltip('More actions for SOUL.md'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), 'IDENTITY.md');
    await tester.tap(find.text('Rename').last);
    await tester.pumpAndSettle();
    expect(store.calls, contains('move:/home/SOUL.md->/home/IDENTITY.md'));
    expect(find.text('IDENTITY.md'), findsOneWidget);
  });

  testWidgets('shows versions and restores an older one', (tester) async {
    final store = seededHome()
      ..seed(_home, '/home/SOUL.md', '# Ada v2', mimeType: 'text/markdown');
    await pumpHome(tester, store);
    await tester.tap(find.byTooltip('More actions for SOUL.md'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Version history'));
    await tester.pumpAndSettle();

    expect(find.text('Version 2'), findsOneWidget);
    // CapabilityTag renders its label upper-case (Open Rail).
    expect(find.text('CURRENT'), findsOneWidget);
    expect(find.text('Version 1'), findsOneWidget);
    await tester.tap(find.text('Restore'));
    await tester.pumpAndSettle();

    final bytes = await store.readBytes(
      _home,
      WorkspacePath.parse('/home/SOUL.md'),
    );
    expect(String.fromCharCodes(bytes), startsWith('# Ada\n'));
    expect(find.text('Version 1 is the current version again'), findsOneWidget);
  });

  testWidgets('saves or shares a copy', (tester) async {
    final transfer = await pumpHome(tester, seededHome());
    await tester.tap(find.byTooltip('More actions for SOUL.md'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save or share a copy'));
    await tester.pumpAndSettle();
    expect(transfer.exported, ['SOUL.md']);
  });
}
