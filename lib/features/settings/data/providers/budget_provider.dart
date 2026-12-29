// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:math' show max, min;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/utils/hash_utils.dart';

import '../../../../services/api/openrouter_service.dart';
import '../../../../shared/providers/connectivity_provider.dart';
import '../../../../services/cost/cost_reservation_ledger.dart';
import '../../../../services/free_tier/free_tier_providers.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/storage/secure_storage_provider.dart';
import '../../../../services/storage/secure_storage_service.dart';
import '../../../models/data/repositories/model_repository.dart'
    show ApiProviderType, asyncOpenRouterServiceProvider;
import '../models/budget_settings.dart';
import '../repositories/cost_event_repository.dart';

export '../models/budget_settings.dart'
    show
        BudgetSource,
        BudgetStatus,
        BudgetPeriodBounds,
        utcBudgetPeriodBounds,
        BudgetExceededException;

part 'budget_settings_persistence.dart';
part 'budget_cost_recovery.dart';

/// Localization-free description of a budget warning.
sealed class BudgetWarning {
  const BudgetWarning();

  static BudgetWarning? fromBudget({
    required BudgetStatus status,
    required BudgetSource source,
    required BudgetSettings settings,
    required double dailySpend,
    required double weeklySpend,
    required double monthlySpend,
  }) {
    if (!settings.hasValidLimits) {
      return const BudgetSpendingUnavailableWarning();
    }
    if (status == BudgetStatus.ok) return null;
    if (status == BudgetStatus.unavailable) {
      return const BudgetSpendingUnavailableWarning();
    }

    final periods = <BudgetPeriodWarning>[];

    void addPeriod(BudgetPeriod period, double spend, double? limit) {
      if (limit == null) return;
      // A zero cap is exceeded even before the first charge. Its percentage
      // is undefined, so use the exceeded threshold rather than dividing.
      final ratio = limit == 0 ? 100.0 : spend / limit * 100;
      final percent = ratio.isFinite ? ratio.round() : 100;
      if (percent >= 100) {
        periods.add(
          BudgetPeriodWarning(
            period: period,
            spent: spend,
            limit: limit,
            percent: percent,
            level: BudgetWarningLevel.exceeded,
          ),
        );
      } else if (percent >= settings.alertThreshold * 100) {
        periods.add(
          BudgetPeriodWarning(
            period: period,
            spent: spend,
            limit: limit,
            percent: percent,
            level: BudgetWarningLevel.warning,
          ),
        );
      }
    }

    addPeriod(BudgetPeriod.daily, dailySpend, settings.dailyLimit);
    addPeriod(BudgetPeriod.weekly, weeklySpend, settings.weeklyLimit);
    addPeriod(BudgetPeriod.monthly, monthlySpend, settings.monthlyLimit);

    if (periods.isEmpty) return null;
    return BudgetLimitsWarning(periods: periods, source: source);
  }
}

/// The authoritative spending check could not be completed.
final class BudgetSpendingUnavailableWarning extends BudgetWarning {
  const BudgetSpendingUnavailableWarning({this.pendingReason});

  final BudgetPendingReason? pendingReason;
}

/// One or more configured budget periods reached their warning threshold.
final class BudgetLimitsWarning extends BudgetWarning {
  BudgetLimitsWarning({
    required List<BudgetPeriodWarning> periods,
    required this.source,
  }) : periods = List.unmodifiable(periods);

  final List<BudgetPeriodWarning> periods;
  final BudgetSource source;
}

enum BudgetPendingReason { unsettledCost, journalUnavailable }

enum BudgetPeriod { daily, weekly, monthly }

enum BudgetWarningLevel { warning, exceeded }

final class BudgetPeriodWarning {
  const BudgetPeriodWarning({
    required this.period,
    required this.spent,
    required this.limit,
    required this.percent,
    required this.level,
  });

  final BudgetPeriod period;
  final double spent;
  final double limit;
  final int percent;
  final BudgetWarningLevel level;
}

final class _CostAttributionHashes {
  const _CostAttributionHashes({
    required this.openRouterOrFallback,
    required this.direct,
  });

  final String openRouterOrFallback;
  final List<String> direct;
}

/// Provider for managing budget settings and tracking spending.
///
/// Primary budget source: OpenRouter `/auth/key` endpoint
///   - Authoritative — covers ALL apps/devices using that key
/// Fallback: Local `cost_events` table (when offline)
class BudgetNotifier extends Notifier<BudgetSettings> {
  BudgetNotifier({
    DateTime Function()? now,
    Future<void> Function()? beforeAdmissionCommit,
  }) : _now = now ?? DateTime.now,
       _beforeAdmissionCommit = beforeAdmissionCommit;

  /// How long a priced hold's lookup zero remains provisional.
  static const provisionalZeroWindow =
      _BudgetCostRecovery.provisionalZeroWindow;

  static const _settingsKey = 'budget_settings';
  final DateTime Function() _now;
  final Future<void> Function()? _beforeAdmissionCommit;
  int _admissionSequence = 0;
  int _recoveryOffset = 0;
  void Function()? _startRecovery;
  Future<void> _reconciliationTail = Future<void>.value();
  final Set<(LocalDataIdentity, String)> _reconcilingGenerations = {};

  late CostEventRepository _costEventRepo;
  late CostReservationLedger _reservationLedger;
  OpenRouterService? _openRouterService;
  late LocalDataIdentity _identity;
  Object? _buildToken;
  Completer<void>? _resolutionCompleter;
  Completer<void>? _initializationCompleter;

  String _scopedSettingsKey(LocalDataIdentity identity) =>
      localDataPreferenceKey(identity, _settingsKey);

