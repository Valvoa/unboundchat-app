// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/workspace/presentation/screens/workspace_file_viewer_screen.dart';

import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  for (final dark in [false, true]) {
    for (final desktop in [false, true]) {
      testWidgets(
        'report and source links keep chat ownership ($dark, $desktop)',
        (tester) async {
          PlatformUI.debugIsDesktopOverride = desktop;
          tester.view.physicalSize = Size(desktop ? 1100 : 390, 850);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final store = FakeWorkspaceFileStore()
            ..seed(
              const WorkspaceScopeBinding(conversationId: 7),
              '/chat/research/report.md',
              '# Verified research report\n\n[Source evidence](sources/source%20one.md)',
              mimeType: 'text/markdown',
            )
            ..seed(
              const WorkspaceScopeBinding(conversationId: 8),
              '/chat/research/report.md',
              '# Other chat report',
              mimeType: 'text/markdown',
            );
          store.seed(
            const WorkspaceScopeBinding(conversationId: 7),
            '/chat/research/sources/source one.md',
            '# Primary source evidence',
            mimeType: 'text/markdown',
          );
          final message = buildTestMessage(
            conversationId: 7,
            role: MessageRole.assistant,
            content: '[Open full report](./research/report.md)',
          );
          await tester.pumpWidget(
            createTestApp(
              overrides: workspaceOverrides(store),
              theme: (dark ? AppTheme.dark : AppTheme.light).copyWith(
                platform: desktop
                    ? TargetPlatform.linux
                    : TargetPlatform.android,
              ),
              child: Scaffold(
                body: TextBubble(message: message, isUser: false),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('Open full report'));
          await tester.pumpAndSettle();
          expect(find.byType(WorkspaceFileViewerScreen), findsOneWidget);
          expect(
            find.textContaining('Verified research report', findRichText: true),
            findsOneWidget,
          );
          expect(
            find.textContaining('Other chat report', findRichText: true),
            findsNothing,
          );
          await tester.tap(find.text('Source evidence'));
          await tester.pumpAndSettle();
          expect(
            find.textContaining('Primary source evidence', findRichText: true),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
}
