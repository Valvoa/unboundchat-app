// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/interaction_budgets.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../services/hermes/hermes_relay_providers.dart';
import '../../services/logging/log_events_hermes_chat_action.dart';
import 'hermes_interactive_messenger.dart';
import 'hermes_messenger_provider.dart';
import '../e2e/data/e2e_runtime_provider.dart';
import '../e2e/data/e2e_gateway_providers.dart';

export '../../services/hermes/hermes_crash_decision_provider.dart'
    show hermesDiscardRecoveryProvider;

/// The already-ready relay capability, without waiting for session startup.
final hermesReadyInteractiveMessengerProvider =
    Provider<HermesInteractiveMessenger?>((ref) {
      final routes = ref.watch(hermesE2eGatewaysProvider).asData?.value;
      final local = routes == null || routes.isEmpty
          ? null
          : ref.watch(hermesE2eRuntimeProvider).asData?.value;
      final legacy = ref.exists(hermesRelaySessionProvider)
          ? ref.watch(hermesRelaySessionProvider).asData?.value
          : null;
      if (local == null && (routes == null || routes.isEmpty)) return legacy;
      return HermesTransportInteractions(
        local,
        legacy,
        ref.watch(hermesMessengerRepositoryProvider),
        ref.watch(hermesInteractiveMessengerRepositoryProvider),
        routes?.keys.toSet() ?? const {},
      );
    });

/// Account and partition authority for route-bound Hermes controls.
final hermesInteractiveMessengerActionsProvider =
    Provider.autoDispose<HermesInteractiveMessengerActions>((ref) {
      final identity = ref.watch(localDataIdentityProvider);
      final repository = ref.watch(hermesMessengerRepositoryProvider);
      final partition = ref.watch(localDataPartitionControllerProvider);
      final partitionAccess = ref.watch(localDataPartitionAccessProvider);
      final messenger = ref.watch(hermesReadyInteractiveMessengerProvider);
      late final HermesInteractiveMessengerActions actions;
      actions = HermesInteractiveMessengerActions(
        identity: identity,
        repository: repository,
        partition: partition,
        partitionAccess: partitionAccess,
        messenger: messenger,
        ownsAuthority: () {
          if (!ref.mounted) return false;
          return ref.read(localDataIdentityProvider) == identity &&
              identical(
                ref.read(hermesMessengerRepositoryProvider),
                repository,
              ) &&
              ref.read(localDataPartitionAccessProvider) ==
                  LocalDataPartitionAccess.ready &&
              ref.read(localDataPartitionControllerProvider).isReady &&
              ref.read(localDataPartitionControllerProvider).activeIdentity ==
                  identity &&
              identical(
                ref.read(hermesReadyInteractiveMessengerProvider),
                messenger,
              );
        },
      );
      ref.onDispose(actions.dispose);
      return actions;
    });

/// Outstanding Stop requests within one mounted chat's UI lifetime.
final class HermesLiveStopFlights {
  HermesLiveStopFlights([this._reportFailure = _logStopFailure]);

  /// Receives each failure with its site's phase, its request's identity and
  /// elapsed time.
  final void Function(
    Object error,
    StackTrace stackTrace,
    String phase,
    int operationId,
    Duration elapsed,
  )
  _reportFailure;
  final _pending =
      Map<HermesInteractiveMessenger, Future<HermesLiveStopResult>>.identity();

  Map<HermesInteractiveMessenger, Future<HermesLiveStopResult>> _snapshot() =>
      Map<HermesInteractiveMessenger, Future<HermesLiveStopResult>>.identity()
        ..addAll(_pending);

  Future<HermesLiveStopResult> _request(
    HermesInteractiveMessenger messenger,
    int conversationId, [
    Stopwatch? started,
  ]) {
    final pending = _pending[messenger];
    if (pending != null) return pending;

    final request = started ?? (Stopwatch()..start());
    final completion = Completer<HermesLiveStopResult>();
    final flight = completion.future;
    _pending[messenger] = flight;
    // Expire the shared wait while the leaf continues independently.
    final deadline = Timer(InteractionBudgets.network, () {
      _evict(messenger, flight);
      _completeUnknown(completion);
      _report(
        TimeoutException(null, InteractionBudgets.network),
        StackTrace.current,
        'flight_deadline',
        request,
      );
    });
    unawaited(
      _settle(messenger, conversationId, completion, deadline, request),
    );
    return flight;
  }

