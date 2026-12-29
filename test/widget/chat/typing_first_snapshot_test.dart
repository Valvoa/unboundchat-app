// SPDX-License-Identifier: MIT
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';

import '../../helpers/real_icon_model.dart';

void main() {
  for (final rich in [false, true]) {
    testWidgets('first transcript snapshot needs no timer tick: rich=$rich', (
      tester,
    ) async {
      await warmRealIconModel();
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      // This test times the first transcript snapshot only. Binding a channel
      // schedules an on-device icon; an owner that is no longer current makes
      // that background write cancel at once instead of leaving a model-load
      // timer behind.
      final repository = DriftHermesMessengerRepository(
        db,
        iconOwnerIsCurrent: () => false,
      );
      final channel = await repository.bindChannel(
        gatewayId: 'representative',
        localDeviceId: '11111111-1111-4111-8111-111111111111',
        channelId: 'representative',
        displayName: 'Representative',
      );
      var completed = false;
      final Stream<Object> snapshots = rich
          ? repository.watchRichConversationMessages(channel.conversationId)
          : MessageRepositoryImpl(db).watchMessages(channel.conversationId);
      final pending = snapshots.first.then((_) => completed = true);
      try {
        for (var microtask = 0; microtask < 1000; microtask++) {
          await Future<void>.value();
        }
        expect(completed, isTrue);
      } finally {
        // A failing guard must still release old root-zone cancellation futures.
        if (!completed) {
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        }
        for (var frame = 0; frame < 10; frame++) {
          await tester.pump(Duration.zero);
        }
        await pending;
        await repository.settleIconAssignments();
        await db.close();
        await tester.pumpAndSettle();
      }
    });
  }
}
