// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/local_data/local_data_identity.dart';
import '../../features/models/data/repositories/model_repository.dart';
import '../api/streaming_chunk.dart';
import '../storage/secure_storage_service.dart';
import 'cost_reservation_journal.dart';
import 'direct_model_pricing.dart';
import 'generation_cost_lookup.dart';

/// Pure catalog-pricing estimate shared by reservations and durable direct
/// settlement; see [catalogTokenPrice] for where the price comes from.
double? estimateCatalogGenerationCost({
  required Iterable<UnifiedModel> models,
  required ApiProviderType provider,
  required String modelId,
  required TokenUsage? usage,
}) {
  if (usage == null ||
      !usage.costEstimateQualified ||
      usage.promptTokens < 0 ||
      usage.completionTokens < 0) {
    return null;
  }
  if (provider == ApiProviderType.google) {
    return estimateGoogleDirectCost(modelId, usage);
  }
  final price = catalogTokenPrice(
    models: models,
    provider: provider,
    modelId: modelId,
  );
  if (price == null) return null;
  final estimate =
      usage.promptTokens * price.prompt +
      usage.completionTokens * price.completion;
  return estimate.isFinite && estimate > 0 ? estimate.toDouble() : null;
}

/// Associates one provider generation with the estimate that synchronous
/// admission should reserve; a null amount is unpriced, never zero cost.
final class GenerationCostReservationRequest {
  const GenerationCostReservationRequest(this.generationId, this.amount);

  final String generationId;
  final double? amount;
}

/// One admitted paid generation whose estimate has not been captured yet.
///
/// The reservation is identity-scoped in [CostReservationLedger]. Ownership
/// moves to the real provider generation when one is captured, or is released
/// directly when the operation terminates before that point.
final class GenerationAdmissionReservation {
  GenerationAdmissionReservation({
    required this.identity,
    required this.reservationId,
    required void Function() release,
    Future<void> Function()? dispatch,
    Future<void> Function()? persist,
  }) : _release = release,
       _dispatch = dispatch,
       _persist = persist;

  final LocalDataIdentity identity;
  final String reservationId;
  final void Function() _release;
  bool _active = true;
  bool _dispatched = false;
  final Future<void> Function()? _dispatch;
  final Future<void> Function()? _persist;
  bool get isDispatched => _dispatched;
  GenerationSettlementState get settlementState => _dispatched
      ? GenerationSettlementState.dispatchedUnresolved
      : GenerationSettlementState.notDispatched;

  Future<void> dispatch() async {
    if (!_active) throw StateError('Admission no longer active');
    _dispatched = true;
    await _dispatch?.call();
  }

  bool get isActive => _active;

  void release() {
    if (!_active || _dispatched) return;
    _active = false;
    _release();
  }

  /// Releases a hold for a payload the device refused to send.
  ///
  /// [release] deliberately ignores a dispatched hold: once bytes may have
  /// reached the provider the cost is unknown, never zero. A pre-send consent
  /// refusal is the one case where a dispatched hold is known to be
  /// un-billable — the transfer fence throws before the request is handed to
  /// the HTTP adapter — so the reservation must not survive as an unknown.
  void releaseRefusedDispatch() {
    if (!_active) return;
    _active = false;
    _dispatched = false;
    _release();
  }

  /// Saves this identity's dispatched holds after the admission changed
  /// in memory, e.g. once it was promoted to its provider generation or its
  /// refused dispatch was released. Without this a restart would restore the
  /// pre-promotion row, which no provider lookup can settle.
  Future<void> persist() async => _persist?.call();

  /// Transfers ownership without invoking the ordinary release callback.
  bool transfer() {
    if (!_active) return false;
    _active = false;
    return true;
  }
}

