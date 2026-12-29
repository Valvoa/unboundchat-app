// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpt_markdown/custom_widgets/unordered_ordered_list.dart';
import 'package:gpt_markdown/custom_widgets/custom_rb_cb.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/code_bubble.dart';

import '../../helpers/test_app.dart';

void main() {
  testWidgets('literal fence characters survive parsing and code copy', (
    tester,
  ) async {
    await initTestPreferences();
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: const Scaffold(
          body: TextBubble.content(
            content: '```python\nprint("```")\n```',
            isUser: false,
          ),
        ),
      ),
    );
    expect(
      tester.widget<CodeBubble>(find.byType(CodeBubble)).code.trim(),
      'print("```")',
    );
  });

  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = true;
  });
  tearDown(() => PlatformUI.debugIsDesktopOverride = null);

  testWidgets('task lists have checkboxes without extra list markers', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [],
        child: const Scaffold(
          body: TextBubble(
            message: null,
            contentOverride: '# Packing\n\n- [x] Coat\n- [ ] Water',
            isUser: false,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(
      find.byType(UnorderedListView),
      findsNothing,
      reason: 'A checkbox is already the marker',
    );
    expect(find.byType(CustomCb), findsNWidgets(2));
    expect(find.textContaining('Coat', findRichText: true), findsOneWidget);
  });
}