  Future<void> _settle(
    HermesInteractiveMessenger messenger,
    int conversationId,
    Completer<HermesLiveStopResult> completion,
    Timer deadline,
    Stopwatch request,
  ) async {
    try {
      final result = await messenger.requestLiveStop(
        conversationId: conversationId,
      );
      if (!completion.isCompleted) completion.complete(result);
      // log-hygiene: ignore _reportFailure logs it for the mounted chat.
    } catch (error, stackTrace) {
      _completeUnknown(completion);
      _report(error, stackTrace, 'leaf', request);
    } finally {
      deadline.cancel();
      _evict(messenger, completion.future);
    }
  }

  /// A failed or overdue address read dispatched nothing, so callers settle
  /// unavailable; a read that finishes after its deadline is ignored.
  Future<HermesConversationBinding?> _loadBinding(
    HermesMessengerRepository repository,
    int conversationId,
    Stopwatch request,
  ) async {
    try {
      return await repository
          .loadConversationBinding(conversationId)
          .timeout(InteractionBudgets.storage);
      // log-hygiene: ignore _reportFailure logs it for the mounted chat.
    } catch (error, stackTrace) {
      // Report after settling so a throwing reporter cannot replace the answer.
      scheduleMicrotask(
        () => _report(error, stackTrace, 'binding_read', request),
      );
      return null;
    }
  }

  void _report(
    Object error,
    StackTrace stackTrace,
    String phase,
    Stopwatch request,
  ) => _reportFailure(
    error,
    stackTrace,
    phase,
    identityHashCode(request),
    request.elapsed,
  );

  void _completeUnknown(Completer<HermesLiveStopResult> completion) {
    if (completion.isCompleted) return;
    completion.complete(
      const HermesLiveStopResult(
        state: HermesLiveStopState.unknown,
        clientActionId: null,
      ),
    );
  }

  void _evict(
    HermesInteractiveMessenger messenger,
    Future<HermesLiveStopResult> flight,
  ) {
    if (identical(_pending[messenger], flight)) {
      unawaited(_pending.remove(messenger));
    }
  }
}

/// Captures one exact account, repository, partition and ready capability.
final class HermesInteractiveMessengerActions {
  HermesInteractiveMessengerActions({
    required this.identity,
    required this.repository,
    required this.partition,
    required this.partitionAccess,
    required HermesInteractiveMessenger? messenger,
    required bool Function() ownsAuthority,
  }) : _messenger = messenger,
       _ownsAuthority = ownsAuthority;

  final LocalDataIdentity identity;
  final HermesMessengerRepository repository;
  final LocalDataPartitionState partition;
  final LocalDataPartitionAccess partitionAccess;
  final HermesInteractiveMessenger? _messenger;
  final bool Function() _ownsAuthority;
  final Map<int, Object> _routeOwners = <int, Object>{};
  bool _disposed = false;

  HermesInteractiveMessengerRoute openRoute(
    int conversationId, {
    HermesLiveStopFlights? liveStopFlights,
  }) {
    final owner = Object();
    _routeOwners[conversationId] = owner;
    return HermesInteractiveMessengerRoute._(
      actions: this,
      conversationId: conversationId,
      owner: owner,
      liveStopFlights: liveStopFlights,
    );
  }

  bool _ownsRoute(int conversationId, Object owner) =>
      !_disposed &&
      identical(_routeOwners[conversationId], owner) &&
      partitionAccess == LocalDataPartitionAccess.ready &&
      partition.isReady &&
      partition.activeIdentity == identity &&
      _ownsAuthority();

  Future<HermesPromptAnswerActionResult> _answerPrompt({
    required int conversationId,
    required Object owner,
    required int promptLocalMessageId,
    required String optionId,
  }) {
    if (!_ownsRoute(conversationId, owner)) {
      return Future.value(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.notAttempted,
        ),
      );
    }
    if (_messenger == null) {
      return Future.value(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.preparationNotStarted,
          reason: 'readiness_not_ready',
        ),
      );
    }
    return _messenger.answerPrompt(
      promptLocalMessageId: promptLocalMessageId,
      optionId: optionId,
    );
  }

  Future<HermesLiveStopResult> _requestLiveStop({
    required int conversationId,
    required Object owner,
    required HermesLiveStopFlights? liveStopFlights,
  }) {
    if (!_ownsRoute(conversationId, owner) || _messenger == null) {
      return Future.value(
        const HermesLiveStopResult(
          state: HermesLiveStopState.unavailable,
          clientActionId: null,
        ),
      );
    }
    final messenger = _messenger;
    if (liveStopFlights == null) {
      return messenger.requestLiveStop(conversationId: conversationId);
    }
    if (messenger is HermesTransportInteractions) {
      return messenger._requestLiveStop(conversationId, liveStopFlights);
    }
    return liveStopFlights._request(messenger, conversationId);
  }

  void _closeRoute(int conversationId, Object owner) {
    if (identical(_routeOwners[conversationId], owner)) {
      _routeOwners.remove(conversationId);
    }
  }

  void dispose() {
    _disposed = true;
    _routeOwners.clear();
  }
}

