// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/assistant_remote_image.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/workspace/presentation/screens/workspace_file_viewer_screen.dart';

import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

// N20 (phone check 1.5.157): GPT-6.1 Sol's image_generate saved the picture to
// /chat/images/<call>-generated-image.png and the answer only linked it, so
// the chat showed "Your lighthouse at dusk" as a link and no image.
const _imagePath = '/chat/images/call_duVaj3o-generated-image.png';
const _label = 'Your lighthouse at dusk';
const _chat = WorkspaceScopeBinding(conversationId: 7);

Uint8List _png() =>
    Uint8List.fromList(img.encodePng(img.Image(width: 4, height: 3)));

void main() {
  late FakeWorkspaceFileStore store;

  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = false;
    store = FakeWorkspaceFileStore();
    await store.writeBytes(
      _chat,
      WorkspacePath.parse(_imagePath),
      _png(),
      mimeType: 'image/png',
      actor: WorkspaceActor.agent,
    );
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  Future<void> pumpAnswer(
    WidgetTester tester,
    String content, {
    bool desktop = false,
    MessageTextRichContentPolicy policy = MessageTextRichContentPolicy.full,
  }) async {
    PlatformUI.debugIsDesktopOverride = desktop;
    await tester.pumpWidget(
      createTestApp(
        overrides: workspaceOverrides(store),
        theme: AppTheme.light.copyWith(
          platform: desktop ? TargetPlatform.linux : TargetPlatform.android,
        ),
        child: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(
              width: 360,
              child: TextBubble(
                message: buildTestMessage(
                  conversationId: 7,
                  role: MessageRole.assistant,
                  content: content,
                ),
                isUser: false,
                richContentPolicy: policy,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder workspaceImage() => find.byWidgetPredicate(
    (widget) =>
        widget is Image &&
        switch (widget.image) {
          MemoryImage() => true,
          ResizeImage(:final imageProvider) => imageProvider is MemoryImage,
          _ => false,
        },
  );

  for (final desktop in [false, true]) {
    testWidgets('a linked generated image shows inline and opens the viewer '
        '(desktop=$desktop)', (tester) async {
      final semantics = tester.ensureSemantics();
      await pumpAnswer(tester, '[$_label]($_imagePath)', desktop: desktop);

      expect(workspaceImage(), findsOneWidget);
      expect(
        find.textContaining(_label, findRichText: true),
        findsNothing,
        reason: 'the link label becomes the image description',
      );
      expect(
        find.bySemanticsLabel(_label),
        findsOneWidget,
        reason: 'a screen reader names the image by the answer\'s label',
      );
      expect(
        tester.getSemantics(find.bySemanticsLabel(_label)),
        isSemantics(
          label: _label,
          isImage: true,
          isButton: true,
          hasTapAction: true,
        ),
      );

      await tester.tap(workspaceImage());
      await tester.pumpAndSettle();
      expect(find.byType(WorkspaceFileViewerScreen), findsOneWidget);
      expect(find.text('call_duVaj3o-generated-image.png'), findsOneWidget);
      expect(tester.takeException(), isNull);
      semantics.dispose();
    });
  }

  testWidgets('the screen reader can open the image from its action', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await pumpAnswer(
      tester,
      'Here it is:\n\n[$_label](images/call_duVaj3o-'
      'generated-image.png)',
    );

    expect(workspaceImage(), findsOneWidget);
    final node = tester.getSemantics(find.bySemanticsLabel(_label));
    node.owner!.performAction(node.id, SemanticsAction.tap);
    await tester.pumpAndSettle();
    expect(find.byType(WorkspaceFileViewerScreen), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('an image the model embedded by path renders the same way', (
    tester,
  ) async {
    await pumpAnswer(
      tester,
      'The lighthouse:\n\n![$_label]($_imagePath)\n\nEnjoy.',
    );

    expect(workspaceImage(), findsOneWidget);
    expect(find.textContaining('Enjoy.', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a missing generated image says it could not load', (
    tester,
  ) async {
    await pumpAnswer(tester, '[$_label](/chat/images/call_gone-image.png)');

    expect(workspaceImage(), findsNothing);
    expect(find.text('Failed to load image'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('other workspace files and remote images keep their surfaces', (
    tester,
  ) async {
    store.seed(_chat, '/chat/report.md', '# Report', mimeType: 'text/markdown');
    await pumpAnswer(
      tester,
      '# Findings\n\nSee [the report](/chat/report.md).\n\n'
      '![Bridge](https://example.com/bridge.png) [1]\n\n'
      '[1]: https://example.com/source',
    );

    expect(workspaceImage(), findsNothing);
    expect(find.textContaining('the report', findRichText: true), findsWidgets);
    expect(find.byType(AssistantRemoteImage), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Hermes text keeps a workspace image as a plain link', (
    tester,
  ) async {
    await pumpAnswer(
      tester,
      '[$_label]($_imagePath)',
      policy: MessageTextRichContentPolicy.nativeUi,
    );

    expect(workspaceImage(), findsNothing);
    expect(find.textContaining(_label, findRichText: true), findsWidgets);
  });
}
