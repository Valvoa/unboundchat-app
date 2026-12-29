// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_workspace_revisions_provider.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_run_detail.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/workspace/presentation/screens/workspace_file_viewer_screen.dart';

import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../unit/features/agent/presentation/runtime_v2/runtime_session_fixtures.dart';
import 'runtime_activity_test_support.dart';

// This fixture has no native workspace revision rows; keep its provider
// explicit so rendering cannot open a production database or remain loading.
final _emptyWorkspaceRevisions = agentRunWorkspaceRevisionsProvider
    .overrideWith(
      (_, _) => Stream.value(
        const AgentRunWorkspaceRevisionPage(
          items: [],
          total: 0,
          identity: LocalDataIdentity.guest(),
          generation: 0,
        ),
      ),
    );

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);
  for (final summary in [true, false]) {
    testWidgets('run detail explains the time cap ($summary)', (tester) async {
      final state = v2Timeline(
        summary ? AgentRunStatus.completed : AgentRunStatus.failed,
        reason: summary ? 'timeCapSummary' : 'timeCapNoSummary',
        resultMarkdown: summary ? 'Partial report.' : null,
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            _emptyWorkspaceRevisions,
            ...runtimeActivityOverrides(rows: const []),
            agentRunTimelineProvider(
              'run-41',
            ).overrideWithValue(AsyncData(state)),
          ],
          child: const Scaffold(
            body: SingleChildScrollView(
              child: RuntimeRunDetailBody(runSyncId: 'run-41'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text(
          summary
              ? 'Stopped at the work time limit — partial answer'
              : 'The turn reached its time limit without an answer.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('step limit'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  for (final destination in [
    '/project/report.md',
    '/project/report%20one.md',
    '</project/report one.md>',
    '/project/report.md "Full report"',
    '</project/report one.md> "Full report"',
    '/project/report\\(one\\).md "Full report"',
  ]) {
    testWidgets(
      'run final result opens valid Markdown destination $destination',
      (tester) async {
        tester.view.physicalSize = const Size(390, 1000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final spaced = destination.contains('one.md');
        final expectedPath = spaced
            ? '/project/report one.md'
            : destination.contains(r'\(one\)')
            ? '/project/report(one).md'
            : '/project/report.md';
        final store = FakeWorkspaceFileStore()
          ..seed(
            const WorkspaceScopeBinding(conversationId: 7, projectId: 31),
            expectedPath,
            '# Original run report\n\n[Original source](/chat/source.md)',
            mimeType: 'text/markdown',
          )
          ..seed(
            const WorkspaceScopeBinding(conversationId: 8, projectId: 32),
            expectedPath,
            '# Wrong run report',
            mimeType: 'text/markdown',
          )
          ..seed(
            const WorkspaceScopeBinding(conversationId: 7),
            '/chat/source.md',
            '# Original run source',
            mimeType: 'text/markdown',
          )
          ..seed(
            const WorkspaceScopeBinding(conversationId: 8),
            '/chat/source.md',
            '# Wrong run source',
            mimeType: 'text/markdown',
          );
        final state = v2Timeline(
          AgentRunStatus.completed,
          reason: 'completed',
          resultMarkdown: '[Open final report]($destination)',
        );
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              _emptyWorkspaceRevisions,
              ...workspaceOverrides(store),
              ...runtimeActivityOverrides(rows: const []),
              agentRunTimelineProvider(
                'run-41',
              ).overrideWithValue(AsyncData(state)),
              conversationProvider(7).overrideWith(
                (ref) async => buildTestConversation(
                  id: 7,
                ).copyWith(projectId: const Value(31)),
              ),
              conversationProvider(8).overrideWith(
                (ref) async => buildTestConversation(
                  id: 8,
                ).copyWith(projectId: const Value(32)),
              ),
            ],
            child: const Scaffold(
              body: SingleChildScrollView(
                child: RuntimeRunDetailBody(runSyncId: 'run-41'),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.textContaining('Open final report', findRichText: true),
        );
        await tester.tap(
          find.textContaining('Open final report', findRichText: true),
        );
        await tester.pumpAndSettle();
        final viewer = tester.widget<WorkspaceFileViewerScreen>(
          find.byType(WorkspaceFileViewerScreen).last,
        );
        expect(viewer.file.path.display, expectedPath);
        expect(viewer.file.conversationId, 7);
        expect(viewer.file.projectId, 31);
        expect(
          find.textContaining('Original run report', findRichText: true),
          findsOneWidget,
        );
        expect(
          find.textContaining('Wrong run report', findRichText: true),
          findsNothing,
        );
        await tester.tap(find.text('Original source'));
        await tester.pumpAndSettle();
        expect(
          find.textContaining('Original run source', findRichText: true),
          findsOneWidget,
        );
        expect(
          find.textContaining('Wrong run source', findRichText: true),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }
}