/// Callable actions for one current Hermes chat route.
final class HermesInteractiveMessengerRoute {
  HermesInteractiveMessengerRoute._({
    required HermesInteractiveMessengerActions actions,
    required this.conversationId,
    required Object owner,
    required HermesLiveStopFlights? liveStopFlights,
  }) : _actions = actions,
       _owner = owner,
       _liveStopFlights = liveStopFlights;

  final HermesInteractiveMessengerActions _actions;
  final int conversationId;
  final Object _owner;
  final HermesLiveStopFlights? _liveStopFlights;

  bool get isCurrent => _actions._messenger != null && ownsAuthority;

  /// A prompt can queue before its transport exists; Stop still needs one.
  bool get ownsAuthority => _actions._ownsRoute(conversationId, _owner);

  Future<HermesPromptAnswerActionResult> answerPrompt({
    required int promptLocalMessageId,
    required String optionId,
  }) => _actions._answerPrompt(
    conversationId: conversationId,
    owner: _owner,
    promptLocalMessageId: promptLocalMessageId,
    optionId: optionId,
  );

  Future<HermesLiveStopResult> requestLiveStop() => _actions._requestLiveStop(
    conversationId: conversationId,
    owner: _owner,
    liveStopFlights: _liveStopFlights,
  );

  void close() => _actions._closeRoute(conversationId, _owner);
}

/// Pins interaction routing even while the encrypted actor is unavailable.
final class HermesTransportInteractions implements HermesInteractiveMessenger {
  const HermesTransportInteractions(
    this.encrypted,
    this.legacy,
    this.repository,
    this.prompts,
    this.pinnedGateways, {
    this.stopwatch = Stopwatch.new,
  });
  final HermesInteractiveMessenger? encrypted;
  final HermesInteractiveMessenger? legacy;
  final HermesMessengerRepository repository;
  final HermesInteractiveMessengerRepository prompts;
  final Set<String> pinnedGateways;

  /// Creates each routed Stop request's clock; tests pass a fake clock's.
  final Stopwatch Function() stopwatch;

  @override
  Future<HermesPromptAnswerActionResult> answerPrompt({
    required int promptLocalMessageId,
    required String optionId,
  }) async {
    final target = await prompts.loadPromptAnswerTarget(promptLocalMessageId);
    final messenger = pinnedGateways.contains(target.gatewayId)
        ? encrypted
        : legacy;
    return await messenger?.answerPrompt(
          promptLocalMessageId: promptLocalMessageId,
          optionId: optionId,
        ) ??
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.preparationNotStarted,
          reason: 'readiness_not_ready',
        );
  }

  @override
  Future<HermesLiveStopResult> requestLiveStop({required int conversationId}) =>
      _requestLiveStop(conversationId, null);

  Future<HermesLiveStopResult> _requestLiveStop(
    int conversationId,
    HermesLiveStopFlights? flights,
  ) async {
    final started = stopwatch()..start();
    // Keep requests this tap overlapped even if they settle during routing.
    final pendingAtEntry = flights?._snapshot();
    final binding = flights == null
        ? await repository.loadConversationBinding(conversationId)
        : await flights._loadBinding(repository, conversationId, started);
    final messenger = binding == null
        ? null
        : pinnedGateways.contains(binding.gatewayId)
        ? encrypted
        : legacy;
    if (messenger == null) {
      return const HermesLiveStopResult(
        state: HermesLiveStopState.unavailable,
        clientActionId: null,
      );
    }
    return pendingAtEntry?[messenger] ??
        flights?._request(messenger, conversationId, started) ??
        messenger.requestLiveStop(conversationId: conversationId);
  }
}

/// The mounted chat's record of one Stop failure, with its typed refusal.
void _logStopFailure(
  Object error,
  StackTrace stackTrace,
  String phase,
  int operationId,
  Duration elapsed,
) => recordHermesLiveStopFailure(
  error,
  stackTrace,
  operationId: operationId,
  elapsed: elapsed,
  phase: phase,
  reason: error is HermesMessengerException ? error.reason : null,
);
