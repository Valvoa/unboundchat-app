// SPDX-License-Identifier: MIT
import 'dart:async';

// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

final class _Repository extends Mock
    implements
        HermesMessengerRepository,
        HermesInteractiveMessengerRepository {}

final class _IdentityNotifier extends LocalDataIdentityNotifier {
  _IdentityNotifier(this.initial);
  final LocalDataIdentity initial;

  @override
  LocalDataIdentity build() => initial;
}

final class _PartitionController extends LocalDataPartitionController {
  _PartitionController(this.initial);
  final LocalDataIdentity initial;

  @override
  LocalDataPartitionState build() => LocalDataPartitionState.ready(initial);

  void replace(LocalDataIdentity identity) {
    state = LocalDataPartitionState.ready(identity);
  }
}

final class _Messenger implements HermesInteractiveMessenger {
  int answerCalls = 0;
  int stopCalls = 0;
  Completer<HermesPromptAnswerActionResult>? heldAnswer;

  @override
  Future<HermesPromptAnswerActionResult> answerPrompt({
    required int promptLocalMessageId,
    required String optionId,
  }) {
    answerCalls++;
    return heldAnswer?.future ??
        Future.value(
          const HermesPromptAnswerActionResult(
            state: HermesPromptAnswerActionState.submitted,
            answerId: 'answer',
          ),
        );
  }

  @override
  Future<HermesLiveStopResult> requestLiveStop({required int conversationId}) {
    stopCalls++;
    return Future.value(
      const HermesLiveStopResult(
        state: HermesLiveStopState.requested,
        clientActionId: 'stop',
      ),
    );
  }
}

