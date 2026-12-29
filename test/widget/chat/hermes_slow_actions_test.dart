// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';

import '../../helpers/hermes_send_fixture.dart';
import '../../helpers/test_app.dart';
import 'helpers/hermes_rich_interaction_fixture.dart';
import 'helpers/hermes_rich_message_fixture.dart';

void main() {
  setUpAll(initTestPreferences);
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  testWidgets('stale send again confirmation emits the owner change outcome', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final fixture = await HermesRichTestFixture.create(
      tester: tester,
      transferReview: true,
    );
    addTearDown(fixture.dispose);
    await (fixture.db.update(fixture.db.messages)
          ..where((row) => row.id.equals(fixture.newestMessageId)))
        .write(const MessagesCompanion(content: Value('PRIVATE_SENTINEL')));
    final repository = HeldHermesSendRepository(fixture.repository);
    await tester.pumpWidget(
      hermesRichApp(
        fixture,
        repository,
        repository,
        chatScope: hermesChatScope(
          repository,
          repository,
          fixture.transientStore,
        ),
      ),
    );
    await tester.pumpAndSettle();
    tester
        .widget<HermesMessageHistory>(find.byType(HermesMessageHistory))
        .onSendAgain!(fixture.newestMessageId);
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      hermesRichApp(
        fixture,
        repository,
        repository,
        chatScope: hermesChatScope(
          repository,
          repository,
          fixture.transientStore,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('hermes-confirm-send-again')));
    await tester.pumpAndSettle();
    await settleHermesSend(tester);
    await tester.pumpAndSettle();
    expect(
      logs.join(),
      contains(
        'ui.hermes_outbox_resend_decision.observed localMessageId=lt100 reason=failed state=owner_changed',
      ),
    );
    expect(logs.join(), isNot(contains('PRIVATE_SENTINEL')));
    await disposeHermesScreen(tester);
  });

  for (final again in [false, true]) {
    testWidgets(
      'slow Hermes ${again ? 'send again' : 'retry'} has no false failure',
      (tester) async {
        final fixture = await HermesRichTestFixture.create(
          tester: tester,
          transferReview: true,
        );
        addTearDown(fixture.dispose);
        final retry = Completer<void>();
        final resend = Completer<HermesQueuedText>();
        final repository = HeldHermesSendRepository(fixture.repository)
          ..retryHold = retry
          ..againHold = resend;
        await tester.pumpWidget(hermesRichApp(fixture, repository, repository));
        await tester.pumpAndSettle();
        final history = tester.widget<HermesMessageHistory>(
          find.byType(HermesMessageHistory),
        );
        if (again) {
          history.onSendAgain!(fixture.newestMessageId);
          await tester.pumpAndSettle();
          await tester.tap(
            find.byKey(const ValueKey('hermes-confirm-send-again')),
          );
          await settleHermesSend(tester);
        } else {
          history.onRetry!(fixture.newestMessageId);
        }
        await tester.pump(const Duration(seconds: 9));
        await tester.pump();
        expect(find.text('Failed to send'), findsNothing);
        retry.complete();
        resend.complete(
          HermesQueuedText(
            localMessageId: fixture.newestMessageId,
            clientMessageId: 'synthetic-ack',
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Failed to send'), findsNothing);
        await disposeHermesScreen(tester);
      },
    );
  }
}
