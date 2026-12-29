part of 'hermes_relay_providers.dart';

// This owner survives partition readiness and database rebuilds. A retired
// management ref cannot safely read providers when its held response arrives.
final _hermesRelayAuthorityFactsCurrentProvider = Provider<bool Function()>((
  ref,
) {
  final account = ref.watch(currentUserProvider.select((user) => user?.id));
  final identity = ref.watch(localDataIdentityProvider);
  final client = ref.watch(hermesRelayClientProvider);
  final container = ref.container;
  return () =>
      ref.mounted &&
      container.read(currentUserProvider)?.id == account &&
      container.read(localDataIdentityProvider) == identity &&
      identical(container.read(hermesRelayClientProvider), client);
});

/// One current-client read after a same-account authority answer reached a
/// retired client. Only that read's own B″ check can record a fact.
final Provider<void Function(HermesRelayTransportException)>
_hermesRelayAuthorityReobservationProvider = Provider((ref) {
  final account = ref.watch(currentUserProvider.select((user) => user?.id));
  final identity = ref.watch(localDataIdentityProvider);
  final container = ref.container;
  Future<void>? active;
  var again = false;
  // One read that publishes nothing and never throws.
  Future<void> reobserve(HermesRelayTransportException cause) async {
    final watch = Stopwatch()..start();
    _HermesRelayManagementOperation? operation;
    try {
      if (!ref.mounted ||
          container.read(currentUserProvider)?.id != account ||
          container.read(localDataIdentityProvider) != identity) {
        return;
      }
      final remote = container.read(hermesManagementRemoteRepositoryProvider);
      if (remote is! _HermesRelayManagementRepository) {
        throw const HermesManagementRepositoryException(
          HermesManagementRepositoryFailure.runtimeUnavailable,
        );
      }
      operation = remote._begin();
      AppLogger.instance.event(
        LogEvents.apiHermesManagementStarted,
        fields: {
          ...cause.fields,
          'operation': LogValue.token('authority_reobserve'),
        },
      );
      await operation._remote((relay) => relay.listManagementGateways());
      AppLogger.instance.event(
        LogEvents.apiHermesManagementOk,
        fields: {
          'operation': LogValue.token('authority_reobserve'),
          'reason': LogValue.token('not_reproduced'),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
    } on Object catch (error) {
      const observed = LogEvents.apiHermesManagementObserved;
      final (event, reason) = switch (error) {
        HermesRelayTransportException answer when _isAuthorityAnswer(answer) =>
          operation?._droppedAuthority == null
              ? (LogEvents.apiHermesManagementOk, 'recorded')
              : (observed, 'authority_not_current'),
        HermesManagementResponseWithoutAuthority() ||
        HermesManagementRepositoryException() => (
          observed,
          operation == null ? 'refused' : 'owner_changed',
        ),
        HermesRelayTransportException(
          failure: HermesRelayTransportFailure.timedOut,
        ) =>
          (LogEvents.apiHermesManagementTimedOut, 'read_unknown'),
        _ => (LogEvents.apiHermesManagementDegraded, 'read_failed'),
      };
      AppLogger.instance.event(
        event,
        fields: {
          if (error is LoggableError) ...error.fields,
          if (error is HermesManagementRepositoryException)
            'repositoryFailure': LogValue.name(error.failure),
          'operation': LogValue.token('authority_reobserve'),
          'reason': LogValue.token(reason),
          'durationMs': LogValue.elapsed(watch.elapsed),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
    } finally {
      operation?.close();
    }
  }

  Future<void> drive(HermesRelayTransportException dropped) async {
    try {
      await Future<void>.value(); // A synchronous dispose or switch wins.
      for (var round = 0; round < 2; round++) {
        again = false;
        await reobserve(dropped);
        if (!again) break;
      }
    } finally {
      active = null;
    }
  }

  return (HermesRelayTransportException dropped) {
    if (!ref.mounted) return;
    again = active != null; // A drop during a read asks for one more round.
    active ??= drive(dropped);
  };
});
