// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/workspace/presentation/providers/workspace_browser_providers.dart';
import 'package:unboundchat/features/workspace/presentation/widgets/workspace_browser_view.dart';
import 'package:unboundchat/features/workspace/presentation/widgets/workspace_entry_row.dart';
import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/test_app.dart';

class _FailingPageStore extends FakeWorkspaceFileStore {
  @override
  Future<WorkspaceFolderPage> listFolderPage(
    WorkspaceScopeBinding scope,
    WorkspacePath dir, {
    WorkspaceFolderCursor? after,
    int limit = 500,
  }) {
    if (after != null) throw StateError('private-failure-content');
    return super.listFolderPage(scope, dir, limit: limit);
  }
}

void main() {
  setUp(initTestPreferences);
  for (final dark in [false, true]) {
    for (final width in [390.0, 1200.0]) {
      testWidgets(
        '1200 entries append without moving scroll dark=$dark width=$width',
        (tester) async {
          tester.view.physicalSize = Size(width, 900);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final store = FakeWorkspaceFileStore();
          for (var i = 0; i < 1200; i++) {
            store.seed(
              const WorkspaceScopeBinding(),
              '/home/large/f${i.toString().padLeft(4, '0')}.txt',
              'fixture',
            );
          }
          await tester.pumpWidget(
            createTestApp(
              overrides: [
                ...workspaceOverrides(store),
                chatNowProvider.overrideWithValue(DateTime(2026, 11, 13)),
              ],
              theme: dark ? AppTheme.dark : AppTheme.light,
              child: Scaffold(
                body: MediaQuery(
                  data: MediaQueryData(
                    size: Size(width, 900),
                    textScaler: const TextScaler.linear(2),
                    disableAnimations: true,
                  ),
                  child: WorkspaceBrowserView(
                    root: WorkspaceLocation.home(
                      WorkspacePath.parse('/home/large'),
                    ),
                    rootLabel: 'Files',
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.byType(WorkspaceEntryRow), findsNWidgets(500));
          final list = find.byType(ListView);
          ScrollPosition position() => tester
              .state<ScrollableState>(
                find.descendant(of: list, matching: find.byType(Scrollable)),
              )
              .position;
          position().jumpTo(position().maxScrollExtent);
          await tester.pumpAndSettle();
          expect(find.text('Showing first 500'), findsOneWidget);
          final semantics = tester.ensureSemantics();
          expect(
            find.bySemanticsLabel('Showing first 500, Show more'),
            findsOneWidget,
          );
          final offset = position().pixels;
          await tester.tap(find.text('Show more'));
          await tester.pumpAndSettle();
          expect(find.byType(WorkspaceEntryRow), findsNWidgets(1000));
          expect(position().pixels, offset);
          position().jumpTo(position().maxScrollExtent);
          await tester.pumpAndSettle();
          // The entire progress row is one keyboard action target.
          Focus.of(
            tester.element(find.text('Showing first 1000')),
          ).requestFocus();
          await tester.pump();
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pumpAndSettle();
          expect(find.byType(WorkspaceEntryRow), findsNWidgets(1200));
          expect(find.text('Show more'), findsNothing);
          semantics.dispose();
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets('failed next page logs and retains the loaded window for retry', (
    tester,
  ) async {
    final store = _FailingPageStore();
    for (var i = 0; i < 501; i++) {
      store.seed(
        const WorkspaceScopeBinding(),
        '/home/f${i.toString().padLeft(4, '0')}.txt',
        'fixture',
      );
    }
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...workspaceOverrides(store),
          chatNowProvider.overrideWithValue(DateTime(2026, 11, 13)),
        ],
        child: Scaffold(
          body: WorkspaceBrowserView(
            root: WorkspaceLocation.home(WorkspacePath.parse('/home')),
            rootLabel: 'Home',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final position = tester
        .state<ScrollableState>(
          find.descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          ),
        )
        .position;
    position.jumpTo(position.maxScrollExtent);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show more'));
    await tester.pumpAndSettle();
    expect(find.byType(WorkspaceEntryRow), findsNWidgets(500));
    expect(find.text('Show more'), findsOneWidget);
    expect(logs.join('\n'), contains('name=workspace_folder_page'));
    expect(logs.join('\n'), contains('errorRuntimeType=StateError'));
    expect(logs.join('\n'), isNot(contains('private-failure-content')));
  });

  for (final dark in [false, true]) {
    for (final width in [390.0, 1200.0]) {
      testWidgets('6000-node tree notice dark=$dark width=$width', (
        tester,
      ) async {
        tester.view.physicalSize = Size(width, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final store = FakeWorkspaceFileStore();
        for (var i = 0; i < 6000; i++) {
          store.seed(
            const WorkspaceScopeBinding(),
            '/home/${i < 5000 ? 'first' : 'last'}/f${i.toString().padLeft(4, '0')}.txt',
            'fixture',
          );
        }
        await tester.pumpWidget(
          createTestApp(
            theme: dark ? AppTheme.dark : AppTheme.light,
            overrides: [
              ...workspaceOverrides(store),
              chatNowProvider.overrideWithValue(DateTime(2026, 11, 13)),
            ],
            child: Scaffold(
              body: MediaQuery(
                data: MediaQueryData(
                  size: Size(width, 900),
                  textScaler: const TextScaler.linear(2),
                  disableAnimations: true,
                ),
                child: WorkspaceBrowserView(
                  root: WorkspaceLocation.home(WorkspacePath.parse('/home')),
                  rootLabel: 'Home',
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text('Some items are hidden. Open this folder to see them.'),
          findsOneWidget,
        );
        await tester.tap(find.text('last'));
        await tester.pumpAndSettle();
        expect(find.byType(WorkspaceEntryRow), findsNWidgets(500));
        expect(find.text('Showing first 500'), findsOneWidget);
        expect(
          find.text('Some items are hidden. Open this folder to see them.'),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      });
    }
  }
}
