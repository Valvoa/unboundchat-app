// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  for (final autofocus in [false, true]) {
    testWidgets('composer first-frame autofocus is opt-in: $autofocus', (
      tester,
    ) async {
      await initTestPreferences();
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      await tester.pumpWidget(
        createTestApp(
          overrides: [...overrides, ...streamOverrides()],
          child: Scaffold(
            body: ChatInput(
              autofocus: autofocus,
              attachmentOwner: const ValueKey('autofocus-test'),
              onSend: (_, _, {onAccepted}) => true,
            ),
          ),
        ),
      );
      // Flush focus's microtask after the first frame, without advancing time.
      await tester.pump();
      final editable = tester.widget<EditableText>(find.byType(EditableText));
      expect(editable.focusNode.hasFocus, autofocus);

      editable.focusNode.unfocus();
      await tester.pump();
      tester.element(find.byType(ChatInput)).markNeedsBuild();
      await tester.pump();
      expect(editable.focusNode.hasFocus, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  }
}