/// Builds synchronous reservation inputs without depending on chat/agent state.
List<GenerationCostReservationRequest> planGenerationCostReservations({
  required Iterable<UnifiedModel> models,
  required UnifiedModel model,
  required Iterable<String> generationIds,
  required Map<String, TokenUsage> generationUsage,
  String? fallbackGenerationId,
  TokenUsage? directUsage,
  double? directReportedCost,
  bool webSearchUsed = false,
}) {
  if (model.provider != ApiProviderType.openRouter) {
    final reported = directReportedCost;
    return [
      GenerationCostReservationRequest(
        fallbackGenerationId!,
        reported != null && reported > 0
            ? reported
            : estimateCatalogGenerationCost(
                    models: models,
                    provider: model.provider,
                    modelId: model.id,
                    usage: directUsage,
                  ) ??
                  (directUsage != null &&
                          isKnownFreeModel(
                            models: models,
                            provider: model.provider,
                            modelId: model.id,
                          )
                      ? 0.0
                      : null),
      ),
    ];
  }

  final ids = generationIds.toList(growable: false);
  if (ids.isEmpty) {
    return fallbackGenerationId == null
        ? const []
        : [GenerationCostReservationRequest(fallbackGenerationId, null)];
  }
  var flatSearchReserved = false;
  return ids
      .map((generationId) {
        final usage = generationUsage[generationId];
        final reported = usage?.cost;
        var amount = reported != null && reported > 0
            ? reported
            : estimateCatalogGenerationCost(
                    models: models,
                    provider: model.provider,
                    modelId: model.id,
                    usage: usage,
                  ) ??
                  (usage != null &&
                          isKnownFreeModel(
                            models: models,
                            provider: model.provider,
                            modelId: model.id,
                          )
                      ? 0.0
                      : null);
        if ((reported == null || reported <= 0) &&
            amount != null &&
            !flatSearchReserved &&
            webSearchUsed &&
            model.webSearchPricing != null) {
          amount += model.webSearchPricing!;
          flatSearchReserved = true;
        }
        return GenerationCostReservationRequest(generationId, amount);
      })
      .toList(growable: false);
}

/// One process-local estimate held until the append-only cost ledger settles.
///
/// A null [amount] is an intentionally unpriced reservation. It must never be
/// treated as zero by admission when blocking is enabled.
final class GenerationCostReservation {
  const GenerationCostReservation({
    required this.identity,
    required this.generationId,
    required this.amount,
    required this.provider,
    required this.modelId,
    required this.createdAt,
    required this.dayStart,
    required this.weekStart,
    required this.monthStart,
    this.operationId,
    this.dispatched = false,
  });

  final LocalDataIdentity identity;
  final String generationId;
  final double? amount;
  final ApiProviderType provider;
  final String modelId;
  final DateTime createdAt;
  final DateTime dayStart;
  final DateTime weekStart;
  final DateTime monthStart;
  final String? operationId;
  final bool dispatched;

  bool get isUnpriced => amount == null;

  GenerationCostReservation withAmount(double? nextAmount, {bool? dispatched}) {
    return GenerationCostReservation(
      identity: identity,
      generationId: generationId,
      amount: nextAmount,
      provider: provider,
      modelId: modelId,
      createdAt: createdAt,
      dayStart: dayStart,
      weekStart: weekStart,
      monthStart: monthStart,
      operationId: operationId,
      dispatched: dispatched ?? this.dispatched,
    );
  }
}

/// Reservation totals that apply to the current UTC budget periods.
final class CostReservationTotals {
  const CostReservationTotals({
    this.daily = 0,
    this.weekly = 0,
    this.monthly = 0,
    this.unpricedDaily = false,
    this.unpricedWeekly = false,
    this.unpricedMonthly = false,
  });

  final double daily;
  final double weekly;
  final double monthly;
  final bool unpricedDaily;
  final bool unpricedWeekly;
  final bool unpricedMonthly;
}

/// Result of removing a reservation after the cost-event insert resolves.
final class CostReservationReconciliation {
  const CostReservationReconciliation({
    required this.reservation,
    required this.openRouterReservationsResolved,
  });

  final GenerationCostReservation? reservation;
  final bool openRouterReservationsResolved;
}

/// Identity-partitioned, process-local reservations for unsettled generations.
///
/// The append-only `cost_events` table remains the source of committed truth.
/// This ledger only closes the interval between generation completion and that
/// durable insert. Entries naturally stop contributing as their creation
/// period rolls over. Readable unresolved records are retained; an unreadable
/// journal episode has the fixed age bound documented by its loader.
final class CostReservationLedger {
  CostReservationLedger({this.maxAge = CostReservationJournal.maxHoldAge});

  final Duration maxAge;
  final Map<LocalDataIdentity, CostReservationJournal> _journals = {};
  final Set<LocalDataIdentity> _journalReady = {};
  final Set<LocalDataIdentity> _journalFailed = {};
  final Map<LocalDataIdentity, Set<String>> _unconfirmedRemovals = {};

  bool journalReady(LocalDataIdentity identity) =>
      _journalReady.contains(identity) && !_journalFailed.contains(identity);

