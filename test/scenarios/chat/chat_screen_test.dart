// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';

import '../../helpers/test_models.dart';
import '../_harness/scenario_harness.dart';

void main() {
  group('ChatScreen scenario', () {
    setUp(() async {
      await initTestPreferences(
        values: {'last_used_model_key': testModelGpt4o.uniqueKey},
      );
    });

    testWidgets(
      'new chat renders without crash and has no missing-l10n markers',
      (tester) async {
        final (overrides: overrides, db: _) = createTestOverrides();
        await renderAndAssertHealthy(
          tester,
          child: const ChatScreen(),
          overrides: [...overrides, ...streamOverrides()],
          screenName: 'ChatScreen',
        );
      },
    );
  });
}
