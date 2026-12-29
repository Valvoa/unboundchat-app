// SPDX-License-Identifier: MIT
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/message_actions.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/services/clipboard/rich_clipboard_service.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

class _FalseRichClipboardService extends RichClipboardService {
  @override
  Future<bool> copyAsRichText(String markdownContent) async => false;
}

void main() {
  late List<Override> overrides;

  setUp(() async {
    await initTestPreferences();
    PlatformUI.debugIsDesktopOverride = true;
    overrides = [
      richClipboardServiceProvider.overrideWithValue(
        _FalseRichClipboardService(),
      ),
    ];
  });

  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
  });

  testWidgets(
    'message actions do not report success when rich copy returns false',
    (tester) async {
      final message = buildTestMessage(
        role: MessageRole.assistant,
        content: '**Formatted response**',
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: overrides,
          child: Scaffold(
            body: Builder(
              builder: (context) => MessageActions(
                message: message,
                colorScheme: Theme.of(context).colorScheme,
                isUser: false,
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Copy'));
      await tester.pump();

      expect(find.text('Copied to clipboard'), findsNothing);
    },
  );

  testWidgets('text context menu does not report success on false rich copy', (
    tester,
  ) async {
    final message = buildTestMessage(
      role: MessageRole.assistant,
      content: '**Formatted response**',
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: Scaffold(
          body: TextBubble(
            message: message,
            isUser: false,
            highlightQuery: 'Formatted',
          ),
        ),
      ),
    );

    await tester.tap(
      find.textContaining('Formatted', findRichText: true),
      buttons: kSecondaryMouseButton,
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Copy'));
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Copied to clipboard'), findsNothing);
  });
}