void main() {
  test(
    'an offline E2E actor never routes Stop through the legacy session',
    () async {
      final repository = _Repository();
      final legacy = _Messenger();
      when(() => repository.loadConversationBinding(7)).thenAnswer(
        (_) async => const HermesConversationBinding(
          conversationId: 7,
          gatewayId: 'gw-private',
          channelId: 'conversation',
        ),
      );
      final router = HermesTransportInteractions(
        null,
        legacy,
        repository,
        repository,
        {'gw-private'},
      );
      expect(
        (await router.requestLiveStop(conversationId: 7)).state,
        HermesLiveStopState.unavailable,
      );
      expect(legacy.stopCalls, 0);
      when(() => repository.loadConversationBinding(8)).thenAnswer(
        (_) async => const HermesConversationBinding(
          conversationId: 8,
          gatewayId: 'gw-old',
          channelId: 'conversation',
        ),
      );
      expect(
        (await router.requestLiveStop(conversationId: 8)).state,
        HermesLiveStopState.requested,
      );
      expect(legacy.stopCalls, 1);
    },
  );

  HermesInteractiveMessengerRoute openFlightRoute(
    _Repository repository,
    _Messenger legacy,
    HermesLiveStopFlights flights,
  ) {
    const identity = LocalDataIdentity.guest();
    return HermesInteractiveMessengerActions(
      identity: identity,
      repository: repository,
      partition: LocalDataPartitionState.ready(identity),
      partitionAccess: LocalDataPartitionAccess.ready,
      messenger: HermesTransportInteractions(
        null,
        legacy,
        repository,
        repository,
        const {},
      ),
      ownsAuthority: () => true,
    ).openRoute(9, liveStopFlights: flights);
  }

  HermesInteractiveMessengerRoute openVanishedBindingRoute(
    _Repository repository,
    _Messenger legacy,
    HermesLiveStopFlights flights,
  ) {
    when(() => repository.loadConversationBinding(9)).thenAnswer(
      (_) async => throw const HermesMessengerException(
        HermesMessengerFailure.channelNotFound,
      ),
    );
    return openFlightRoute(repository, legacy, flights);
  }

  test(
    'a stalled binding read settles flight Stop at the storage budget once',
    () {
      fakeAsync((clock) {
        final repository = _Repository();
        final legacy = _Messenger();
        final reported = <Object>[];
        final read = Completer<HermesConversationBinding>();
        when(
          () => repository.loadConversationBinding(9),
        ).thenAnswer((_) => read.future);
        final route = openFlightRoute(
          repository,
          legacy,
          HermesLiveStopFlights((error, _, _, _, _) => reported.add(error)),
        );
        final results = <HermesLiveStopResult>[];
        unawaited(route.requestLiveStop().then(results.add));

        const lastTick = Duration(milliseconds: 1);
        clock.elapse(InteractionBudgets.storage - lastTick);
        expect(results, isEmpty);
        expect(reported, isEmpty);
        clock.elapse(lastTick);
        expect(results.map((result) => (result.state, result.clientActionId)), [
          (HermesLiveStopState.unavailable, null),
        ]);
        expect(reported, [
          isA<TimeoutException>().having(
            (error) => error.duration,
            'duration',
            InteractionBudgets.storage,
          ),
        ]);

        // A read that finishes after the deadline must not dispatch late.
        read.complete(
          const HermesConversationBinding(
            conversationId: 9,
            gatewayId: 'gw-old',
            channelId: 'conversation',
          ),
        );
        clock.flushMicrotasks();
        expect(legacy.stopCalls, 0);
        expect(results, hasLength(1));
        expect(reported, hasLength(1));
      });
    },
  );

  test(
    'a vanished binding settles flight Stop as unavailable and reports once',
    () async {
      final repository = _Repository();
      final legacy = _Messenger();
      final reported = <Object>[];
      final route = openVanishedBindingRoute(
        repository,
        legacy,
        HermesLiveStopFlights((error, _, _, _, _) => reported.add(error)),
      );

      final result = await route.requestLiveStop();
      await pumpEventQueue();

      expect(result.state, HermesLiveStopState.unavailable);
      expect(result.clientActionId, isNull);
      expect(legacy.stopCalls, 0);
      expect(reported, [
        isA<HermesMessengerException>().having(
          (error) => error.reason,
          'reason',
          HermesMessengerFailure.channelNotFound,
        ),
      ]);

      // Nothing stays latched once the binding is readable again.
      when(() => repository.loadConversationBinding(9)).thenAnswer(
        (_) async => const HermesConversationBinding(
          conversationId: 9,
          gatewayId: 'gw-old',
          channelId: 'conversation',
        ),
      );
      expect(
        (await route.requestLiveStop()).state,
        HermesLiveStopState.requested,
      );
      expect(legacy.stopCalls, 1);
      expect(reported, hasLength(1));
    },
  );

  test(
    'a throwing reporter cannot replace the vanished-binding answer',
    () async {
      final repository = _Repository();
      final legacy = _Messenger();
      final reporterError = StateError('reporter failed');
      final uncaught = <Object>[];
      final results = <HermesLiveStopResult>[];
      final route = openVanishedBindingRoute(
        repository,
        legacy,
        HermesLiveStopFlights((_, _, _, _, _) => throw reporterError),
      );

      runZonedGuarded(() {
        unawaited(route.requestLiveStop().then(results.add));
      }, (error, _) => uncaught.add(error));
      await pumpEventQueue();

      expect(uncaught, [reporterError]);
      expect(results.map((result) => (result.state, result.clientActionId)), [
        (HermesLiveStopState.unavailable, null),
      ]);
      expect(legacy.stopCalls, 0);
    },
  );

  test('ready capability does not initialize an unwatched relay session', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    expect(container.exists(hermesRelaySessionProvider), isFalse);
    expect(container.read(hermesReadyInteractiveMessengerProvider), isNull);
    expect(container.exists(hermesRelaySessionProvider), isFalse);
  });

  test('same-account route replacement invalidates stale actions', () async {
    const identity = LocalDataIdentity.guest();
    final repository = _Repository();
    final messenger = _Messenger();
    final actions = HermesInteractiveMessengerActions(
      identity: identity,
      repository: repository,
      partition: LocalDataPartitionState.ready(identity),
      partitionAccess: LocalDataPartitionAccess.ready,
      messenger: messenger,
      ownsAuthority: () => true,
    );
    final stale = actions.openRoute(7);
    final current = actions.openRoute(7);

    expect(
      (await stale.answerPrompt(
        promptLocalMessageId: 41,
        optionId: 'once',
      )).state,
      HermesPromptAnswerActionState.notAttempted,
    );
    expect(messenger.answerCalls, 0);
    expect(
      (await current.requestLiveStop()).state,
      HermesLiveStopState.requested,
    );
    expect(messenger.stopCalls, 1);
  });

  test(
    'absent session never delegates and only a fresh route can answer',
    () async {
      final identity = LocalDataIdentity.authenticated('first');
      final messenger = _Messenger();
      HermesInteractiveMessenger? ready = messenger;
      final container = ProviderContainer(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _IdentityNotifier(identity),
          ),
          localDataPartitionControllerProvider.overrideWith(
            () => _PartitionController(identity),
          ),
          hermesMessengerRepositoryProvider.overrideWith(
            (ref) => _Repository(),
          ),
          hermesReadyInteractiveMessengerProvider.overrideWith((ref) => ready),
        ],
      );
      addTearDown(container.dispose);
      final subscription = container.listen(
        hermesInteractiveMessengerActionsProvider,
        (_, _) {},
        fireImmediately: true,
      );
      addTearDown(subscription.close);
      final old = container
          .read(hermesInteractiveMessengerActionsProvider)
          .openRoute(7);
      ready = null;
      container.invalidate(hermesReadyInteractiveMessengerProvider);
      final offline = container
          .read(hermesInteractiveMessengerActionsProvider)
          .openRoute(7);
      expect(old.isCurrent, isFalse);
      expect(offline.isCurrent, isFalse);
      expect(offline.ownsAuthority, isTrue);
      for (final route in [old, offline]) {
        final result = await route.answerPrompt(
          promptLocalMessageId: 41,
          optionId: 'once',
        );
        expect(
          result.state,
          identical(route, offline)
              ? HermesPromptAnswerActionState.preparationNotStarted
              : HermesPromptAnswerActionState.notAttempted,
        );
        expect(result.answerId, isNull);
      }
      expect(
        (await offline.requestLiveStop()).state,
        HermesLiveStopState.unavailable,
      );
      expect(messenger.answerCalls, 0);
      ready = messenger;
      container.invalidate(hermesReadyInteractiveMessengerProvider);
      final current = container
          .read(hermesInteractiveMessengerActionsProvider)
          .openRoute(7);
      expect(current.isCurrent, isTrue);
      expect(old.isCurrent, isFalse);
      expect(offline.isCurrent, isFalse);
      expect(messenger.answerCalls, 0);
      expect(
        (await current.answerPrompt(
          promptLocalMessageId: 41,
          optionId: 'once',
        )).state,
        HermesPromptAnswerActionState.submitted,
      );
      expect(messenger.answerCalls, 1);
    },
  );

  for (final encrypted in [false, true]) {
    test(
      'missing transport queues approval without fallback encrypted=$encrypted',
      () async {
        final repository = _Repository();
        final legacy = _Messenger();
        final target = HermesPromptAnswerTarget(
          localMessageId: 41,
          messageBindingId: 1,
          gatewayId: 'gw-warming',
          channelId: 'channel',
          promptMessageId: 'remote-prompt',
          prompt: HermesPrompt(
            body: 'PRIVATE_PROMPT',
            promptId: 'abcdef.12345678',
            kind: HermesPromptKind.approval,
            options: const [
              HermesPromptOption(id: 'session', label: 'Allow Session'),
            ],
            state: HermesPromptState.open,
            ownerEvidence: HermesPromptOwnerEvidence.matching,
            selectedOptionId: null,
          ),
        );
        when(
          () => repository.loadPromptAnswerTarget(41),
        ).thenAnswer((_) async => target);
        final router = HermesTransportInteractions(
          null,
          encrypted ? legacy : null,
          repository,
          repository,
          encrypted ? {'gw-warming'} : {},
        );
        final waiting = await router.answerPrompt(
          promptLocalMessageId: 41,
          optionId: 'session',
        );
        expect(
          waiting.state,
          HermesPromptAnswerActionState.preparationNotStarted,
        );
        expect(waiting.answerId, isNull);
        expect(legacy.answerCalls, 0);
      },
    );
  }

  test('disposed authority cannot reach the captured capability', () async {
    const identity = LocalDataIdentity.guest();
    final messenger = _Messenger();
    final actions = HermesInteractiveMessengerActions(
      identity: identity,
      repository: _Repository(),
      partition: LocalDataPartitionState.ready(identity),
      partitionAccess: LocalDataPartitionAccess.ready,
      messenger: messenger,
      ownsAuthority: () => true,
    );
    final route = actions.openRoute(9);
    actions.dispose();

    expect(
      (await route.requestLiveStop()).state,
      HermesLiveStopState.unavailable,
    );
    expect(messenger.stopCalls, 0);
  });

  test(
    'account replacement in ProviderContainer fences same local id',
    () async {
      final firstIdentity = LocalDataIdentity.authenticated('first');
      final secondIdentity = LocalDataIdentity.authenticated('second');
      final firstRepository = _Repository();
      final secondRepository = _Repository();
      final firstMessenger = _Messenger();
      final secondMessenger = _Messenger();
      final container = ProviderContainer(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _IdentityNotifier(firstIdentity),
          ),
          hermesMessengerRepositoryProvider.overrideWith(
            (ref) => ref.watch(localDataIdentityProvider) == firstIdentity
                ? firstRepository
                : secondRepository,
          ),
          localDataPartitionControllerProvider.overrideWith(
            () => _PartitionController(firstIdentity),
          ),
          hermesReadyInteractiveMessengerProvider.overrideWith(
            (ref) => ref.watch(localDataIdentityProvider) == firstIdentity
                ? firstMessenger
                : secondMessenger,
          ),
        ],
      );
      addTearDown(container.dispose);
      final subscription = container.listen(
        hermesInteractiveMessengerActionsProvider,
        (_, _) {},
        fireImmediately: true,
      );
      addTearDown(subscription.close);
      final stale = container
          .read(hermesInteractiveMessengerActionsProvider)
          .openRoute(7);

      (container.read(localDataPartitionControllerProvider.notifier)
              as _PartitionController)
          .replace(secondIdentity);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(secondIdentity);
      final current = container
          .read(hermesInteractiveMessengerActionsProvider)
          .openRoute(7);

      expect(
        (await stale.answerPrompt(
          promptLocalMessageId: 41,
          optionId: 'once',
        )).state,
        HermesPromptAnswerActionState.notAttempted,
      );
      expect(firstMessenger.answerCalls, 0);
      await current.answerPrompt(promptLocalMessageId: 41, optionId: 'once');
      expect(secondMessenger.answerCalls, 1);
    },
  );

  test('late accepted answer cannot restore a replaced route', () async {
    const identity = LocalDataIdentity.guest();
    final messenger = _Messenger();
    final held = Completer<HermesPromptAnswerActionResult>();
    messenger.heldAnswer = held;
    final actions = HermesInteractiveMessengerActions(
      identity: identity,
      repository: _Repository(),
      partition: LocalDataPartitionState.ready(identity),
      partitionAccess: LocalDataPartitionAccess.ready,
      messenger: messenger,
      ownsAuthority: () => true,
    );
    final oldRoute = actions.openRoute(7);
    final pending = oldRoute.answerPrompt(
      promptLocalMessageId: 41,
      optionId: 'once',
    );
    final replacement = actions.openRoute(7);
    held.complete(
      const HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.submitted,
      ),
    );

    expect((await pending).state, HermesPromptAnswerActionState.submitted);
    expect(oldRoute.isCurrent, isFalse);
    expect(replacement.isCurrent, isTrue);
  });
}