  bool hasCapacity(LocalDataIdentity identity) =>
      (_byIdentity[identity]?.length ?? 0) < CostReservationJournal.maxRecords;

  List<GenerationCostReservation> entries(LocalDataIdentity identity) =>
      List.unmodifiable(_byIdentity[identity]?.values ?? []);

  Future<void> initialize(
    LocalDataIdentity identity,
    SecureStorageService storage, {
    DateTime? now,
  }) => serializeAdmission(identity, () async {
    if (journalReady(identity)) return;
    await _loadJournal(CostReservationJournal(storage, identity), now: now);
  });

  Future<void> _loadJournal(
    CostReservationJournal journal, {
    DateTime? now,
  }) async {
    final identity = journal.identity;
    try {
      final rows = await journal.read(now: now);
      // A terminal callback can release a hold while the read is pending.
      final removedOperations = _unconfirmedRemovals[identity];
      final liveOperations = entries(
        identity,
      ).map((row) => row.operationId ?? row.generationId).toSet();
      for (final row in rows) {
        // A failed mapping save may leave a newer alias in memory. Merge by
        // the operation, never by its mutable provider ID.
        if (liveOperations.contains(row.operationId) ||
            removedOperations?.contains(row.operationId) == true) {
          continue;
        }
        final id = row.generationId ?? row.operationId;
        reserve(
          identity: identity,
          generationId: id,
          amount: row.amount,
          provider: row.provider,
          modelId: row.modelId,
          now: row.createdAt,
          operationId: row.operationId,
          dispatched: true,
        );
      }
      _journals[identity] = journal;
      _journalReady.add(identity);
      if (journal.recoveredFromCorruption) {
        _journalFailed.add(identity);
      } else {
        _journalFailed.remove(identity);
      }
    } catch (error) {
      _journalFailed.add(identity);
      rethrow;
    }
  }

  Future<void> dispatch(GenerationAdmissionReservation admission) =>
      serializeAdmission(admission.identity, () async {
        final identity = admission.identity;
        final row = reservation(identity, admission.reservationId);
        if (!journalReady(identity)) {
          // No dispatch-intent write was attempted for an unsent lease.
          // Retain rows from failed writes, whose dispatch state is uncertain.
          if (row != null && !row.dispatched) {
            reconcile(
              identity: identity,
              generationId: admission.reservationId,
              now: row.createdAt,
            );
          }
          throw StateError('Cost journal not ready');
        }
        if (row == null) throw StateError('Cost admission missing');
        _byIdentity[identity]![admission.reservationId] = row.withAmount(
          row.amount,
          dispatched: true,
        );
        await _persist(identity);
      });

  /// Persists dispatched holds. A proven OpenRouter refusal allows reloading
  /// an unready journal when releasing its admission or saving the remaining
  /// holds after the release was confirmed.
  Future<void> flush(
    LocalDataIdentity identity, {
    String? refusedOpenRouterAdmissionId,
    bool recoverAfterRefusalRelease = false,
  }) => serializeAdmission(identity, () async {
    final journal = _journals[identity];
    if (journal == null && !entries(identity).any((row) => row.dispatched)) {
      return;
    }
    if ((refusedOpenRouterAdmissionId != null || recoverAfterRefusalRelease) &&
        journal != null &&
        !journalReady(identity)) {
      await _loadJournal(journal);
    }
    if (refusedOpenRouterAdmissionId != null) {
      final hold = reservation(identity, refusedOpenRouterAdmissionId);
      if (hold != null &&
          hold.dispatched &&
          hold.provider == ApiProviderType.openRouter &&
          hold.operationId == refusedOpenRouterAdmissionId) {
        reconcile(
          identity: identity,
          generationId: refusedOpenRouterAdmissionId,
          now: hold.createdAt,
        );
      }
    }
    await _persist(identity);
  });

  Future<void> _persist(LocalDataIdentity identity) async {
    if (!journalReady(identity)) throw StateError('Cost journal not ready');
    final snapshot = [
      for (final row in entries(identity))
        if (row.dispatched)
          CostReservationJournalEntry(
            operationId: row.operationId ?? row.generationId,
            generationId: row.generationId == row.operationId
                ? null
                : row.generationId,
            provider: row.provider,
            modelId: row.modelId,
            createdAt: row.createdAt,
            amount: row.amount,
          ),
    ];
    final pendingRemovals = _unconfirmedRemovals[identity];
    final removalsInSnapshot = pendingRemovals?.difference(
      snapshot.map((row) => row.operationId).toSet(),
    );
    try {
      await _journals[identity]!.replace(snapshot);
      // A confirmed snapshot covers only removals captured before the write.
      if (removalsInSnapshot != null) {
        pendingRemovals!.removeAll(removalsInSnapshot);
        if (pendingRemovals.isEmpty) _unconfirmedRemovals.remove(identity);
      }
    } catch (error) {
      _journalFailed.add(identity);
      rethrow;
    }
  }