  double _dailySpend = 0;
  double _weeklySpend = 0;
  double _monthlySpend = 0;
  double _openRouterDailySpend = 0;
  double _openRouterWeeklySpend = 0;
  double _openRouterMonthlySpend = 0;
  double _directDailySpend = 0;
  double _directWeeklySpend = 0;
  double _directMonthlySpend = 0;
  BudgetSource _source = BudgetSource.local;
  bool _localTotalsComplete = false;
  bool _directTotalsComplete = false;
  DateTime? _lastBalanceFetch;
  DateTime? _lastBalanceAttempt;
  Future<void>? _balanceFetchInFlight;
  DateTime? _dailyPeriodStart;
  DateTime? _weeklyPeriodStart;
  DateTime? _monthlyPeriodStart;

  /// How long to consider the cached OpenRouter balance fresh
  static const _balanceStaleness = Duration(seconds: 60);

  @override
  BudgetSettings build() {
    final identity = ref.watch(localDataIdentityProvider);
    final token = Object();
    final lifetime = CostSettlementLifetime();
    _startRecovery = null;
    final resolutionCompleter = Completer<void>();
    final initializationCompleter = Completer<void>();
    _identity = identity;
    _recoveryOffset = 0;
    _buildToken = token;
    _resolutionCompleter = resolutionCompleter;
    _initializationCompleter = initializationCompleter;
    _costEventRepo = ref.watch(costEventRepositoryProvider);
    _reservationLedger = ref.read(costReservationLedgerProvider);

    // Watching the async service would rebuild this notifier when it resolves,
    // invalidating work already started with this generation token. Seed the
    // current snapshot, then update the handle without coupling lifecycles.
    _openRouterService = ref.read(asyncOpenRouterServiceProvider).value;

    _dailySpend = 0;
    _weeklySpend = 0;
    _monthlySpend = 0;
    _openRouterDailySpend = 0;
    _openRouterWeeklySpend = 0;
    _openRouterMonthlySpend = 0;
    _directDailySpend = 0;
    _directWeeklySpend = 0;
    _directMonthlySpend = 0;
    _source = BudgetSource.local;
    _localTotalsComplete = false;
    _directTotalsComplete = false;
    _lastBalanceFetch = null;
    _lastBalanceAttempt = null;
    _balanceFetchInFlight = null;
    _setPeriodStarts(_now().toUtc());
    ref.listen<AsyncValue<OpenRouterService?>>(asyncOpenRouterServiceProvider, (
      _,
      next,
    ) {
      if (!_isCurrent(identity, token)) return;
      final nextService = next.value;
      if (identical(_openRouterService, nextService)) return;
      _openRouterService = nextService;
      _lastBalanceFetch = null;
      _lastBalanceAttempt = null;
    });
    ref.onDispose(() {
      lifetime.dispose();
      if (identical(_buildToken, token)) {
        _buildToken = null;
        _startRecovery = null;
      }
    });
    _init(
      identity,
      token,
      resolutionCompleter,
      initializationCompleter,
      lifetime,
    );
    return BudgetSettings.unresolved;
  }

  bool _isCurrent(LocalDataIdentity identity, Object token) =>
      _identity == identity && identical(_buildToken, token);

