// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/hermes/data/hermes_simple_mode_notice_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';

import '../../helpers/hermes_send_fixture.dart';
import '../../helpers/test_app.dart';
import 'helpers/hermes_rich_interaction_fixture.dart';
import 'helpers/hermes_rich_message_fixture.dart';

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  // These send tests start after the one-time disclosure was acknowledged.
  setUpAll(
    () => initTestPreferences(
      values: {HermesSimpleModeNoticeStore.storageKey: true},
    ),
  );
  for (final fail in [false, true]) {
    testWidgets(
      'button reply preserves draft and reply target; failure=$fail',
      (tester) async {
        final fixture = await HermesRichTestFixture.create(
          tester: tester,
          transferReview: true,
        );
        final repository = HeldHermesSendRepository(fixture.repository);
        addTearDown(fixture.dispose);
        await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
        await tester.pumpAndSettle();
        await showNewestHermesMessage(tester);
        await tester.tap(
          find.byKey(ValueKey('hermes-reply-${fixture.newestMessageId}')),
        );
        final field = find.byKey(const ValueKey('hermes-text-field'));
        await tester.enterText(field, 'My unfinished draft');
        await tester.pump();
        final history = tester.widget<HermesMessageHistory>(
          find.byType(HermesMessageHistory),
        );
        final target = history.searchNavigationTarget;
        var settled = false;
        final operation = history
            .onSendButton!(fixture.newestMessageId, '/feedback like')
            .whenComplete(() => settled = true);
        await settleHermesSend(tester);
        await tester.pump();
        expect(repository.sends, hasLength(1));
        expect(repository.sends.single.text, '/feedback like');
        expect(
          repository.sends.single.targetLocalMessageId,
          fixture.newestMessageId,
        );
        await tester.pump(const Duration(seconds: 9));
        expect(find.text('Failed to send'), findsNothing);
        expect(
          find.text('The request timed out. Its result may be unknown.'),
          findsNothing,
        );
        expect(settled, isFalse);
        if (fail) {
          repository.sends.single.fail(StateError('test failure'));
        } else {
          repository.sends.single.release.complete();
        }
        await tester.pumpAndSettle();
        await operation;
        expect(
          tester.widget<TextField>(field).controller!.text,
          'My unfinished draft',
        );
        expect(
          tester
              .widget<HermesChatInput>(find.byType(HermesChatInput))
              .replyTargetLocalMessageId,
          fixture.newestMessageId,
        );
        expect(
          tester
              .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
              .searchNavigationTarget,
          same(target),
        );
        if (fail) expect(find.text('Failed to send'), findsOneWidget);
        await disposeHermesScreen(tester);
      },
    );
  }
}