  final Map<LocalDataIdentity, Map<String, GenerationCostReservation>>
  _byIdentity = {};
  final Map<LocalDataIdentity, int> _epochs = {};
  final Map<LocalDataIdentity, Future<void>> _admissionTails = {};

  Future<T> serializeAdmission<T>(
    LocalDataIdentity identity,
    Future<T> Function() operation,
  ) async {
    final predecessor = _admissionTails[identity] ?? Future<void>.value();
    final completed = Completer<void>();
    final tail = completed.future;
    _admissionTails[identity] = tail;
    await predecessor;
    try {
      return await operation();
    } finally {
      completed.complete();
      if (identical(_admissionTails[identity], tail)) {
        await _admissionTails.remove(identity);
      }
    }
  }

  int epoch(LocalDataIdentity identity) => _epochs[identity] ?? 0;

  int activeCount(LocalDataIdentity identity, DateTime now) {
    return _byIdentity[identity]?.length ?? 0;
  }

  bool hasOpenRouterReservations(LocalDataIdentity identity, DateTime now) {
    return _byIdentity[identity]?.values.any(
          (entry) =>
              entry.provider == ApiProviderType.openRouter &&
              entry.monthStart ==
                  DateTime.utc(now.toUtc().year, now.toUtc().month),
        ) ??
        false;
  }

  GenerationCostReservation? reservation(
    LocalDataIdentity identity,
    String generationId,
  ) {
    return _byIdentity[identity]?[generationId];
  }

  void reserve({
    required LocalDataIdentity identity,
    required String generationId,
    required double? amount,
    required ApiProviderType provider,
    required String modelId,
    required DateTime now,
    String? operationId,
    bool dispatched = false,
  }) {
    if (generationId.isEmpty) {
      throw ArgumentError.value(
        generationId,
        'generationId',
        'must not be empty',
      );
    }
    final utcNow = now.toUtc();
    final normalizedAmount = amount != null && amount.isFinite && amount >= 0
        ? amount
        : null;
    final reservations = _byIdentity.putIfAbsent(identity, () => {});
    final stableId = operationId ?? generationId;
    final existing =
        reservations[generationId] ??
        reservations.values
            .where((row) => row.operationId == stableId)
            .firstOrNull;
    if (existing != null) {
      if (existing.amount == normalizedAmount) return;
      reservations[existing.generationId] = existing.withAmount(
        normalizedAmount,
      );
      _advanceEpoch(identity);
      return;
    }

    final dayStart = DateTime.utc(utcNow.year, utcNow.month, utcNow.day);
    final weekStart = DateTime.utc(
      dayStart.year,
      dayStart.month,
      dayStart.day - (dayStart.weekday - 1),
    );
    reservations[generationId] = GenerationCostReservation(
      identity: identity,
      generationId: generationId,
      amount: normalizedAmount,
      provider: provider,
      modelId: modelId,
      createdAt: utcNow,
      dayStart: dayStart,
      weekStart: weekStart,
      monthStart: DateTime.utc(utcNow.year, utcNow.month),
      operationId: operationId ?? generationId,
      dispatched: dispatched,
    );
    _advanceEpoch(identity);
  }

