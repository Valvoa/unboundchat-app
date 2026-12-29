// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/chat/data/providers/hermes_delete_admission_wait.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_chat_lifecycle.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/controlled_deadline_clock.dart';

class _DeleteRepository extends Fake implements HermesMessengerRepository {
  bool failBinding = false;
  bool failLocal = false;
  int localCalls = 0;
  @override
  Future<HermesConversationBinding> loadConversationBinding(int id) async {
    if (failBinding) {
      throw const HermesMessengerException(
        HermesMessengerFailure.channelNotFound,
      );
    }
    return HermesConversationBinding(
      conversationId: id,
      gatewayId: 'gateway',
      channelId: 'channel',
    );
  }

  @override
  Future<void> deleteConversationLocally(int id) async {
    localCalls++;
    if (failLocal) throw StateError('private_local_detail');
  }
}

const _waitAddress = HermesConversationAddress(
  gatewayId: 'wait-private-gateway',
  rootChannelId: 'wait-private-root',
  remoteConversationId: 'wait-private-conversation',
);

class _PersistenceDeadlineClock extends ControlledDeadlineClock {
  Timer? persistenceTimer;

  @override
  Timer timer(Duration duration, void Function() callback) {
    final timer = super.timer(duration, callback);
    if (duration == InteractionBudgets.network) persistenceTimer = timer;
    return timer;
  }
}

class _AdmissionFixture {
  final deleteAdmissions = HermesDeleteAdmissions();
  Future<void>? blockNextWrite;
  bool refuse = false;
  int attempts = 0;
  int writes = 0;

  void attach() => deleteAdmissions.publish(
    _waitAddress.gatewayId,
    HermesDeleteAdmission(
      deviceGeneration: 'wait-private-generation',
      capabilityRevision: 1,
      isCurrent: () => true,
    ),
  );

  void retire() => deleteAdmissions.publish(_waitAddress.gatewayId, null);

  Future<HermesConversationResult<HermesConversationMutation>>
  persistGuardedConversationDelete(
    int id, {
    required bool Function() canWrite,
    HermesDeleteExpectation? expected,
    bool allowLocalDraft = false,
  }) async {
    attempts++;
    final blocker = blockNextWrite;
    blockNextWrite = null;
    await blocker;
    if (refuse) {
      return const HermesConversationResult.rejected('conversation_deleting');
    }
    if (!identical(
          deleteAdmissions.current(expected!.address.gatewayId),
          expected.admission,
        ) ||
        !canWrite()) {
      return hermesDeleteAdmissionRefusal;
    }
    writes++;
    return const HermesConversationResult.pending(
      HermesConversationMutation(
        localConversationId: 42,
        clientActionId: 'wait-private-action',
        expectedRevision: 1,
      ),
    );
  }
}

Future<HermesConversationResult<HermesConversationMutation>> _wait(
  ControlledDeadlineClock clock,
  _AdmissionFixture repository,
  Completer<void> retired,
  Duration Function() elapsed,
) => clock.run(
  () => waitForHermesDeleteAdmission(
    id: 42,
    admissions: repository.deleteAdmissions,
    persistDelete: repository.persistGuardedConversationDelete,
    address: _waitAddress,
    original: hermesDeleteAdmissionRefusal,
    ownerIsCurrent: () => !retired.isCompleted,
    ownerCancelled: retired.future,
    elapsed: elapsed,
    onHandoff: () {},
  ),
);

List<String> _terminalWaitLines(List<String> logs) =>
    logs.where((line) => line.contains('waitOutcome=')).toList();

