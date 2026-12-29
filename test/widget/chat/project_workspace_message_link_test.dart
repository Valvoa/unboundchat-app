// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/database/database.dart' show Conversation;
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_link_opener.dart';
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

  test(
    'CommonMark destination normalization preserves one decode and confinement',
    () {
      final destinations = {
        '</project/report one.md> "Full report"': '/project/report one.md',
        '/project/report.md "Full report"': '/project/report.md',
        '</chat/source%23one.md>': '/chat/source#one.md',
        '</chat/source%3Fone.md>': '/chat/source?one.md',
        '</chat/source%2520one.md>': '/chat/source%20one.md',
        '/chat/source%22one.md': '/chat/source"one.md',
        '</chat/žuti izvještaj.md>': '/chat/žuti izvještaj.md',
        '/chat/report\\(one\\).md "Title"': '/chat/report(one).md',
      };
      for (final entry in destinations.entries) {
        expect(resolveWorkspaceMessageLink(entry.key)?.display, entry.value);
      }
      for (final invalid in [
        '<%2e%2e/private.md>',
        '<//example.com/private.md>',
        '<file:///chat/report.md>',
        '</chat/report.md> unexpected trailing data',
        '</chat/%00report.md>',
      ]) {
        expect(resolveWorkspaceMessageLink(invalid), isNull, reason: invalid);
      }
    },
  );

  test(
    'platform link failures log type without URL or exception content',
    () async {
      const channel = MethodChannel('plugins.flutter.io/url_launcher');
      const marker = 'synthetic-private-link-marker';
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'launch') {
              throw PlatformException(
                code: 'synthetic_failure',
                message: marker,
              );
            }
            return true;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      openMessageLink('https://example.org/$marker');
      await pumpEventQueue();
      expect(lines.join(' '), contains('chat.message_link_open.degraded'));
      expect(lines.join(' '), contains('errorRuntimeType=ApplicationError'));
      expect(lines.join(' '), isNot(contains(marker)));
    },
  );

  for (final dark in [false, true]) {
    for (final desktop in [false, true]) {
      testWidgets(
        'project report and recursive links keep original chat/project ($dark, $desktop)',
        (tester) async {
          PlatformUI.debugIsDesktopOverride = desktop;
          tester.view.physicalSize = Size(desktop ? 1100 : 390, 850);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          const owner = WorkspaceScopeBinding(conversationId: 7, projectId: 31);
          const other = WorkspaceScopeBinding(conversationId: 8, projectId: 32);
          final store = FakeWorkspaceFileStore();
          for (final scope in [owner, other]) {
            final correct = scope.conversationId == 7;
            store.seed(
              scope,
              '/project/research/report one.md',
              '# ${correct ? 'Original' : 'Wrong'} project report\n\n[Project source](sources/source%20one.md)',
              mimeType: 'text/markdown',
            );
            store.seed(
              scope,
              '/project/research/sources/source one.md',
              '# ${correct ? 'Original' : 'Wrong'} project source\n\n[Chat evidence](/chat/evidence.md)',
              mimeType: 'text/markdown',
            );
            store.seed(
              scope,
              '/chat/evidence.md',
              '# ${correct ? 'Original' : 'Wrong'} chat evidence\n\n[More project evidence](/project/extra.md)',
              mimeType: 'text/markdown',
            );
            store.seed(
              scope,
              '/project/extra.md',
              '# ${correct ? 'Original' : 'Wrong'} extra evidence',
              mimeType: 'text/markdown',
            );
          }
          var originalLookups = 0;
          final original = buildTestConversation(
            id: 7,
          ).copyWith(projectId: const Value(31));
          final another = buildTestConversation(
            id: 8,
          ).copyWith(projectId: const Value(32));
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                ...workspaceOverrides(store),
                conversationProvider(7).overrideWith((ref) async {
                  originalLookups++;
                  return original;
                }),
                conversationProvider(8).overrideWith((ref) async => another),
              ],
              theme: (dark ? AppTheme.dark : AppTheme.light).copyWith(
                platform: desktop
                    ? TargetPlatform.linux
                    : TargetPlatform.android,
              ),
              child: Consumer(
                builder: (context, ref, _) {
                  // A different conversation is already loaded by the surrounding UI.
                  ref.watch(conversationProvider(8));
                  return Scaffold(
                    body: TextBubble(
                      message: buildTestMessage(
                        conversationId: 7,
                        role: MessageRole.assistant,
                        content:
                            '[Open project report](</project/research/report one.md> "Full report")',
                      ),
                      isUser: false,
                    ),
                  );
                },
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(originalLookups, 0);
          final steps = {
            'Open project report': 'Original project report',
            'Project source': 'Original project source',
            'Chat evidence': 'Original chat evidence',
            'More project evidence': 'Original extra evidence',
          };
          for (final step in steps.entries) {
            await tester.tap(find.text(step.key));
            await tester.pumpAndSettle();
            final actualViewer = tester.widget<WorkspaceFileViewerScreen>(
              find.byType(WorkspaceFileViewerScreen).last,
            );
            if (step.key == 'Open project report') {
              expect(
                actualViewer.file.path.display,
                '/project/research/report one.md',
              );
            }
            expect(
              find.textContaining(step.value, findRichText: true),
              findsOneWidget,
            );
            expect(
              find.textContaining('Wrong', findRichText: true),
              findsNothing,
            );
            final viewer = tester.widget<WorkspaceFileViewerScreen>(
              find.byType(WorkspaceFileViewerScreen).last,
            );
            expect(viewer.file.conversationId, 7);
            expect(viewer.file.projectId, 31);
          }
          expect(originalLookups, 1);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets(
    'chat report resolves its project only on recursive project link',
    (tester) async {
      final store = FakeWorkspaceFileStore()
        ..seed(
          const WorkspaceScopeBinding(conversationId: 7),
          '/chat/report.md',
          '# Chat report\n\n[Project evidence](/project/source.md)',
          mimeType: 'text/markdown',
        )
        ..seed(
          const WorkspaceScopeBinding(projectId: 31),
          '/project/source.md',
          '# Correct project source',
          mimeType: 'text/markdown',
        );
      var lookups = 0;
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...workspaceOverrides(store),
            conversationProvider(7).overrideWith((ref) async {
              lookups++;
              return buildTestConversation(
                id: 7,
              ).copyWith(projectId: const Value(31));
            }),
          ],
          child: Scaffold(
            body: TextBubble(
              message: buildTestMessage(
                conversationId: 7,
                role: MessageRole.assistant,
                content: '[Open chat report](/chat/report.md)',
              ),
              isUser: false,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open chat report'));
      await tester.pumpAndSettle();
      expect(lookups, 0);
      await tester.tap(find.text('Project evidence'));
      await tester.pumpAndSettle();
      expect(lookups, 1);
      expect(
        find.textContaining('Correct project source', findRichText: true),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('recursive Markdown preview opens angle-wrapped titled source', (
    tester,
  ) async {
    final store = FakeWorkspaceFileStore()
      ..seed(
        const WorkspaceScopeBinding(conversationId: 7),
        '/chat/report.md',
        '# Report\n\n[Source evidence](<sources/source one.md> "Evidence title")',
        mimeType: 'text/markdown',
      )
      ..seed(
        const WorkspaceScopeBinding(conversationId: 7),
        '/chat/sources/source one.md',
        '# Original source evidence',
        mimeType: 'text/markdown',
      );
    await tester.pumpWidget(
      createTestApp(
        overrides: workspaceOverrides(store),
        child: Scaffold(
          body: TextBubble(
            message: buildTestMessage(
              conversationId: 7,
              role: MessageRole.assistant,
              content: '[Open report](/chat/report.md)',
            ),
            isUser: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open report'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.textContaining('Source evidence', findRichText: true),
    );
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Original source evidence', findRichText: true),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  for (final sourceLink in [
    '[Source `evidence`](<sources/source one.md> "Evidence title")',
    '[Source evidence](\n<sources/source one.md>\n"Evidence title"\n)',
  ]) {
    testWidgets(
      'recursive preview resolves code-label or multiline source $sourceLink',
      (tester) async {
        final store = FakeWorkspaceFileStore()
          ..seed(
            const WorkspaceScopeBinding(conversationId: 7),
            '/chat/report.md',
            '# Report\n\n$sourceLink',
            mimeType: 'text/markdown',
          )
          ..seed(
            const WorkspaceScopeBinding(conversationId: 7),
            '/chat/sources/source one.md',
            '# Verified original source',
            mimeType: 'text/markdown',
          );
        await tester.pumpWidget(
          createTestApp(
            overrides: workspaceOverrides(store),
            child: Scaffold(
              body: TextBubble(
                message: buildTestMessage(
                  conversationId: 7,
                  role: MessageRole.assistant,
                  content: '[Open report](/chat/report.md)',
                ),
                isUser: false,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Open report'));
        await tester.pumpAndSettle();
        await tester.tap(find.textContaining('Source', findRichText: true));
        await tester.pumpAndSettle();
        expect(
          find.textContaining('Verified original source', findRichText: true),
          findsOneWidget,
        );
        final viewer = tester.widget<WorkspaceFileViewerScreen>(
          find.byType(WorkspaceFileViewerScreen).last,
        );
        expect(viewer.file.path.display, '/chat/sources/source one.md');
        expect(viewer.file.conversationId, 7);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'timed-out ownership lookup cannot open after its late completion',
    (tester) async {
      final ownership = Completer<Conversation?>();
      final store = FakeWorkspaceFileStore();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...workspaceOverrides(store),
            conversationProvider(7).overrideWith((ref) => ownership.future),
          ],
          child: Scaffold(
            body: TextBubble(
              message: buildTestMessage(
                conversationId: 7,
                role: MessageRole.assistant,
                content: '[Project source](/project/source.md)',
              ),
              isUser: false,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Project source'));
      await tester.pump();
      await tester.pump(
        InteractionBudgets.storage + const Duration(milliseconds: 1),
      );
      expect(find.byType(WorkspaceFileViewerScreen), findsNothing);
      ownership.complete(
        buildTestConversation(id: 7).copyWith(projectId: const Value(31)),
      );
      await tester.pumpAndSettle();
      expect(find.byType(WorkspaceFileViewerScreen), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  for (final unavailable in ['no_project', 'lookup_error']) {
    testWidgets('project link fails closed when ownership is $unavailable', (
      tester,
    ) async {
      final store = FakeWorkspaceFileStore()
        ..seed(
          const WorkspaceScopeBinding(projectId: 31),
          '/project/source.md',
          '# Must not read this project',
          mimeType: 'text/markdown',
        );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...workspaceOverrides(store),
            conversationProvider(7).overrideWith((ref) async {
              if (unavailable == 'lookup_error') {
                throw StateError('synthetic lookup failure');
              }
              return buildTestConversation(id: 7);
            }),
          ],
          child: Scaffold(
            body: TextBubble(
              message: buildTestMessage(
                conversationId: 7,
                role: MessageRole.assistant,
                content: '[Project source](/project/source.md)',
              ),
              isUser: false,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Project source'));
      await tester.pumpAndSettle();
      expect(find.byType(WorkspaceFileViewerScreen), findsNothing);
      expect(find.textContaining('Must not read this project'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }
}