  /// Sums the holds that apply to [now]'s UTC periods.
  ///
  /// [exemptUnpricedOperation] names one operation whose unknown cost is
  /// left out of the unpriced flags; a priced amount for it still counts.
  CostReservationTotals totals(
    LocalDataIdentity identity,
    DateTime now, {
    String? exemptUnpricedOperation,
  }) {
    final utcNow = now.toUtc();
    final dayStart = DateTime.utc(utcNow.year, utcNow.month, utcNow.day);
    final weekStart = DateTime.utc(
      dayStart.year,
      dayStart.month,
      dayStart.day - (dayStart.weekday - 1),
    );
    final monthStart = DateTime.utc(utcNow.year, utcNow.month);
    var daily = 0.0;
    var weekly = 0.0;
    var monthly = 0.0;
    var unpricedDaily = false;
    var unpricedWeekly = false;
    var unpricedMonthly = false;

    for (final entry
        in _byIdentity[identity]?.values ??
            const <GenerationCostReservation>[]) {
      final appliesDaily = entry.dayStart == dayStart;
      final appliesWeekly = entry.weekStart == weekStart;
      final appliesMonthly = entry.monthStart == monthStart;
      if (entry.isUnpriced) {
        if (exemptUnpricedOperation != null &&
            entry.operationId == exemptUnpricedOperation) {
          continue;
        }
        unpricedDaily |= appliesDaily;
        unpricedWeekly |= appliesWeekly;
        unpricedMonthly |= appliesMonthly;
        continue;
      }
      if (appliesDaily) daily += entry.amount!;
      if (appliesWeekly) weekly += entry.amount!;
      if (appliesMonthly) monthly += entry.amount!;
    }

    return CostReservationTotals(
      daily: daily,
      weekly: weekly,
      monthly: monthly,
      unpricedDaily: unpricedDaily,
      unpricedWeekly: unpricedWeekly,
      unpricedMonthly: unpricedMonthly,
    );
  }

  CostReservationReconciliation reconcile({
    required LocalDataIdentity identity,
    required String generationId,
    required DateTime now,
  }) {
    final reservations = _byIdentity[identity];
    final removed = reservations?.remove(generationId);
    if (removed != null) {
      if (removed.dispatched) {
        _unconfirmedRemovals
            .putIfAbsent(identity, () => {})
            .add(removed.operationId ?? removed.generationId);
      }
      if (reservations!.isEmpty) _byIdentity.remove(identity);
      _advanceEpoch(identity);
    }
    return CostReservationReconciliation(
      reservation: removed,
      openRouterReservationsResolved:
          removed?.provider == ApiProviderType.openRouter &&
          !hasOpenRouterReservations(identity, now),
    );
  }

  /// Atomically replaces a pre-dispatch admission with its captured
  /// generation estimate. There is no observation point where neither
  /// reservation contributes to admission.
  void replace({
    required LocalDataIdentity identity,
    required String previousGenerationId,
    required String generationId,
    required double? amount,
    required ApiProviderType provider,
    required String modelId,
    required DateTime now,
  }) {
    final utcNow = now.toUtc();
    final reservations = _byIdentity[identity];
    final previous = reservations?.remove(previousGenerationId);
    final removed = previous != null;
    if (reservations != null && reservations.isEmpty) {
      _byIdentity.remove(identity);
    }
    reserve(
      identity: identity,
      generationId: generationId,
      amount: amount,
      provider: provider,
      modelId: modelId,
      now: previous?.createdAt ?? utcNow,
      operationId: previous?.operationId,
      dispatched: previous?.dispatched ?? false,
    );
    if (removed) _advanceEpoch(identity);
  }

  void _advanceEpoch(LocalDataIdentity identity) {
    _epochs[identity] = epoch(identity) + 1;
  }
}

/// The ledger survives budget rebuilds; dispatched operations use its journal.
final costReservationLedgerProvider = Provider<CostReservationLedger>(
  (_) => CostReservationLedger(),
);

/// Owns settlement waits without changing the durable billing evidence.
/// Disposing ends local waits; it does not claim that provider I/O was undone.
final class CostSettlementLifetime {
  final Set<void Function()> _cancel = {};

  /// Whether this owner has stopped settlement work.
  bool get isDisposed => _disposed;
  bool _disposed = false;

  /// A retry delay whose timer is cancelled with its owner.
  Future<void> delay(Duration duration) {
    if (_disposed) return Future<void>.value();
    final completed = Completer<void>();
    late final Timer timer;
    void cancel() {
      timer.cancel();
      if (!completed.isCompleted) completed.complete();
    }

    timer = Timer(duration, () {
      _cancel.remove(cancel);
      completed.complete();
    });
    _cancel.add(cancel);
    return completed.future;
  }

  /// Releases an outer deadline when the owner goes away, retaining unknowns.
  Future<T?> wait<T>(Future<T> operation) async {
    final cancelled = Completer<T?>();
    void cancel() => cancelled.complete(null);
    if (_disposed) {
      cancel();
    } else {
      _cancel.add(cancel);
    }
    try {
      return await Future.any<T?>([operation, cancelled.future]);
    } finally {
      _cancel.remove(cancel);
    }
  }

  /// Cancels timers and wakes callers so their lifetime checks can finish.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final cancel in _cancel.toList()) {
      cancel();
    }
    _cancel.clear();
  }
}