  /// Load settings then compute spending totals.
  Future<void> _init(
    LocalDataIdentity identity,
    Object token,
    Completer<void> resolutionCompleter,
    Completer<void> initializationCompleter,
    CostSettlementLifetime lifetime,
  ) async {
    final storage = ref.read(secureStorageProvider);
    final repository = _costEventRepo;
    final settingsLoad = _loadSettings(identity, token);
    try {
      try {
        await _reservationLedger.initialize(identity, storage, now: _now());
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.settingsBudgetTotalsDegraded,
          error: error,
        );
      }
      if (!_isCurrent(identity, token)) return;
      await settingsLoad;
      if (!resolutionCompleter.isCompleted) {
        resolutionCompleter.complete();
      }
      if (!_isCurrent(identity, token) || !state.isResolved) return;
      // Subscribe before reading: imports committed during the initial reads
      // must schedule another reconciliation. asyncMap pauses the coalesced
      // signal while recovery runs, retaining only one dirty wake.
      final subscription = repository
          .watchCommittedChanges()
          .asyncMap((_) async {
            try {
              await bounded(
                lifetime.wait(_reconcileCommitted(identity, token, repository)),
                within: InteractionBudgets.network,
                onTimeout: LogEvents.settingsBudgetTotalsDegraded,
              );
            } finally {
              if (_isCurrent(identity, token)) _startRecovery?.call();
            }
          })
          .listen(
            (_) {},
            onError: (Object error, StackTrace stackTrace) {
              AppLogger.instance.event(
                LogEvents.settingsBudgetTotalsDegraded,
                error: error,
                stackTrace: stackTrace,
              );
            },
          );
      ref.onDispose(() => unawaited(subscription.cancel()));
      await _reconcileCommitted(identity, token, repository);
      if (!_isCurrent(identity, token)) return;
      await _recalculate(identity, token);
      if (!_isCurrent(identity, token)) return;
      _BudgetCostRecovery(
        this,
        ref,
      )._start(identity, token, repository, storage, lifetime);
    } catch (error) {
      if (_isCurrent(identity, token)) _source = BudgetSource.unavailable;
      AppLogger.instance.event(
        LogEvents.settingsBudgetTotalsDegraded,
        error: error,
      );
    } finally {
      if (!resolutionCompleter.isCompleted) {
        resolutionCompleter.complete();
      }
      if (!initializationCompleter.isCompleted) {
        initializationCompleter.complete();
      }
    }
  }

  Future<void> _recoverJournal(
    LocalDataIdentity identity,
    Object token,
    CostEventRepository repository,
    SecureStorageService storage,
  ) async {
    if (!_isCurrent(identity, token) ||
        _reservationLedger.journalReady(identity)) {
      return;
    }
    await _reservationLedger.initialize(identity, storage, now: _now());
    if (!_isCurrent(identity, token)) return;
    await _reconcileCommitted(identity, token, repository);
  }

  Future<void> _reconcileCommitted(
    LocalDataIdentity identity,
    Object token,
    CostEventRepository repository,
  ) {
    final result = _reconciliationTail.then(
      (_) => _reconcileCommittedNow(identity, token, repository),
    );
    _reconciliationTail = result.catchError((
      Object error,
      StackTrace stackTrace,
    ) {
      AppLogger.instance.event(
        LogEvents.settingsBudgetTotalsDegraded,
        error: error,
        stackTrace: stackTrace,
      );
    });
    return result;
  }

  Future<void> _reconcileCommittedNow(
    LocalDataIdentity identity,
    Object token,
    CostEventRepository repository,
  ) async {
    if (!_isCurrent(identity, token)) return;
    final rows = _reservationLedger.entries(identity);
    final keys = rows.map((row) => (identity, row.generationId)).toSet();
    _reconcilingGenerations.addAll(keys);
    try {
      final committed = await repository.findGenerations(
        rows.map((row) => row.generationId),
      );
      if (!_isCurrent(identity, token)) return;
      final committedIds = committed.map((row) => row.generationId).nonNulls;
      // Refresh committed spend before taking away any estimate. Admission
      // remains conservative even while the secure-storage write is pending.
      if (!await _computeLocalTotals(identity, token, repository)) return;
      if (!_isCurrent(identity, token)) return;
      for (final id in committedIds) {
        _reservationLedger.reconcile(
          identity: identity,
          generationId: id,
          now: _now(),
        );
      }
      if (_reservationLedger.journalReady(identity)) {
        await _reservationLedger.flush(identity);
      }
      if (_isCurrent(identity, token)) state = state.copyWith();
    } finally {
      _reconcilingGenerations.removeAll(keys);
    }
  }

  /// Waits only for the persisted settings read, without adding startup delay.
  Future<void> waitForResolution() async {
    if (state.isResolved) return;
    await _resolutionCompleter?.future;
  }

  /// Completes after this build loads its settings and spending totals.
  Future<void> get initialization => _waitForInitialization();

  Future<void> _waitForInitialization() async {
    await _initializationCompleter?.future;
  }

  /// Current daily spending
  double get dailySpend => _dailySpend;

  /// Current weekly spending
  double get weeklySpend => _weeklySpend;

  /// Current monthly spending
  double get monthlySpend => _monthlySpend;

  CostReservationTotals get _reservationTotals =>
      _reservationLedger.totals(_identity, _now());

  /// Current-period reservation amount, exposed for diagnostics and tests.
  double get dailyReservedSpend => _reservationTotals.daily;
  double get weeklyReservedSpend => _reservationTotals.weekly;
  double get monthlyReservedSpend => _reservationTotals.monthly;
  double get effectiveDailySpend => _dailySpend + dailyReservedSpend;
  double get effectiveWeeklySpend => _weeklySpend + weeklyReservedSpend;
  double get effectiveMonthlySpend => _monthlySpend + monthlyReservedSpend;

  /// Unsettled holds in the current periods, kept apart from settled spend so
  /// the UI can show what still awaits confirmation. Unpriced flags mark holds
  /// whose amount is not known yet. Read-only view of the ledger.
  CostReservationTotals get pendingSpend => _reservationTotals;

  int activeReservationCount({LocalDataIdentity? identity}) =>
      _reservationLedger.activeCount(identity ?? _identity, _now());

  /// Where the current figures come from
  BudgetSource get source => _localTotalsComplete && _directTotalsComplete
      ? _source
      : BudgetSource.unavailable;

  Future<void> _loadSettings(LocalDataIdentity identity, Object token) =>
      _loadBudgetSettings(
        identity: identity,
        isCurrent: () => _isCurrent(identity, token),
        preferences: () =>
            ref.read(localDataSharedPreferencesProvider(identity)),
        key: _scopedSettingsKey(identity),
        publish: (loaded) => state = loaded,
      );

  /// Update budget settings after account-scoped persistence is acknowledged.
  Future<BudgetSaveOutcome> updateSettings(
    BudgetSettings settings, {
    LocalDataIdentity? expectedIdentity,
  }) {
    final identity = _identity;
    final token = _buildToken;
    if (expectedIdentity != null && expectedIdentity != identity) {
      return Future.value(_rejectBudgetOwnerChanged());
    }
    return _saveBudgetSettings(
      settings: settings,
      identity: identity,
      resolution: waitForResolution(),
      requireCurrent: () {
        if (token == null ||
            !_isCurrent(identity, token) ||
            !state.isResolved) {
          throw const LocalDataWorkAdmissionException();
        }
      },
      preferences: () => ref.read(localDataSharedPreferencesProvider(identity)),
      write: (prefs) => prefs.setString(
        _scopedSettingsKey(identity),
        settings.copyWith(isResolved: true).encode(),
      ),
      publish: (saved) => state = saved,
    );
  }

  /// Recalculate spending from all available sources.
  ///
  /// 1. Compute local totals from cost_events (for fallback)
  /// 2. Try OpenRouter `/auth/key` → authoritative usage figures
  Future<void> recalculate() async {
    await _waitForInitialization();
    final token = _buildToken;
    if (token == null) return Future<void>.value();
    return _recalculate(_identity, token);
  }

  Future<void> _recalculate(LocalDataIdentity identity, Object token) async {
    await _recoverJournal(
      identity,
      token,
      _costEventRepo,
      ref.read(secureStorageProvider),
    );
    if (!_isCurrent(identity, token)) return;
    await _computeLocalTotals(identity, token, _costEventRepo);
    if (!_isCurrent(identity, token)) return;
    await _fetchOpenRouterBalance(identity, token, _openRouterService);
  }

  /// Compute spending totals from local cost_events table.
  Future<bool> _computeLocalTotals(
    LocalDataIdentity identity,
    Object token,
    CostEventRepository repository,
  ) async {
    try {
      final now = _now().toUtc();
      final periods = utcBudgetPeriodBounds(now);
      final attribution = await _currentCostAttributionHashes();
      if (!_isCurrent(identity, token)) return false;

      final openRouterDaily = await repository.getCostInDateRange(
        periods.dayStart,
        periods.nextDay,
        apiKeyHash: attribution.openRouterOrFallback,
      );
      final openRouterWeekly = await repository.getCostInDateRange(
        periods.weekStart,
        periods.nextDay,
        apiKeyHash: attribution.openRouterOrFallback,
      );
      final openRouterMonthly = await repository.getCostInDateRange(
        periods.monthStart,
        periods.nextMonth,
        apiKeyHash: attribution.openRouterOrFallback,
      );
      await _refreshDirectTotals(
        identity,
        token,
        repository,
        periods: periods,
        attribution: attribution,
      );
      if (!_isCurrent(identity, token)) return false;

      _dailyPeriodStart = periods.dayStart;
      _weeklyPeriodStart = periods.weekStart;
      _monthlyPeriodStart = periods.monthStart;

      if (_source == BudgetSource.openRouter) {
        _dailySpend =
            max(_openRouterDailySpend, openRouterDaily) + _directDailySpend;
        _weeklySpend =
            max(_openRouterWeeklySpend, openRouterWeekly) + _directWeeklySpend;
        _monthlySpend =
            max(_openRouterMonthlySpend, openRouterMonthly) +
            _directMonthlySpend;
      } else {
        // Local fallback counts the current OpenRouter/free-tier bucket and
        // each current direct-provider bucket exactly once.
        _dailySpend = openRouterDaily + _directDailySpend;
        _weeklySpend = openRouterWeekly + _directWeeklySpend;
        _monthlySpend = openRouterMonthly + _directMonthlySpend;
        if (_source != BudgetSource.unavailable) {
          _source = BudgetSource.local;
        }
      }

      AppLogger.instance.event(
        LogEvents.settingsBudgetTotalsTrace,
        fields: {
          'dailyCost': LogValue.ratio(openRouterDaily + _directDailySpend),
          'weeklyCost': LogValue.ratio(openRouterWeekly + _directWeeklySpend),
          'monthlyCost': LogValue.ratio(
            openRouterMonthly + _directMonthlySpend,
          ),
          'directDailyCost': LogValue.ratio(_directDailySpend),
        },
      );
      _localTotalsComplete = true;
      return true;
    } catch (e) {
      if (_isCurrent(identity, token)) _localTotalsComplete = false;
      AppLogger.instance.event(
        LogEvents.settingsBudgetTotalsDegraded,
        fields: {
          'phase': LogValue.token('local'),
          'errorRuntimeType': LogValue.errorType(e),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
        error: e,
      );
      return false;
    }
  }

  Future<void> _refreshDirectTotals(
    LocalDataIdentity identity,
    Object token,
    CostEventRepository repository, {
    BudgetPeriodBounds? periods,
    _CostAttributionHashes? attribution,
  }) async {
    final currentPeriods = periods ?? utcBudgetPeriodBounds(_now().toUtc());
    final currentAttribution =
        attribution ?? await _currentCostAttributionHashes();
    if (!_isCurrent(identity, token)) return;

    final directDaily = await _costForHashes(
      repository,
      currentPeriods.dayStart,
      currentPeriods.nextDay,
      currentAttribution.direct,
    );
    final directWeekly = await _costForHashes(
      repository,
      currentPeriods.weekStart,
      currentPeriods.nextDay,
      currentAttribution.direct,
    );
    final directMonthly = await _costForHashes(
      repository,
      currentPeriods.monthStart,
      currentPeriods.nextMonth,
      currentAttribution.direct,
    );
    if (!_isCurrent(identity, token)) return;

    _directDailySpend = directDaily;
    _directWeeklySpend = directWeekly;
    _directMonthlySpend = directMonthly;
    _directTotalsComplete = true;
  }

  Future<double> _costForHashes(
    CostEventRepository repository,
    DateTime start,
    DateTime end,
    List<String> hashes,
  ) async {
    var total = 0.0;
    for (final hash in hashes) {
      total += await repository.getCostInDateRange(
        start,
        end,
        apiKeyHash: hash,
      );
    }
    return total;
  }

  /// Fetch usage from OpenRouter's `/auth/key` endpoint.
  Future<void> _fetchOpenRouterBalance(
    LocalDataIdentity identity,
    Object token,
    OpenRouterService? openRouterService,
  ) async {
    try {
      await _refreshDirectTotals(identity, token, _costEventRepo);
    } catch (e) {
      if (_isCurrent(identity, token)) _directTotalsComplete = false;
      AppLogger.instance.event(
        LogEvents.settingsBudgetTotalsDegraded,
        fields: {
          'phase': LogValue.token('direct_refresh'),
          'errorRuntimeType': LogValue.errorType(e),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
        error: e,
      );
    }
    if (!_isCurrent(identity, token)) return;
    if (openRouterService == null) return;
    if (openRouterService.isFreeTier) {
      if (!_isCurrent(identity, token)) return;
      // The free-tier proxy has no /auth/key endpoint; its spend comes from
      // local cost events.
      _lastBalanceAttempt = _now().toUtc();
      _source = BudgetSource.local;
      return;
    }

    if (_reservationLedger.hasOpenRouterReservations(identity, _now())) {
      return;
    }
    final reservationEpoch = _reservationLedger.epoch(identity);
    _lastBalanceAttempt = _now().toUtc();
    try {
      final balance = await openRouterService.getBalance();
      if (!_isCurrent(identity, token) ||
          reservationEpoch != _reservationLedger.epoch(identity) ||
          _reservationLedger.hasOpenRouterReservations(identity, _now())) {
        return;
      }

      _openRouterDailySpend = balance.usageDaily;
      _openRouterWeeklySpend = balance.usageWeekly;
      _openRouterMonthlySpend = balance.usageMonthly;
      _dailySpend = balance.usageDaily + _directDailySpend;
      _weeklySpend = balance.usageWeekly + _directWeeklySpend;
      _monthlySpend = balance.usageMonthly + _directMonthlySpend;
      _source = BudgetSource.openRouter;
      _lastBalanceFetch = _now().toUtc();
      _setPeriodStarts(_lastBalanceFetch!);

      AppLogger.instance.event(
        LogEvents.settingsBudgetBalanceTrace,
        fields: {
          'dailyCost': LogValue.ratio(_dailySpend),
          'weeklyCost': LogValue.ratio(_weeklySpend),
          'monthlyCost': LogValue.ratio(_monthlySpend),
          'directDailyCost': LogValue.ratio(_directDailySpend),
        },
      );
    } catch (e) {
      if (!_isCurrent(identity, token)) return;
      _source = BudgetSource.unavailable;
      AppLogger.instance.event(
        LogEvents.settingsBudgetBalanceDegraded,
        fields: {'state': LogValue.token('authoritative_unavailable')},
        error: e,
      );
    }
  }

  /// Record a cost after generation completes.
  ///
  /// Optimistically adds to local counters, then refreshes
  /// OpenRouter balance asynchronously (non-blocking).
  Future<void> recordCost(double cost) async {
    if (cost <= 0) return;

    await _rollPeriodsIfNeeded();

    // Optimistic local update
    _dailySpend += cost;
    _weeklySpend += cost;
    _monthlySpend += cost;

    // Non-blocking refresh of authoritative data
    unawaited(
      _refreshBalanceIfStale().catchError((
        Object error,
        StackTrace stackTrace,
      ) {
        AppLogger.instance.event(
          LogEvents.settingsBudgetBalanceDegraded,
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
  }

  /// Adds or refines a synchronous admission reservation.
  ///
  /// Generation ID is the idempotency key. A null/non-positive amount is an
  /// unpriced sentinel, not a zero-cost estimate.
  void reserveGenerationCost({
    required LocalDataIdentity identity,
    required String generationId,
    required double? amount,
    required ApiProviderType provider,
    required String modelId,
  }) {
    _reservationLedger.reserve(
      identity: identity,
      generationId: generationId,
      amount: amount,
      provider: provider,
      modelId: modelId,
      now: _now(),
    );
    if (identity == _identity) _startRecovery?.call();
  }

  /// Serializes the budget check with creation of an identity-scoped
  /// pre-dispatch reservation.
  ///
  /// A null result is a denied admission. A non-null result must be promoted
  /// to a captured generation or released on every terminal path.
  Future<GenerationAdmissionReservation?> reserveGenerationAdmission({
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
  }) => _reserveAdmission(
    identity: identity,
    provider: provider,
    modelId: modelId,
    parent: null,
  );

  /// Admits a paid helper that runs as part of [parent]'s send, e.g. its
  /// title, search preprocessing or voice transcription.
  ///
  /// The check is the ordinary admission check except that [parent]'s own
  /// unknown cost does not refuse it: a send would otherwise block its own
  /// helpers. The parent's priced amount and every other hold still count.
  /// A parent that already settled or was released, or that belongs to
  /// another account, exempts nothing. The result is a separate hold with
  /// the same dispatch and settlement contract as any admission.
  Future<GenerationAdmissionReservation?> reserveNestedGenerationAdmission({
    required GenerationAdmissionReservation parent,
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
  }) => _reserveAdmission(
    identity: identity,
    provider: provider,
    modelId: modelId,
    parent: parent,
  );

  /// Admits an agent turn's closing answer after its time limit cut a call.
  ///
  /// The ordinary admission check, except that the unknown price of the one
  /// hold named by [exemptOperation] does not refuse it — the cut call,
  /// already dispatched and spent. It exempts nothing once that hold is
  /// priced or gone, or when it belongs to another account. Settled spend,
  /// every priced amount and every other unknown hold still count, including
  /// an earlier closing attempt's.
  ///
  /// `exemptHold` is true only when that hold was still unpriced when the
  /// admission was granted, so its price was really set aside.
  Future<({GenerationAdmissionReservation reservation, bool exemptHold})?>
  reserveClosingGenerationAdmission({
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
    required String exemptOperation,
  }) async {
    var setAside = false;
    final reservation = await _reserveAdmission(
      identity: identity,
      provider: provider,
      modelId: modelId,
      parent: null,
      closingExemption: exemptOperation,
      onClosingHoldSetAside: () => setAside = true,
    );
    return reservation == null
        ? null
        : (reservation: reservation, exemptHold: setAside);
  }

  Future<GenerationAdmissionReservation?> _reserveAdmission({
    required LocalDataIdentity identity,
    required ApiProviderType provider,
    required String modelId,
    required GenerationAdmissionReservation? parent,
    String? closingExemption,
    void Function()? onClosingHoldSetAside,
  }) async {
    final token = _buildToken;
    await _waitForInitialization();
    if (token == null || !_isCurrent(identity, token)) return null;
    await _recoverJournal(
      identity,
      token,
      _costEventRepo,
      ref.read(secureStorageProvider),
    );
    return _reservationLedger.serializeAdmission(identity, () async {
      if (!_isCurrent(identity, token)) {
        return null;
      }
      final blocked = provider == ApiProviderType.chatGpt
          ? false
          : await _shouldBlockSending(
              parent,
              closingExemption: closingExemption,
            );
      if (blocked || !_isCurrent(identity, token)) {
        return null;
      }
      await _beforeAdmissionCommit?.call();
      // The parent may have settled during the awaits above; re-read it.
      final closingHold = _liveClosingExemption(identity, closingExemption);
      final status = _currentBudgetStatus(
        exemptOperation: _liveParentOperation(parent) ?? closingHold,
      );
      if (!_isCurrent(identity, token) ||
          (provider != ApiProviderType.chatGpt &&
              state.blockOnExceed &&
              (status == BudgetStatus.exceeded ||
                  status == BudgetStatus.unavailable))) {
        return null;
      }
      if (closingHold != null) onClosingHoldSetAside?.call();
      final reservationId =
          'admission:${identity.safeLabel}:'
          '${_now().toUtc().microsecondsSinceEpoch}:${_admissionSequence++}';
      reserveGenerationCost(
        identity: identity,
        generationId: reservationId,
        amount: null,
        provider: provider,
        modelId: modelId,
      );
      late final GenerationAdmissionReservation admission;
      admission = GenerationAdmissionReservation(
        identity: identity,
        reservationId: reservationId,
        dispatch: () => _reservationLedger.dispatch(admission),
        persist: () => _reservationLedger.flush(identity),
        release: () => releaseGenerationReservation(
          identity: identity,
          generationId: reservationId,
        ),
      );
      return admission;
    });
  }

  /// Moves a live admission to the provider generation that will be settled.
  void promoteGenerationAdmission({
    required GenerationAdmissionReservation admission,
    required String generationId,
    required double? amount,
    required ApiProviderType provider,
    required String modelId,
  }) {
    if (!admission.isActive) return;
    _reservationLedger.replace(
      identity: admission.identity,
      previousGenerationId: admission.reservationId,
      generationId: generationId,
      amount: amount,
      provider: provider,
      modelId: modelId,
      now: _now(),
    );
    admission.transfer();
    if (admission.identity == _identity) _startRecovery?.call();
  }

  void releaseGenerationReservation({
    required LocalDataIdentity identity,
    required String generationId,
  }) {
    _reservationLedger.reconcile(
      identity: identity,
      generationId: generationId,
      now: _now(),
    );
  }

  /// Atomically replaces an active estimate with committed exact cost.
  ///
  /// The append-only cost-event insert is the idempotency authority. A
  /// duplicate removes the reservation without changing committed counters.
  /// There are deliberately no awaits between removal and counter adjustment.
  void reconcileGenerationCost({
    required LocalDataIdentity identity,
    required String generationId,
    required double exactCost,
    required bool isNewCostEvent,
    required ApiProviderType provider,
  }) {
    if (_reconcilingGenerations.contains((identity, generationId))) return;
    final reconciliation = _reservationLedger.reconcile(
      identity: identity,
      generationId: generationId,
      now: _now(),
    );
    if (identity != _identity) return;

    if (isNewCostEvent && exactCost > 0 && reconciliation.reservation != null) {
      final held = reconciliation.reservation;
      final bounds = utcBudgetPeriodBounds(_now());
      if (held == null || held.dayStart == bounds.dayStart) {
        _dailySpend += exactCost;
      }
      if (held == null || held.weekStart == bounds.weekStart) {
        _weeklySpend += exactCost;
      }
      if (held == null || held.monthStart == bounds.monthStart) {
        _monthlySpend += exactCost;
      }
    }
    if (provider == ApiProviderType.openRouter &&
        reconciliation.openRouterReservationsResolved) {
      _forceBalanceRefreshAfterReconciliation();
    }
  }

  /// Refresh OpenRouter balance if the cached value is stale.
  Future<void> _refreshBalanceIfStale() {
    final service = _openRouterService;
    final token = _buildToken;
    if (service == null || token == null) return Future<void>.value();
    if (_reservationLedger.hasOpenRouterReservations(_identity, _now())) {
      return Future<void>.value();
    }

    final now = _now().toUtc();
    final lastAttempt = _lastBalanceAttempt;
    if (lastAttempt != null &&
        now.difference(lastAttempt) < _balanceStaleness) {
      return _balanceFetchInFlight ?? Future<void>.value();
    }

    final inFlight = _balanceFetchInFlight;
    if (inFlight != null) return inFlight;
    final identity = _identity;
    late final Future<void> refresh;
    refresh = _fetchOpenRouterBalance(identity, token, service).whenComplete(
      () {
        if (identical(_balanceFetchInFlight, refresh)) {
          _balanceFetchInFlight = null;
        }
      },
    );
    _balanceFetchInFlight = refresh;
    return refresh;
  }

  void _forceBalanceRefreshAfterReconciliation() {
    final token = _buildToken;
    final service = _openRouterService;
    if (token == null || service == null || service.isFreeTier) return;
    final identity = _identity;

    void startFreshRefresh() {
      if (!_isCurrent(identity, token) ||
          _reservationLedger.hasOpenRouterReservations(identity, _now())) {
        return;
      }
      _lastBalanceAttempt = null;
      _detachBalanceRefresh(_refreshBalanceIfStale());
    }

    final inFlight = _balanceFetchInFlight;
    if (inFlight == null) {
      startFreshRefresh();
    } else {
      _detachBalanceRefresh(inFlight.whenComplete(startFreshRefresh));
    }
  }

  void _detachBalanceRefresh(Future<void> refresh) {
    unawaited(
      refresh.catchError((Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          LogEvents.uiAsyncDependencyDegraded,
          fields: {
            'entityKind': LogValue.token('budget_provider'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: error,
        );

        Zone.current.handleUncaughtError(error, stackTrace);
      }),
    );
  }

  /// Check if any budget limit is exceeded
  BudgetStatus checkBudgetStatus() {
    unawaited(
      _rollPeriodsIfNeeded().catchError((Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          LogEvents.settingsBudgetTotalsDegraded,
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
    unawaited(
      _refreshBalanceIfStale().catchError((
        Object error,
        StackTrace stackTrace,
      ) {
        AppLogger.instance.event(
          LogEvents.settingsBudgetBalanceDegraded,
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
    return _currentBudgetStatus();
  }

  /// The parent hold a nested admission may disregard, while it is still
  /// this account's live, unsettled admission.
  String? _liveParentOperation(GenerationAdmissionReservation? parent) {
    if (parent == null ||
        !parent.isActive ||
        parent.identity != _identity ||
        _reservationLedger.reservation(_identity, parent.reservationId) ==
            null) {
      return null;
    }
    return parent.reservationId;
  }

  /// The cut call's hold a closing admission may disregard, while it is
  /// this account's dispatched, still-unpriced hold.
  String? _liveClosingExemption(LocalDataIdentity identity, String? id) {
    if (id == null || identity != _identity) return null;
    final live = _reservationLedger
        .entries(identity)
        .any(
          (row) => row.operationId == id && row.dispatched && row.isUnpriced,
        );
    return live ? id : null;
  }

  BudgetStatus _currentBudgetStatus({String? exemptOperation}) {
    if (!state.isResolved || !state.hasValidLimits) {
      return BudgetStatus.unavailable;
    }
    if (state.hasLimits && !(_initializationCompleter?.isCompleted ?? false)) {
      return BudgetStatus.unavailable;
    }
    if (!state.hasLimits) {
      return BudgetStatus.ok;
    }
    if ((state.dailyLimit != null && _dailySpend >= state.dailyLimit!) ||
        (state.weeklyLimit != null && _weeklySpend >= state.weeklyLimit!) ||
        (state.monthlyLimit != null && _monthlySpend >= state.monthlyLimit!)) {
      return BudgetStatus.exceeded;
    }
    if (_source == BudgetSource.unavailable ||
        !_localTotalsComplete ||
        !_directTotalsComplete) {
      return BudgetStatus.unavailable;
    }

    final reservations = _reservationLedger.totals(
      _identity,
      _now(),
      exemptUnpricedOperation: exemptOperation,
    );
    if (state.blockOnExceed &&
        ((state.dailyLimit != null && reservations.unpricedDaily) ||
            (state.weeklyLimit != null && reservations.unpricedWeekly) ||
            (state.monthlyLimit != null && reservations.unpricedMonthly))) {
      return BudgetStatus.unavailable;
    }
    final dailySpend = _dailySpend + reservations.daily;
    final weeklySpend = _weeklySpend + reservations.weekly;
    final monthlySpend = _monthlySpend + reservations.monthly;

    // Check if exceeded
    if (state.dailyLimit != null && dailySpend >= state.dailyLimit!) {
      return BudgetStatus.unavailable;
    }
    if (state.weeklyLimit != null && weeklySpend >= state.weeklyLimit!) {
      return BudgetStatus.unavailable;
    }
    if (state.monthlyLimit != null && monthlySpend >= state.monthlyLimit!) {
      return BudgetStatus.unavailable;
    }

    // Check if warning threshold reached
    if (state.dailyLimit != null &&
        dailySpend >= state.dailyLimit! * state.alertThreshold) {
      return BudgetStatus.warning;
    }
    if (state.weeklyLimit != null &&
        weeklySpend >= state.weeklyLimit! * state.alertThreshold) {
      return BudgetStatus.warning;
    }
    if (state.monthlyLimit != null &&
        monthlySpend >= state.monthlyLimit! * state.alertThreshold) {
      return BudgetStatus.warning;
    }

    return BudgetStatus.ok;
  }

  /// Why unsettled billing, rather than committed spend, prevents admission.
  BudgetPendingReason? get pendingReason {
    if (!_reservationLedger.journalReady(_identity)) {
      return BudgetPendingReason.journalUnavailable;
    }
    if (!_reservationLedger.hasCapacity(_identity)) {
      return BudgetPendingReason.unsettledCost;
    }
    // A failed authoritative check blocks on its own and would outlast the
    // holds, so blaming them would promise a recovery that is not coming.
    if (_source == BudgetSource.unavailable ||
        !_localTotalsComplete ||
        !_directTotalsComplete) {
      return null;
    }
    if (!state.blockOnExceed || !state.hasLimits) return null;
    final held = _reservationTotals;
    bool applies(
      double committed,
      double reserved,
      bool unpriced,
      double? cap,
    ) =>
        cap != null &&
        committed < cap &&
        (unpriced || committed + reserved >= cap);
    if (applies(
          _dailySpend,
          held.daily,
          held.unpricedDaily,
          state.dailyLimit,
        ) ||
        applies(
          _weeklySpend,
          held.weekly,
          held.unpricedWeekly,
          state.weeklyLimit,
        ) ||
        applies(
          _monthlySpend,
          held.monthly,
          held.unpricedMonthly,
          state.monthlyLimit,
        )) {
      return BudgetPendingReason.unsettledCost;
    }
    return null;
  }

  /// Describe the current budget warning without constructing display text.
  BudgetWarning? getBudgetWarning() {
    final reservations = _reservationTotals;
    final status = checkBudgetStatus();
    if (status == BudgetStatus.unavailable) {
      return BudgetSpendingUnavailableWarning(pendingReason: pendingReason);
    }
    return BudgetWarning.fromBudget(
      status: status,
      source: _source,
      settings: state,
      dailySpend: _dailySpend + reservations.daily,
      weeklySpend: _weeklySpend + reservations.weekly,
      monthlySpend: _monthlySpend + reservations.monthly,
    );
  }

  /// Whether sending should be blocked due to budget
  Future<bool> shouldBlockSending() => _shouldBlockSending(null);

  /// Rechecks all costs, exempting only this live send's own unknown hold.
  Future<bool> shouldBlockSendingForAdmission(
    GenerationAdmissionReservation hold,
  ) async =>
      await _shouldBlockSending(hold) ||
      hold.isDispatched ||
      _liveParentOperation(hold) == null;

  Future<bool> _shouldBlockSending(
    GenerationAdmissionReservation? hold, {
    String? closingExemption,
  }) async {
    await waitForResolution();
    if (!state.isResolved) return true;
    await _waitForInitialization();
    // Chat sends, agent turns and paid helpers (title, search preprocessing,
    // voice transcription, OCR, TTS) are admitted through
    // reserveGenerationAdmission or its nested form, whose dispatch()
    // checks journal readiness; this check alone does not.
    if (!state.blockOnExceed || !state.hasLimits) return false;
    await _rollPeriodsIfNeeded();
    await _refreshBalanceIfStale();
    final status = _currentBudgetStatus(
      exemptOperation:
          _liveParentOperation(hold) ??
          _liveClosingExemption(_identity, closingExemption),
    );
    return state.blockOnExceed &&
        (status == BudgetStatus.exceeded || status == BudgetStatus.unavailable);
  }

  Future<void> _rollPeriodsIfNeeded() async {
    final token = _buildToken;
    if (token == null) return;
    final now = _now().toUtc();
    final dayStart = _utcDayStart(now);
    final weekStart = _utcWeekStart(now);
    final monthStart = _utcMonthStart(now);
    var changed = false;
    if (_dailyPeriodStart != dayStart) {
      _dailyPeriodStart = dayStart;
      _dailySpend = 0;
      _openRouterDailySpend = 0;
      _directDailySpend = 0;
      changed = true;
    }
    if (_weeklyPeriodStart != weekStart) {
      _weeklyPeriodStart = weekStart;
      _weeklySpend = 0;
      _openRouterWeeklySpend = 0;
      _directWeeklySpend = 0;
      changed = true;
    }
    if (_monthlyPeriodStart != monthStart) {
      _monthlyPeriodStart = monthStart;
      _monthlySpend = 0;
      _openRouterMonthlySpend = 0;
      _directMonthlySpend = 0;
      changed = true;
    }
    if (!changed) return;

    if (_source == BudgetSource.openRouter) {
      _lastBalanceFetch = null;
      _lastBalanceAttempt = null;
    }
    await _computeLocalTotals(_identity, token, _costEventRepo);
  }

  void _setPeriodStarts(DateTime now) {
    final utc = now.toUtc();
    _dailyPeriodStart = _utcDayStart(utc);
    _weeklyPeriodStart = _utcWeekStart(utc);
    _monthlyPeriodStart = _utcMonthStart(utc);
  }

  DateTime _utcDayStart(DateTime value) =>
      DateTime.utc(value.year, value.month, value.day);

  DateTime _utcWeekStart(DateTime value) {
    final day = _utcDayStart(value);
    return DateTime.utc(day.year, day.month, day.day - (day.weekday - 1));
  }

  DateTime _utcMonthStart(DateTime value) =>
      DateTime.utc(value.year, value.month, 1);

  Future<_CostAttributionHashes> _currentCostAttributionHashes() async {
    try {
      final storage = ref.read(secureStorageProvider);
      final openRouterKey = await storage.getApiKey(ApiProvider.openRouter);
      final directHashes = <String>[];
      for (final provider in const [ApiProvider.openAi, ApiProvider.google]) {
        final apiKey = await storage.getApiKey(provider);
        if (apiKey != null && apiKey.isNotEmpty) {
          directHashes.add(
            hashApiKeyForCostBucket(
              bucket: 'direct_${provider.name}',
              apiKey: apiKey,
            ),
          );
        }
      }
      final isFreeTier = await ref.read(isFreeTierModeProvider.future);
      return _CostAttributionHashes(
        openRouterOrFallback: openRouterKey != null && openRouterKey.isNotEmpty
            ? hashApiKey(openRouterKey)
            : (isFreeTier ? 'free_tier' : 'unknown'),
        direct: directHashes,
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.settingsBudgetAttributionDegraded,
        fields: {
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
        error: error,
      );
      // An unreadable key is not evidence that its spending bucket is empty.
      rethrow;
    }
  }
}

/// Global provider for budget management.
///
/// Injects CostEventRepository (for local fallback) and
/// OpenRouterService (for authoritative usage via /auth/key).
final budgetProvider = NotifierProvider<BudgetNotifier, BudgetSettings>(
  BudgetNotifier.new,
);

final isBudgetResolvedProvider = Provider<bool>((ref) {
  return ref.watch(budgetProvider.select((settings) => settings.isResolved));
});