void main() {
  for (final failure in [
    'mode',
    'route',
    'binding',
    'remote',
    'local',
    'owner',
  ]) {
    test(
      'delete logs $failure and preserves unconfirmed live-route history',
      () async {
        final repository = _DeleteRepository()
          ..failBinding = failure == 'binding'
          ..failLocal = failure == 'local';
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var remoteDone = false;
        final call = deleteHermesChat(
          conversationId: 1,
          repository: repository,
          usesE2e: (_) async {
            if (failure == 'mode') throw StateError('private_mode_detail');
            return false;
          },
          usesDurableDelete: (_) async {
            if (failure == 'route') {
              throw const HermesMessengerException(
                HermesMessengerFailure.conversationNotFound,
              );
            }
            return false;
          },
          deleteChannel: (_, _) async {
            remoteDone = true;
            if (failure == 'remote') throw TimeoutException('private_remote');
            return const HermesManagementResult(
              operation: HermesManagementOperation.deleteChannel,
              outcome: HermesManagementOutcome.applied,
            );
          },
          deleteConversation: (_) async => HermesConversationOutcome.accepted,
          requireCurrent: () {
            if (remoteDone && failure == 'owner') {
              throw StateError('private_owner_detail');
            }
          },
        );
        await expectLater(
          call,
          failure == 'local' || failure == 'owner' || failure == 'mode'
              ? throwsStateError
              : failure == 'remote'
              ? throwsA(isA<TimeoutException>())
              : throwsA(isA<HermesMessengerException>()),
        );
        expect(repository.localCalls, failure == 'local' ? 1 : 0);
        expect(
          logs.join(),
          contains(
            failure == 'remote'
                ? 'ui.hermes_chat_action.timed_out'
                : 'ui.hermes_chat_action.failed',
          ),
        );
        if (failure == 'local') {
          expect(logs.join(), contains('errorCode=hermes_delete_local_failed'));
        }
        expect(logs.join(), contains('errorRuntimeType='));
        expect(logs.join(), isNot(contains('private_')));
      },
    );
  }

  for (final routeGone in [false, true]) {
    test(
      'route check only permits local fallback when gone=$routeGone',
      () async {
        final repository = _DeleteRepository();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final call = deleteHermesChat(
          conversationId: 1,
          repository: repository,
          remoteDeleteAvailable: (_) async {
            if (routeGone) {
              throw const HermesConversationDeleteUnavailable(
                'hermes_delete_binding_missing',
              );
            }
            throw StateError('private_storage_detail');
          },
          usesE2e: (_) async => throw StateError('mode_must_not_run'),
          deleteChannel: (_, _) async =>
              throw StateError('remote_must_not_run'),
          deleteConversation: (_) async =>
              throw StateError('remote_must_not_run'),
          requireCurrent: () {},
        );
        if (routeGone) {
          await call;
          expect(repository.localCalls, 1);
          expect(logs.join(), contains('reason=route_gone'));
          expect(
            logs.join(),
            contains('errorCode=hermes_delete_binding_missing'),
          );
          expect(logs.join(), contains('ui.hermes_chat_action.degraded'));
          expect(logs.join(), contains('ui.hermes_chat_action.ok'));
        } else {
          await expectLater(call, throwsStateError);
          expect(repository.localCalls, 0);
          expect(logs.join(), contains('ui.hermes_chat_action.failed'));
          expect(
            logs.join(),
            contains('errorCode=hermes_delete_remote_unavailable'),
          );
        }
        expect(logs.join(), contains('errorRuntimeType='));
        expect(logs.join(), isNot(contains('private_')));
      },
    );
  }

  for (final outcome in HermesManagementOutcome.values) {
    test('requires a positive acknowledgement: ${outcome.name}', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = HermesManagementResult(
        operation: HermesManagementOperation.restoreChannel,
        outcome: outcome,
      );
      final call = runHermesChatAction<void>(
        conversationId: 1,
        operation: 'restore_channel',
        action: () async => requireHermesChatConfirmation(result),
      );
      if (hermesChatActionConfirmed(result)) {
        await call;
        expect(logs.join(), contains('ui.hermes_chat_action.ok'));
      } else {
        await expectLater(call, throwsA(isA<HermesChatActionException>()));
        expect(
          logs.join(),
          contains(
            outcome == HermesManagementOutcome.unknown
                ? 'ui.hermes_chat_action.degraded'
                : 'ui.hermes_chat_action.failed',
          ),
        );
        expect(
          logs.join(),
          contains('errorCode=remote_operation_outcome_unknown_unclassified'),
        );
        expect(logs.join(), contains('errorRuntimeType='));
      }
      expect(logs.join(), contains('ui.hermes_chat_action.started'));
    });
  }
  test('a refused restore keeps its content-free reason', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await expectLater(
      runHermesChatAction<void>(
        conversationId: 1,
        operation: 'restore_channel',
        action: () async => requireHermesChatConfirmation(
          const HermesManagementResult(
            operation: HermesManagementOperation.restoreChannel,
            outcome: HermesManagementOutcome.rejected,
            problem: HermesManagementProblem.parentArchived,
          ),
        ),
      ),
      throwsA(isA<HermesChatActionException>()),
    );
    expect(logs.join(), contains('reason=parent_archived'));
    expect(logs.join(), contains('ui.hermes_chat_action.failed'));
  });

  test('binding failures are logged without private exception text', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await expectLater(
      runHermesChatAction<void>(
        conversationId: 1,
        operation: 'restore_channel',
        action: () async => throw StateError('private_binding_detail'),
      ),
      throwsStateError,
    );
    expect(logs.join(), contains('ui.hermes_chat_action.failed'));
    expect(logs.join(), contains('errorCode='));
    expect(logs.join(), isNot(contains('private_binding_detail')));
  });

  test('delete admission wait exports elapsed milliseconds', () async {
    final clock = ControlledDeadlineClock();
    final repository = _AdmissionFixture();
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final retired = Completer<void>();
    var elapsed = Duration.zero;
    final deleting = _wait(clock, repository, retired, () => elapsed);
    elapsed = const Duration(milliseconds: 2750);
    clock.elapse(elapsed);
    repository.attach();
    expect(
      (await deleting.timeout(const Duration(seconds: 2))).outcome,
      HermesConversationOutcome.pending,
    );
    final terminal = _terminalWaitLines(logs).single;
    expect(terminal, contains('waitedMs=2750'));
    expect(terminal, isNot(contains('wait-private-')));
    retired.complete();
  });

  for (final token in ['ready', 'timed_out', 'cancelled', 'refused']) {
    test('delete admission wait exports one terminal outcome $token', () async {
      final clock = ControlledDeadlineClock();
      final repository = _AdmissionFixture()..refuse = token == 'refused';
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final retired = Completer<void>();
      var elapsed = Duration.zero;
      final deleting = _wait(clock, repository, retired, () => elapsed);
      final result = expectLater(
        deleting.timeout(const Duration(seconds: 2)),
        switch (token) {
          'cancelled' => throwsA(isA<AsyncOperationCancelledException>()),
          'timed_out' => completion(hermesDeleteAdmissionRefusal),
          _ => completes,
        },
      );
      switch (token) {
        case 'timed_out':
          elapsed = const Duration(seconds: 8);
          clock.elapse(elapsed);
        case 'cancelled':
          retired.complete();
        default:
          repository.attach();
      }
      await result;
      final terminal = _terminalWaitLines(logs).single;
      expect(terminal, contains('waitOutcome=$token'));
      expect(terminal, contains('conversationId=lt100'));
      expect(terminal, isNot(contains('wait-private-')));
      expect(repository.writes, token == 'ready' ? 1 : 0);
      if (!retired.isCompleted) retired.complete();
    });
  }

  test(
    'ending the wait disarms the time bound on losing persistence',
    () async {
      final clock = _PersistenceDeadlineClock();
      final beforeWrite = Completer<void>();
      final repository = _AdmissionFixture()
        ..blockNextWrite = beforeWrite.future;
      final retired = Completer<void>();
      final result = _wait(clock, repository, retired, () => Duration.zero);
      final cancelled = expectLater(
        result,
        throwsA(isA<AsyncOperationCancelledException>()),
      );
      repository.attach();
      await Future<void>.delayed(Duration.zero);
      expect(clock.persistenceTimer?.isActive, isTrue);
      retired.complete();
      await cancelled;
      expect(clock.persistenceTimer?.isActive, isFalse);
      beforeWrite.complete();
      await Future<void>.delayed(Duration.zero);
      expect(repository.writes, 0);
    },
  );

  for (final recovers in [false, true]) {
    test(
      'second retire invalidates readiness within the same deadline recovers=$recovers',
      () async {
        final clock = ControlledDeadlineClock();
        final beforeWrite = Completer<void>();
        final repository = _AdmissionFixture()
          ..blockNextWrite = beforeWrite.future;
        final retired = Completer<void>();
        var elapsed = Duration.zero;
        final deleting = _wait(clock, repository, retired, () => elapsed);
        void advance(int seconds) {
          final duration = Duration(seconds: seconds);
          elapsed += duration;
          clock.elapse(duration);
        }

        advance(3);
        repository.attach();
        await Future<void>.delayed(Duration.zero);
        expect(repository.attempts, 1);
        repository.retire();
        beforeWrite.complete();
        advance(4);
        await Future<void>.delayed(Duration.zero);
        expect(repository.writes, 0);
        if (recovers) {
          repository.attach();
          await Future<void>.delayed(Duration.zero);
        }
        advance(1);
        final result = await deleting.timeout(const Duration(seconds: 2));
        expect(repository.writes, recovers ? 1 : 0);
        expect(
          result.outcome,
          recovers
              ? HermesConversationOutcome.pending
              : HermesConversationOutcome.rejected,
        );
        if (!recovers) expect(result, same(hermesDeleteAdmissionRefusal));
        retired.complete();
      },
    );
  }

  test('timeout stays unknown and logs its own outcome', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await expectLater(
      runHermesChatAction<void>(
        conversationId: 1,
        operation: 'restore_channel',
        action: () async => requireHermesChatConfirmation(
          const HermesManagementResult(
            operation: HermesManagementOperation.restoreChannel,
            outcome: HermesManagementOutcome.unknown,
            problem: HermesManagementProblem.timedOut,
          ),
        ),
      ),
      throwsA(isA<TimeoutException>()),
    );
    expect(logs.join(), contains('ui.hermes_chat_action.timed_out'));
    expect(logs.join(), contains('errorCode='));
  });
}
