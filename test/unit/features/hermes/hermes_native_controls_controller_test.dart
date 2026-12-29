// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart'
    show HermesOutboxReasonCode;
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_native_control.dart';
import 'package:unboundchat/features/chat/presentation/native_controls/hermes_native_controls_controller.dart';

import '../../../helpers/hermes_native_controls_fixture.dart';
import '../../../helpers/silent_error_log_capture.dart';

void main() {
  late FakeConversations repository;
  late List<String> sent;
  late HermesMessageDeliveryStatus delivery;
  late int stops;
  HermesOutboxReasonCode? reason;
  late HermesLiveStopState stopState;
  Object? queueError;
  Object? stopError;
  Stream<HermesConversationDelivery>? deliveryStream;
  late bool current;
  late HermesNativeControlsController controller;
  setUp(() {
    repository = FakeConversations();
    sent = [];
    delivery = HermesMessageDeliveryStatus.sent;
    stops = 0;
    reason = null;
    stopState = HermesLiveStopState.requested;
    queueError = null;
    stopError = null;
    deliveryStream = null;
    current = true;
    controller = HermesNativeControlsController(
      localConversationId: 7,
      address: address,
      repository: repository,
      isCurrent: () => current,
      queueText: (text) async {
        sent.add(text);
        if (queueError case final error?) throw error;
        return const HermesQueuedText(
          localMessageId: 8,
          clientMessageId: 'stable',
        );
      },
      watchDelivery: () =>
          deliveryStream ??
          Stream.value(
            HermesConversationDelivery(
              availability: HermesConversationAvailability.available,
              messages: {
                8: HermesMessageDelivery(
                  localMessageId: 8,
                  status: delivery,
                  reasonCode: reason,
                  canRetry: false,
                  canCancel: false,
                ),
              },
            ),
          ),
      requestStop: () async {
        stops++;
        if (stopError case final error?) throw error;
        return HermesLiveStopResult(state: stopState, clientActionId: 'stop');
      },
      within: const Duration(milliseconds: 20),
    );
  });

  test(
    'each text control queues only the builder line once on double tap and retry',
    () async {
      final requests = [
        controller.branchHere('New work'),
        controller.checkpoints(),
        controller.rollbackTo('abcd', confirmed: true),
        controller.modelOverride('org/model', provider: 'provider'),
      ];
      final expected = [
        HermesNativeCommandBuilder.branchHere('New work'),
        HermesNativeCommandBuilder.rollbackList(),
        HermesNativeCommandBuilder.rollbackTo('abcd'),
        HermesNativeCommandBuilder.modelOverride(
          'org/model',
          provider: 'provider',
        ),
      ];
      for (final request in requests) {
        expect(
          await Future.wait([request.submit(), request.submit()]),
          everyElement(HermesNativeControlSubmissionState.submitted),
        );
        expect(
          await request.submit(),
          HermesNativeControlSubmissionState.submitted,
        );
      }
      expect(sent, expected);
    },
  );
  test(
    'all slash controls preserve admission, unknown and rejection states',
    () async {
      for (final status in [
        HermesMessageDeliveryStatus.sent,
        HermesMessageDeliveryStatus.notSent,
        HermesMessageDeliveryStatus.needsReview,
      ]) {
        delivery = status;
        final requests = [
          controller.branchHere('Name'),
          controller.checkpoints(),
          controller.rollbackTo('1', confirmed: true),
          controller.modelOverride('model'),
        ];
        final expectedState = switch (status) {
          HermesMessageDeliveryStatus.sent =>
            HermesNativeControlSubmissionState.submitted,
          HermesMessageDeliveryStatus.notSent =>
            HermesNativeControlSubmissionState.failed,
          _ => HermesNativeControlSubmissionState.unconfirmed,
        };
        for (final request in requests) {
          final count = sent.length;
          expect(await request.submit(), expectedState);
          expect(await request.submit(), expectedState);
          expect(sent.length, count + 1);
        }
      }
    },
  );
  test('rename uses repository once and never queues title text', () async {
    final request = controller.rename("Marko's chat");
    await Future.wait([request.submit(), request.submit()]);
    expect(repository.names, ["Marko's chat"]);
    expect(sent, isEmpty);
    for (final outcome in HermesConversationOutcome.values) {
      repository.outcome = outcome;
      expect(await controller.rename('Name').submit(), switch (outcome) {
        HermesConversationOutcome.accepted =>
          HermesNativeControlSubmissionState.submitted,
        HermesConversationOutcome.rejected =>
          HermesNativeControlSubmissionState.failed,
        _ => HermesNativeControlSubmissionState.unconfirmed,
      });
    }
  });
  test(
    'rename observation errors log unknown without claiming a timeout',
    () async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      repository.outcome = HermesConversationOutcome.pending;
      repository.mutations = Stream.error(StateError('private-canary'));
      expect(
        await controller.rename('private-canary').submit(),
        HermesNativeControlSubmissionState.unconfirmed,
      );
      expect(repository.names, ['private-canary']);
      expect(
        logs.lines.join(),
        contains('event=chat.conversation_rename.degraded'),
      );
      expect(logs.lines.join(), contains('errorRuntimeType='));
      expect(logs.lines.join(), contains('errorCode='));
      expect(
        logs.lines.join(),
        isNot(contains('event=chat.conversation_rename.timed_out')),
      );
      expect(logs.lines.join(), isNot(contains('private-canary')));
    },
  );

  test(
    'rename observation cleanup errors are logged after settlement',
    () async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final events =
          StreamController<
            HermesConversationResult<HermesConversationMutation>?
          >(onCancel: () => throw StateError('private-canary'));
      repository.outcome = HermesConversationOutcome.pending;
      repository.mutations = events.stream;
      events.add(
        const HermesConversationResult.accepted(
          HermesConversationMutation(
            localConversationId: 7,
            clientActionId: 'stable',
            expectedRevision: 1,
          ),
        ),
      );
      expect(
        await controller.rename('private-canary').submit(),
        HermesNativeControlSubmissionState.submitted,
      );
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=chat.conversation_rename.degraded'),
            contains('state=observation_cleanup'),
            contains('errorCode=async_read_failed'),
            contains('errorRuntimeType='),
          ),
        ),
      );
      expect(logs.lines.join(), isNot(contains('private-canary')));
      await events.close();
    },
  );

  test(
    'rollback needs confirmation and valid checkpoint; no send on cancel',
    () async {
      expect(
        () => controller.rollbackTo('1', confirmed: false),
        throwsArgumentError,
      );
      for (final target in ['', '0', 'abc', '--all', '1 --force', '1\n/stop']) {
        expect(
          () => controller.rollbackTo(target, confirmed: true),
          throwsArgumentError,
        );
      }
      expect(sent, isEmpty);
    },
  );
  test(
    'only relay admission is submitted; queued timeout stays unconfirmed',
    () async {
      delivery = HermesMessageDeliveryStatus.queued;
      expect(
        await controller.checkpoints().submit(),
        HermesNativeControlSubmissionState.unconfirmed,
      );
      expect(sent, ['/rollback']);
      delivery = HermesMessageDeliveryStatus.notSent;
      expect(
        await controller.checkpoints().submit(),
        HermesNativeControlSubmissionState.failed,
      );
      delivery = HermesMessageDeliveryStatus.needsReview;
      expect(
        await controller.checkpoints().submit(),
        HermesNativeControlSubmissionState.unconfirmed,
      );
    },
  );
  test(
    'stop stays on typed request path and is requested, never submitted',
    () async {
      final request = controller.stop();
      await Future.wait([request.submit(), request.submit()]);
      expect(
        await request.submit(),
        HermesNativeControlSubmissionState.requested,
      );
      expect(stops, 1);
      expect(sent, isEmpty);
    },
  );
  test(
    'timeout stays unconfirmed, cancels observation and never queues again',
    () async {
      final events = StreamController<HermesConversationDelivery>();
      deliveryStream = events.stream;
      final request = controller.checkpoints();
      expect(
        await request.submit(),
        HermesNativeControlSubmissionState.unconfirmed,
      );
      expect(events.hasListener, isFalse);
      expect(
        await request.submit(),
        HermesNativeControlSubmissionState.unconfirmed,
      );
      expect(sent, ['/rollback']);
      await events.close();
    },
  );
  test('route lookup timeout cannot send a late command', () async {
    final gate = Completer<void>();
    repository.routeGate = gate;
    expect(
      await controller.checkpoints().submit(),
      HermesNativeControlSubmissionState.unconfirmed,
    );
    gate.complete();
    await Future<void>.delayed(Duration.zero);
    expect(sent, isEmpty);
  });
  test(
    'rename timeout stays unknown without a second title mutation',
    () async {
      final gate = Completer<void>();
      repository.renameGate = gate;
      final request = controller.rename('Name');
      expect(
        await request.submit(),
        HermesNativeControlSubmissionState.unconfirmed,
      );
      expect(
        await request.submit(),
        HermesNativeControlSubmissionState.unconfirmed,
      );
      expect(repository.names, ['Name']);
      gate.complete();
    },
  );
  test(
    'typed Stop reports timeout as unconfirmed and refusal as failed',
    () async {
      stopState = HermesLiveStopState.unknown;
      expect(
        await controller.stop().submit(),
        HermesNativeControlSubmissionState.unconfirmed,
      );
      stopState = HermesLiveStopState.unavailable;
      expect(
        await controller.stop().submit(),
        HermesNativeControlSubmissionState.failed,
      );
      expect(sent, isEmpty);
    },
  );
  test(
    'only known rejection is failed; other send errors stay unconfirmed',
    () async {
      queueError = const HermesMessengerException(
        HermesMessengerFailure.channelUnavailable,
      );
      expect(
        await controller.checkpoints().submit(),
        HermesNativeControlSubmissionState.failed,
      );
      queueError = TimeoutException('test');
      expect(
        await controller.checkpoints().submit(),
        HermesNativeControlSubmissionState.unconfirmed,
      );
      queueError = StateError('test');
      expect(
        await controller.checkpoints().submit(),
        HermesNativeControlSubmissionState.unconfirmed,
      );
    },
  );
  test('a delivery feed error after queueing cannot prove rejection', () async {
    deliveryStream = Stream<HermesConversationDelivery>.error(
      const HermesMessengerException(HermesMessengerFailure.channelUnavailable),
    );
    final request = controller.checkpoints();
    expect(
      await request.submit(),
      HermesNativeControlSubmissionState.unconfirmed,
    );
    expect(
      await request.submit(),
      HermesNativeControlSubmissionState.unconfirmed,
    );
    expect(sent, ['/rollback']);
  });
  test(
    'a rename exception cannot prove its durable command was refused',
    () async {
      repository.renameError = const HermesMessengerException(
        HermesMessengerFailure.gatewayEpochMismatch,
      );
      final request = controller.rename('Name');
      expect(
        await request.submit(),
        HermesNativeControlSubmissionState.unconfirmed,
      );
      expect(
        await request.submit(),
        HermesNativeControlSubmissionState.unconfirmed,
      );
      expect(repository.names, ['Name']);
      expect(sent, isEmpty);
    },
  );
  test(
    'a thrown Stop error is unknown unless the typed result refuses it',
    () async {
      stopError = const HermesMessengerException(
        HermesMessengerFailure.gatewayEpochMismatch,
      );
      expect(
        await controller.stop().submit(),
        HermesNativeControlSubmissionState.unconfirmed,
      );
      expect(stops, 1);
      expect(sent, isEmpty);
    },
  );
  test('a timed out outbox row is never labelled failed', () async {
    delivery = HermesMessageDeliveryStatus.notSent;
    reason = HermesOutboxReasonCode.timedOut;
    expect(
      await controller.checkpoints().submit(),
      HermesNativeControlSubmissionState.unconfirmed,
    );
  });
  test('stale owner or conversation address blocks all controls', () async {
    current = false;
    expect(
      await controller.branchHere('Name').submit(),
      HermesNativeControlSubmissionState.failed,
    );
    current = true;
    repository.route = const HermesConversationAddress(
      gatewayId: 'gateway',
      rootChannelId: 'root',
      remoteConversationId: 'sibling',
    );
    expect(
      await controller.rename('Name').submit(),
      HermesNativeControlSubmissionState.failed,
    );
    expect(sent, isEmpty);
    expect(repository.names, isEmpty);
  });
}
