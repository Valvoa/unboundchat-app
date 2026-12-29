// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:test/test.dart' as checks;
import 'package:unboundchat/features/chat/presentation/widgets/hermes_delivery_status.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_prompt_card.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/hermes_runtime_fixture.dart';
import '../../helpers/test_app.dart';

Widget _app(Widget child) => createTestApp(
  overrides: const [],
  child: Scaffold(body: child),
);

// Drift's executor uses real I/O while the runtime's deadlines use widget time.
Future<void> _advance(WidgetTester tester, Future<void> Function() work) async {
  var done = false;
  Object? failure;
  StackTrace? trace;
  unawaited(
    work().then(
      (_) {
        done = true;
      },
      onError: (Object e, StackTrace s) {
        failure = e;
        trace = s;
        done = true;
      },
    ),
  );
  for (var i = 0; i < 1600 && !done; i++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 250));
  }
  if (failure != null) Error.throwWithStackTrace(failure!, trace!);
  checks.expect(
    done,
    isTrue,
    reason: 'runtime did not settle in 400 fake seconds',
  );
}

void main() {
  for (final evidence in ['stored', 'endpoint_ack']) {
    testWidgets('M04 M10 $evidence is never rendered as executed', (
      tester,
    ) async {
      final f = (await tester.runAsync(runtimeTestFixture))!;
      try {
        late HermesMessageDelivery delivery;
        await _advance(tester, () async {
          await f.runtime.start(runtimeTestRoutes);
          final actor = await f.runtime.gateway('gw-vector');
          final conversation = (await f.runtime.repository
              .findLatestE2eConversationId('gw-vector'))!;
          final queued = await f.runtime.repository.queueText(
            conversationId: conversation,
            text: 'private-runtime-canary',
          );
          final claim = await f.runtime.repository.claimEligibleOutboxAttempts(
            'gw-vector',
          );
          checks.expect(claim.attempts, hasLength(1));
          f.mailbox.dropOperation = 'actions';
          await actor.transport.enqueue('actions', {
            'type': 'send_text',
            'channelId': mailboxRoot,
            'conversationId': mailboxRoot,
            'clientMessageId': queued.clientMessageId,
            'text': 'private-runtime-canary',
          }, requestId: queued.clientMessageId.replaceAll('-', ''));
          await actor.transport.flush();
          if (evidence == 'endpoint_ack') {
            // Connector commits delivery only. It sends no application result.
            final s = await f.mailbox.connector.store.readSnapshot();
            final ack = s['pendingAck'];
            checks.expect(ack, isNotNull);
            final wire = await f.mailbox.connector.queue(
              Map<String, dynamic>.from(ack as Map),
              now: 1,
            );
            await actor.transport.receive(wire);
          } else {
            f.mailbox.frames.add({
              'type': 'stored',
              'id': 'aa' * 16,
              'hash': 'bb' * 32,
              'expires': 1000,
            });
            await actor.poll();
          }
          delivery =
              (await f.runtime.repository
                      .watchConversationDelivery(conversation)
                      .first)
                  .messages[queued.localMessageId]!;
          checks.expect(delivery.status, HermesMessageDeliveryStatus.sending);
        });
        await tester.pumpWidget(_app(HermesDeliveryStatus(delivery: delivery)));
        checks.expect(find.text('Sending'), findsOneWidget);
        checks.expect(find.textContaining('Delivered'), findsNothing);
        checks.expect(find.textContaining('Executed'), findsNothing);
        checks.expect(find.textContaining('Completed'), findsNothing);
      } finally {
        await _advance(tester, f.runtime.close);
        await tester.runAsync(f.db.close);
      }
    });
  }

  testWidgets('M04 timeout remains unconfirmed until trusted endpoint result', (
    tester,
  ) async {
    final f = (await tester.runAsync(runtimeTestFixture))!;
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    try {
      late HermesPrompt prompt;
      late int message;
      await _advance(tester, () async {
        await f.runtime.start(runtimeTestRoutes);
        await f.mailbox.reply('event', mailboxApprovalEvent(1, 'a'));
        await f.runtime.tick();
        final conversation = (await f.runtime.repository
            .findLatestE2eConversationId('gw-vector'))!;
        final entry =
            (await f.runtime.repository
                    .watchRichConversationMessages(conversation)
                    .first)
                .single;
        prompt = entry.prompt!;
        message = entry.message.id;
        f.mailbox.dropOperation = 'actions';
      });
      await tester.pumpWidget(
        _app(
          HermesPromptCard(
            promptLocalMessageId: message,
            prompt: prompt,
            promptOwner: f.runtime,
            onAnswer: (id, option) => f.runtime.answerPrompt(
              promptLocalMessageId: id,
              optionId: option,
            ),
          ),
        ),
      );
      await tester.tap(find.text('Allow Once'));
      await _advance(tester, () async {
        while (!logs.any(
          (l) => l.contains('chat.hermes_prompt_answer.timed_out'),
        )) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
      });
      await tester.pump();
      checks.expect(find.text('Response not confirmed.'), findsOneWidget);
      checks.expect(
        find.text(
          "Sent. Hermes can't confirm it arrived in time. If nothing happens, reply in the chat.",
        ),
        findsNothing,
      );
      checks.expect(
        f.mailbox.requests.where((r) => r['operation'] == 'actions'),
        hasLength(1),
      );
      checks.expect(logs.join(), contains('errorRuntimeType='));
      checks.expect(logs.join(), contains('errorCode='));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await _advance(tester, f.runtime.close);
      await tester.runAsync(f.db.close);
      AppLogger.instance.clearSessionSink();
    }
  });

  testWidgets(
    'M08 M09 rejected envelope displays no tampered plaintext and keeps queued state',
    (tester) async {
      final f = (await tester.runAsync(runtimeTestFixture))!;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      try {
        late HermesMessageDelivery delivery;
        await _advance(tester, () async {
          await f.runtime.start(runtimeTestRoutes);
          final conversation = (await f.runtime.repository
              .findLatestE2eConversationId('gw-vector'))!;
          final queued = await f.runtime.repository.queueText(
            conversationId: conversation,
            text: 'private-runtime-canary',
          );
          await f.mailbox.reply('event', mailboxTextEvent(1));
          f.mailbox.envelopes.last['signature'] = '00' * 64;
          final actor = await f.runtime.gateway('gw-vector');
          await checks.expectLater(actor.poll(), throwsFormatException);
          delivery =
              (await f.runtime.repository
                      .watchConversationDelivery(conversation)
                      .first)
                  .messages[queued.localMessageId]!;
          checks.expect(delivery.status, HermesMessageDeliveryStatus.queued);
          checks.expect(
            (await f.db.select(f.db.messages).get()).map((r) => r.content),
            ['private-runtime-canary'],
          );
        });
        await tester.pumpWidget(_app(HermesDeliveryStatus(delivery: delivery)));
        checks.expect(find.text('Queued'), findsOneWidget);
        checks.expect(find.textContaining('PRIVATE-MATRIX'), findsNothing);
        checks.expect(logs.join(), contains('api.hermes_connect.degraded'));
      } finally {
        await _advance(tester, f.runtime.close);
        await tester.runAsync(f.db.close);
        AppLogger.instance.clearSessionSink();
      }
    },
  );

  testWidgets('M07 late approval result cannot change replacement chat UI', (
    tester,
  ) async {
    final pending = Completer<HermesPromptAnswerActionResult>();
    final owner = Object();
    const original = HermesConversationAddress(
      gatewayId: 'gw-vector',
      rootChannelId: mailboxRoot,
      remoteConversationId: mailboxRoot,
    );
    const replacement = HermesConversationAddress(
      gatewayId: 'gw-vector',
      rootChannelId: mailboxRoot,
      remoteConversationId: mailboxGeneration,
    );
    final prompt = HermesPrompt(
      promptId: 'prompt-id',
      body: 'Synthetic approval',
      kind: HermesPromptKind.approval,
      options: const [HermesPromptOption(id: 'once', label: 'Allow once')],
      state: HermesPromptState.open,
      ownerEvidence: HermesPromptOwnerEvidence.matching,
      selectedOptionId: null,
    );
    Widget app(HermesConversationAddress route) => _app(
      HermesPromptCard(
        promptLocalMessageId: 41,
        prompt: prompt,
        promptOwner: owner,
        conversationAddress: route,
        onAnswer: (_, _) => pending.future,
      ),
    );
    await tester.pumpWidget(app(original));
    await tester.tap(find.text('Allow once'));
    await tester.pump();
    await tester.pumpWidget(app(replacement));
    pending.complete(
      const HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.submitted,
      ),
    );
    await tester.pump();
    checks.expect(find.text('Response submitted to relay.'), findsNothing);
    checks.expect(find.text('Allow once'), findsOneWidget);
    checks.expect(tester.takeException(), isNull);
  });
}
