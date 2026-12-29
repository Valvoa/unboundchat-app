// SPDX-License-Identifier: MIT
part of 'budget_provider.dart';

/// Recovers settled costs for the notifier's outstanding generation holds.
final class _BudgetCostRecovery {
  const _BudgetCostRecovery(this._owner, this.ref);

  final BudgetNotifier _owner;

  final Ref ref;
  OpenRouterService? get _openRouterService => _owner._openRouterService;
  CostReservationLedger get _reservationLedger => _owner._reservationLedger;
  DateTime Function() get _now => _owner._now;
  int get _recoveryOffset => _owner._recoveryOffset;
  set _recoveryOffset(int value) => _owner._recoveryOffset = value;
  void Function()? get _startRecovery => _owner._startRecovery;
  set _startRecovery(void Function()? value) => _owner._startRecovery = value;
  bool _isCurrent(LocalDataIdentity identity, Object token) =>
      _owner._isCurrent(identity, token);
  Future<void> _recoverJournal(
    LocalDataIdentity identity,
    Object token,
    CostEventRepository repository,
    SecureStorageService storage,
  ) => _owner._recoverJournal(identity, token, repository, storage);
  Future<void> _reconcileCommitted(
    LocalDataIdentity identity,
    Object token,
    CostEventRepository repository,
  ) => _owner._reconcileCommitted(identity, token, repository);

  void _start(
    LocalDataIdentity identity,
    Object token,
    CostEventRepository repository,
    SecureStorageService storage,
    CostSettlementLifetime lifetime,
  ) {
    var polling = false;
    var reconnectPending = false;
    var stoppedOffline = false;
    var offlineReceiptSent = false;
    var connectivitySubscribed = false;
    Timer? firstRetry;
    Timer? timer;
    bool needsRecovery() =>
        _reservationLedger.entries(identity).isNotEmpty ||
        !_reservationLedger.journalReady(identity);
    bool waitingOffline() {
      if (!_isCurrent(identity, token)) return true;
      if (ref.read(networkStatusProvider) != NetworkStatus.offline) {
        return false;
      }
      stoppedOffline = true;
      final count = _reservationLedger
          .entries(identity)
          .where(
            (row) =>
                row.provider == ApiProviderType.openRouter &&
                row.generationId != row.operationId,
          )
          .length;
      if (count > 0 && !offlineReceiptSent) {
        offlineReceiptSent = true;
        AppLogger.instance.event(
          LogEvents.settingsBudgetRecoveryObserved,
          fields: {
            'reason': LogValue.token('offline'),
            'heldRowCount': LogValue.count(count),
            'errorCode': LogValue.errorCode(AppErrorCode.networkUnavailable),
          },
        );
      }
      return true;
    }

    void retry() {
      if (!_isCurrent(identity, token) || !needsRecovery()) {
        firstRetry?.cancel();
        timer?.cancel();
        timer = null;
        return;
      }
      if (polling || waitingOffline()) return;
      polling = true;
      stoppedOffline = false;
      runDetachedAction(
        event: LogEvents.analyticsCostSettlementDegraded,
        within: const Duration(minutes: 2),
        action: () async {
          try {
            await lifetime.wait(
              _recoverJournal(identity, token, repository, storage),
            );
            if (!_isCurrent(identity, token)) return;
            await lifetime.wait(
              _retryPending(
                identity,
                token,
                repository,
                storage,
                lifetime,
                waitingOffline,
              ),
            );
          } finally {
            polling = false;
            if (reconnectPending) {
              reconnectPending = false;
              retry();
            }
          }
        },
      );
    }

    // Reading an empty budget needs no background recovery. A later paid
    // admission starts it; unreadable journals still retry to their age bound.
    _startRecovery = () {
      if (!_isCurrent(identity, token) || timer != null || !needsRecovery()) {
        return;
      }
      if (!connectivitySubscribed) {
        connectivitySubscribed = true;
        ref.listen<NetworkStatus>(networkStatusProvider, (previous, next) {
          if (!_isCurrent(identity, token)) return;
          if (next == NetworkStatus.online) {
            offlineReceiptSent = false;
            if (previous != NetworkStatus.online) {
              if (polling) {
                reconnectPending = stoppedOffline;
              } else {
                retry();
              }
            }
          }
        });
      }
      firstRetry = Timer(const Duration(seconds: 1), retry);
      timer = Timer.periodic(const Duration(seconds: 30), (_) => retry());
    };
    _startRecovery!();
    ref.onDispose(() {
      firstRetry?.cancel();
      timer?.cancel();
    });
  }

