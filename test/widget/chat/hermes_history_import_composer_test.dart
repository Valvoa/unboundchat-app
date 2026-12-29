// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'helpers/hermes_rich_message_fixture.dart';

void main() {
  for (final locallyArchived in [false, true]) {
    testWidgets(
      'imported chat keeps its read-only message locallyArchived=$locallyArchived',
      (tester) async {
        final fixture = await HermesRichTestFixture.create(tester: tester);
        addTearDown(fixture.dispose);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await (fixture.db.update(
          fixture.db.conversations,
        )..where((t) => t.id.equals(fixture.conversation.id))).write(
          ConversationsCompanion(
            agentSettings: Value(
              jsonEncode({
                'historyImport': {'readOnly': true, 'importedFrom': 'telegram'},
              }),
            ),
          ),
        );
        if (locallyArchived) {
          await fixture.db
              .into(fixture.db.conversationListStates)
              .insert(
                ConversationListStatesCompanion.insert(
                  conversationId: Value(fixture.conversation.id),
                  archivedAt: Value(DateTime.utc(2026)),
                ),
              );
        } else {
          await (fixture.db.update(
                fixture.db.hermesChannelBindings,
              )..where((t) => t.conversationId.equals(fixture.conversation.id)))
              .write(
                const HermesChannelBindingsCompanion(
                  availability: Value(HermesChannelAvailability.archived),
                ),
              );
        }
        await tester.pumpWidget(fixture.app());
        await tester.pumpAndSettle();
        final input = tester.widget<HermesChatInput>(
          find.byType(HermesChatInput),
        );
        expect(input.enabled, isFalse);
        expect(input.disabledMessage, 'Imported from Telegram. Read-only.');
        expect(find.text('Imported from Telegram. Read-only.'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );
  }
}
