// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final stage in ['send', 'prepare']) {
    test(
      'mailbox full at $stage saves a visible refusal and retries the original message',
      () async {
        var now = DateTime.now();
        var elapsed = Duration.zero;
        final f = await runtimeTestFixture(
          now: () => now,
          outboxElapsed: () => elapsed,
        );
        final runtime = HermesE2eRuntime(
          identity: const LocalDataIdentity.guest(),
          repository: f.runtime.repository,
          requireCurrent: () {},
          mailboxBackoffNow: () => now.millisecondsSinceEpoch,
          mailboxBackoffElapsed: () => elapsed,
          connect:
              ({
                required url,
                required binding,
                required endpoint,
                required sign,
                required epoch,
                required routing,
                pairId,
                now,
              }) async => f.mailbox,
        );
        addTearDown(() async {
          await runtime.close();
          await f.runtime.close();
          await f.db.close();
        });
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await runZoned(
          () => runtime.start(runtimeTestRoutes),
          zoneSpecification: ZoneSpecification(
            createPeriodicTimer: (_, _, _, _, _) => _ManualTimer(),
          ),
        );
        f.mailbox.echoActions = false;
        if (stage == 'send') {
          f.mailbox.requireEraseBeforePublish = true;
          f.mailbox.erasedThrough = 0;
        } else {
          f.mailbox.fetchErrorCode = 'quota_exceeded';
        }
        final id = (await f.db.select(f.db.hermesChannelBindings).get())
            .single
            .conversationId;
        final queued = await f.runtime.repository.queueText(
          conversationId: id,
          text: 'private-runtime-canary',
        );
        await runtime.tick();
        final item = (await f.db.select(f.db.hermesOutboxItems).get()).single;
        expect(item.reasonCode, HermesOutboxReasonCode.mailboxFull);
        final delivery = await f.runtime.repository
            .watchConversationDelivery(id)
            .first;
        expect(
          delivery.messages[queued.localMessageId]!.status,
          HermesMessageDeliveryStatus.notSent,
        );
        expect(delivery.messages[queued.localMessageId]!.canRetry, isTrue);
        expect(
          (await f.db.select(f.db.messages).get()).single.content,
          'private-runtime-canary',
        );
        expect(logs.join(), contains('errorCode=hermes_mailbox_full'));
        expect(logs.join(), isNot(contains('private-runtime-canary')));
        final publishes = f.mailbox.publishedWires.length;
        await runtime.tick();
        expect(f.mailbox.publishedWires.length, publishes);
        if (stage == 'prepare') {
          expect(item.firstAttemptAt, isNull);
          await f.runtime.repository.retryMessage(queued.localMessageId);
          final retried =
              (await f.db.select(f.db.hermesOutboxItems).get()).single;
          expect(retried.state, HermesOutboxState.queued);
          expect(retried.firstAttemptAt, isNull);
        }
        f.mailbox.requireEraseBeforePublish = false;
        f.mailbox.fetchErrorCode = null;
        // The production reconnect gets a new socket. Discard the old fake
        // socket's unread frames while retaining the server mailbox and keys.
        f.mailbox.frames.clear();
        now = now.add(const Duration(seconds: 31));
        elapsed += const Duration(seconds: 31);
        await runtime.tick();
        final delivered = await f.runtime.repository
            .watchConversationDelivery(id)
            .first;
        expect(
          delivered.messages[queued.localMessageId]!.status,
          HermesMessageDeliveryStatus.sent,
        );
        final actions = f.mailbox.requests.where(
          (p) => p['operation'] == 'actions',
        );
        expect(actions, hasLength(1));
        expect(
          actions.single['body']['clientMessageId'],
          queued.clientMessageId,
        );
        expect(f.mailbox.sentText, 'private-runtime-canary');
        expect(await f.db.select(f.db.hermesOutboxItems).get(), isEmpty);
      },
    );
  }
}

class _ManualTimer implements Timer {
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() {
    isActive = false;
  }
}
