// SPDX-License-Identifier: MIT
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/src/hermes_e2e_interaction_coordinator.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'cancellation after construction refuses before crash preparation',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final repository = DriftHermesMessengerRepository(db);
      var current = true;
      var checks = 0;
      var gatewayCalls = 0;
      const cancellation = HermesBindingCancelledException('binding_retired');
      void requireCurrent() {
        checks++;
        if (!current) throw cancellation;
      }

      final runtime = HermesE2eRuntime(
        identity: const LocalDataIdentity.guest(),
        repository: repository,
        requireCurrent: requireCurrent,
      );
      addTearDown(runtime.close);
      final coordinator = HermesE2eInteractionCoordinator(
        repository: repository,
        requireCurrent: requireCurrent,
        requireBinding: (_) => fail('cancelled call reached binding'),
        gateway: (_) {
          gatewayCalls++;
          throw StateError('cancelled_call_reached_gateway');
        },
        catchUpEvents: (_, _) async => fail('unexpected catch-up'),
      );
      expect(checks, 0);
      expect(gatewayCalls, 0);
      current = false;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      // This guard precedes the existing diagnostic owner, so both entry points
      // propagate cancellation without starting or logging a crash decision.
      await expectLater(
        coordinator.discardRecovery(7),
        throwsA(same(cancellation)),
      );
      expect(checks, 1);
      expect(logs, isEmpty);
      await expectLater(
        runtime.discardRecovery(7),
        throwsA(same(cancellation)),
      );
      expect(checks, 2);
      expect(gatewayCalls, 0);
      expect(logs, isEmpty);
    },
  );

  test(
    'binding callback observes replacement before late prompt settlement',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      await f.mailbox.reply('event', mailboxApprovalEvent(1, 'a'));
      await f.runtime.tick();
      final repository = f.runtime.repository;
      final conversation = (await repository.findLatestE2eConversationId(
        'gw-vector',
      ))!;
      final entry =
          (await repository.watchRichConversationMessages(conversation).first)
              .single;
      final target = await repository.loadPromptAnswerTarget(entry.message.id);
      final attempt = await repository.preparePromptAnswer(
        target: target,
        optionId: 'once',
        deviceId: mailboxRoot,
        deviceGeneration: mailboxGeneration,
      );
      await repository.finishPromptAnswerAttempt(
        attempt,
        const HermesPromptAnswerOutcome.unknown(),
      );
      var binding = 'gw-vector';
      var checks = 0;
      var gatewayCalls = 0;
      const cancellation = HermesBindingCancelledException('binding_retired');
      final coordinator = HermesE2eInteractionCoordinator(
        repository: repository,
        requireCurrent: () => fail('settlement must use binding authority'),
        requireBinding: (id) {
          checks++;
          if (binding != id) throw cancellation;
        },
        gateway: (_) {
          gatewayCalls++;
          throw StateError('settlement_reached_gateway');
        },
        catchUpEvents: (_, _) async => fail('unexpected catch-up'),
      );
      expect(checks, 0);
      expect(gatewayCalls, 0);
      binding = 'replacement';
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await expectLater(
        coordinator.settlePromptReply(
          'gw-vector',
          {'appScope': mailboxScope},
          {
            'operation': 'actions_result',
            'request_id': attempt.answerId.replaceAll('-', ''),
            'body': {
              'type': 'prompt_answer_accepted',
              'promptMessageId': mailboxGeneration,
              'answerId': attempt.answerId,
              'gatewayId': 'gw-vector',
              'channelId': mailboxRoot,
              'conversationId': mailboxRoot,
              'promptId': target.prompt.promptId,
              'promptVersion': target.prompt.promptVersion,
              'optionId': 'once',
              'eventId': '33333333-3333-4333-8333-333333333333',
              'sequence': 2,
            },
          },
        ),
        throwsA(same(cancellation)),
      );
      expect(checks, 1);
      expect(gatewayCalls, 0);
      expect(logs, isEmpty);
      expect(
        (await repository.loadPromptAnswerTarget(
          entry.message.id,
        )).prompt.pendingAnswer?.state,
        HermesPromptPendingState.submitUnknown,
      );
    },
  );

  test(
    'gateway admitted before close is refused at later live stop use',
    () async {
      final f = await runtimeTestFixture();
      addTearDown(() async {
        await f.runtime.close();
        await f.db.close();
      });
      await f.runtime.start(runtimeTestRoutes);
      final conversation = (await f.runtime.repository
          .findLatestE2eConversationId('gw-vector'))!;
      var gatewayCalls = 0;
      var admittedCalls = 0;
      final sentinel = StateError('admitted_gateway_probe');
      final coordinator = HermesE2eInteractionCoordinator(
        repository: f.runtime.repository,
        requireCurrent: () => fail('live stop uses gateway admission'),
        requireBinding: (_) => fail('live stop uses gateway admission'),
        gateway: (id) async {
          gatewayCalls++;
          await f.runtime.gateway(id);
          admittedCalls++;
          throw sentinel;
        },
        catchUpEvents: (_, _) async => fail('unexpected catch-up'),
      );
      expect(gatewayCalls, 0);
      final before = await coordinator.requestLiveStop(
        conversationId: conversation,
      );
      expect(before.state, HermesLiveStopState.unknown);
      expect(gatewayCalls, 1);
      expect(admittedCalls, 1);
      await f.runtime.close();
      expect(f.runtime.ownsGateway('gw-vector'), isTrue);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      // Live stop returns unknown and reports the exact admission exception.
      final after = await coordinator.requestLiveStop(
        conversationId: conversation,
      );
      expect(after.state, HermesLiveStopState.unknown);
      expect(gatewayCalls, 2);
      expect(admittedCalls, 1);
      await expectLater(
        () => f.runtime.gateway('gw-vector'),
        throwsA(
          isA<FormatException>()
              .having((e) => e.runtimeType, 'exact type', FormatException)
              .having((e) => e.message, 'message', 'forbidden'),
        ),
      );
      final failures = logs.where(
        (line) => line.contains('event=api.hermes_connect.degraded'),
      );
      expect(failures, hasLength(1));
      expect(
        failures.single,
        allOf(
          contains('stage=live_stop'),
          contains('errorRuntimeType=FormatException'),
          contains('errorCode=async_read_failed'),
        ),
      );
    },
  );
}
