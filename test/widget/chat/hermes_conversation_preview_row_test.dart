// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_list_item_row.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_previews.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/shared/providers/app_localizations_provider.dart';

import '../../helpers/hermes_conversation_preview_fixture.dart';
import '../../helpers/test_app.dart';

void main() {
  for (final encrypted in [false, true]) {
    testWidgets(
      '${encrypted ? 'Encrypted' : 'Simple'} row shows readable saved text',
      (tester) async {
        final f = HermesConversationPreviewFixture(encrypted: encrypted);
        addTearDown(f.db.close);
        late final ProviderContainer container;
        late final Map<int, String?> previews;
        await tester.runAsync(() async {
          await f.init();
          await f.repository.queueText(
            conversationId: f.conversationId,
            text: 'Please check my sources',
          );
          await f.receive(
            '📚 skill_view([\'name\'])\n{"name": "health-information"}',
          );
          container = ProviderContainer(
            overrides: [
              databaseProvider.overrideWithValue(f.db),
              appLocalizationsProvider.overrideWithValue(AppLocalizationsEn()),
            ],
          );
          container.listen(hermesConversationPreviewsProvider, (_, _) {});
          previews = await container.read(
            hermesConversationPreviewsProvider.future,
          );
        });
        addTearDown(container.dispose);
        final rows = await tester.runAsync(
          () => ConversationListProjection(
            f.db,
          ).watch(hermesPreviews: previews).first,
        );
        await tester.pumpWidget(
          createTestApp(
            overrides: [],
            child: Scaffold(
              body: ConversationListItemRow(
                item: rows!.single,
                now: DateTime.utc(2026, 10, 31),
                onTap: () {},
                onActions: () {},
                onDelete: () async {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Please check my sources'), findsOneWidget);
        expect(find.textContaining('skill_view'), findsNothing);
        expect(find.textContaining('health-information'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