  /// How long a lookup zero for a priced hold is treated as provisional.
  ///
  /// OpenRouter indexes a generation 10 to 13 seconds after it finishes and
  /// settles its bill shortly after; two minutes leaves a wide margin.
  static const provisionalZeroWindow = Duration(minutes: 2);

  Future<void> _retryPending(
    LocalDataIdentity identity,
    Object token,
    CostEventRepository repository,
    SecureStorageService storage,
    CostSettlementLifetime lifetime,
    bool Function() waitingOffline,
  ) async {
    if (waitingOffline()) return;
    final service = _openRouterService;
    if (service == null || service.isFreeTier || !_isCurrent(identity, token)) {
      return;
    }
    final key = await storage.getApiKey(ApiProvider.openRouter);
    if (!_isCurrent(identity, token) || key == null || key.isEmpty) return;
    final pending = _reservationLedger
        .entries(identity)
        .where(
          (row) =>
              row.provider == ApiProviderType.openRouter &&
              row.generationId != row.operationId,
        )
        .toList();
    if (pending.isEmpty) return;
    final rows = List.generate(
      min(8, pending.length),
      (index) => pending[(_recoveryOffset + index) % pending.length],
    );
    _recoveryOffset = (_recoveryOffset + rows.length) % pending.length;
    final elapsed = Stopwatch()..start();
    for (var attempt = 0; attempt < 4; attempt++) {
      if (!_isCurrent(identity, token)) return;
      for (final row in rows) {
        if (!_isCurrent(identity, token) ||
            elapsed.elapsed >= const Duration(minutes: 1)) {
          return;
        }
        if (_reservationLedger.reservation(identity, row.generationId) ==
            null) {
          continue;
        }
        if (waitingOffline()) return;
        final info = await boundedOr<GenerationInfo?>(
          lifetime.wait<GenerationInfo?>(
            service.getGenerationInfo(row.generationId),
          ),
          fallback: null,
          within: const Duration(seconds: 10),
          onFailure: LogEvents.chatGenerationCostFetchTimedOut,
        );
        if (!_isCurrent(identity, token) || waitingOffline()) return;
        if (info == null ||
            info.id != row.generationId ||
            !info.hasSettledCost) {
          continue;
        }
        // `/generation` can report a provisional zero before the bill is
        // final. A zero that contradicts the positive cost this hold was
        // priced at (usually the cost streamed with the reply) is not the
        // bill while the generation is young; recording it would dedupe the
        // real settlement away forever. Past [provisionalZeroWindow] the zero
        // is the bill (e.g. a BYOK or promotional generation priced from the
        // catalog), and holding it would inflate reserved spend until its
        // budget period rolls over.
        final estimate = row.amount;
        if (info.totalCost == 0 &&
            estimate != null &&
            estimate > 0 &&
            _now().difference(row.createdAt) < provisionalZeroWindow) {
          continue;
        }
        await repository.recordCostEvent(
          apiKeyHash: hashApiKey(key),
          modelId: row.modelId,
          cost: info.totalCost,
          generationId: row.generationId,
          createdAt: row.createdAt,
          promptTokens: info.promptTokens,
          completionTokens: info.completionTokens,
        );
        if (!_isCurrent(identity, token)) return;
        await _reconcileCommitted(identity, token, repository);
      }
      if (attempt < 3) await lifetime.delay(const Duration(seconds: 2));
    }
  }
}
