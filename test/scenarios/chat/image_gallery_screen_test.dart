// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/screens/image_gallery_screen.dart';

import '../../helpers/test_data_builders.dart';
import '../_harness/scenario_harness.dart';

void main() {
  group('ImageGalleryScreen scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: db) = createTestOverrides();
      final conv = await insertTestConversation(db, title: 'Gallery test');

      try {
        await renderAndAssertHealthy(
          tester,
          child: ImageGalleryScreen(conversationId: conv.id),
          overrides: [...overrides, ...streamOverrides()],
          screenName: 'ImageGalleryScreen',
        );
      } finally {
        await db.close();
      }
    });
  });
}
