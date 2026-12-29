// SPDX-License-Identifier: MIT
import 'dart:async';

import 'add_code_refresh.dart';
import 'protocol/protocol.dart';
import 'trusted_add_auto_diagnostics.dart';

/// One durable read identity per endpoint, shared across foreground and runtime
/// recovery. Only authenticated evidence completes a read; queue pending does
/// not release the relay's unresolved slot.
final class TrustedAddAutoEvidenceReader {
  TrustedAddAutoEvidenceReader({
    int Function()? elapsed,
    int Function()? wallNow,
    String? boot,
  }) : elapsed = elapsed ?? (() => _clock.elapsedMilliseconds),
       wallNow = wallNow ?? (() => DateTime.now().millisecondsSinceEpoch),
       boot = boot ?? hex(randomBytes(16));

  static final _clock = Stopwatch()..start();
  final int Function() elapsed, wallNow;
  final String boot;
  final _active =
      <String, ({Future<Map<String, dynamic>?> future, bool owner})>{};

  void _age(Map<String, dynamic> slot) {
    final time = elapsed();
    final recovered = slot['boot'] != boot;
    final delta = slot['boot'] == boot
        ? (time - (slot['sample'] as int)).clamp(0, 65000)
        : 0;
    slot['remaining'] = ((slot['remaining'] as int) - delta).clamp(0, 65000);
    final wall = wallNow();
    final wallDelta = slot['wallSample'] == null
        ? null
        : wall - (slot['wallSample'] as int);
    // Wall time may withdraw polling after suspension or clock changes. It
    // never releases the endpoint lease or permits earlier request renewal.
    final pollElapsed = wallDelta != null && wallDelta > delta
        ? wallDelta
        : delta;
    slot['pollRemaining'] = recovered || wallDelta == null || wallDelta < 0
        ? 0
        : ((slot['pollRemaining'] as int? ?? 0) - pollElapsed).clamp(0, 45000);
    slot['wallSample'] = wall;
    slot['boot'] = boot;
    slot['sample'] = time;
  }

  /// Called inside the state transaction. Restart conservatively retains the
  /// saved lease wait; wall-clock jumps can never expire an active relay slot.
  Future<Map<String, dynamic>> request(
    Map<String, dynamic> state, {
    required String endpoint,
    required String group,
    required Future<Map<String, dynamic>> Function() create,
    Map<String, dynamic>? previous,
    AddAutoSide side = AddAutoSide.survivor,
  }) async {
    final rows = protocolMap(state['r7EvidenceReads'] ?? <String, dynamic>{});
    final slot = rows[endpoint] as Map<String, dynamic>?;
    if (slot != null) {
      _age(slot);
      final result = slot['evidence'];
      final terminal =
          result != null &&
          !['pending', 'unavailable'].contains(result['body']['state']);
      final active = _active.containsKey(canonicalString(slot['request']));
      if ((slot['remaining'] > 0 || active) && result == null || terminal) {
        if (slot['request']['body']['group_id'] != group) {
          // A different group may not consume this endpoint's unresolved slot.
          if ((slot['remaining'] > 0 || active) && result == null) {
            AddAutoTrace(
              AddAutoOperation.read,
              side,
              phase: AddAutoPhase.pending,
            ).degrade(AddAutoFailure.workBusy);
            state['r7EvidenceReads'] = rows;
            return previous ?? await create();
          }
        } else {
          state['r7EvidenceReads'] = rows;
          return protocolMap(slot['request']);
        }
      }
    }
    if (slot != null && slot['evidence'] == null) {
      AddAutoTrace(
        AddAutoOperation.read,
        side,
        phase: AddAutoPhase.recovery,
      ).degrade(AddAutoFailure.idleTimeout);
    }
    if (rows.length >= 64 && slot == null) protocolFail('limit_exceeded');
    final request = slot == null && previous != null
        ? previous
        : await create();
    rows[endpoint] = {
      'request': request,
      'boot': boot,
      'sample': elapsed(),
      'wallSample': wallNow(),
      'remaining': 65000,
      'pollRemaining': 45000,
      'dispatched': false,
    };
    state['r7EvidenceReads'] = rows;
    return request;
  }

  /// Single-flight includes admission, fetching and verified-result storage.
  /// The caller's opener must authenticate HPKE, signature and exact request.
  Future<Map<String, dynamic>?> read({
    required SecureProtocolStore store,
    required Map<String, dynamic> request,
    required String side,
    required Future<Map<String, dynamic>?> Function() fetch,
    bool idle = false,
    int reserve = 0,
    Duration idleInterval = Duration.zero,
    bool acceptPushedEvidence = false,
  }) {
    final key = canonicalString(request);
    if (idle && _active[key]?.owner == true) {
      // Runtime reconciliation must not join an owner's terminal long-poll:
      // commit itself waits for that runtime tick. Leave the exact read/lease
      // with its existing owner and apply its evidence on the next pass.
      AddAutoTrace(
        AddAutoOperation.read,
        AddAutoSide.values.byName(side),
        phase: AddAutoPhase.pending,
      ).degrade(AddAutoFailure.workBusy);
      return Future.value(null);
    }
    final fetched = _active.putIfAbsent(key, () {
      final work = _read(
        store: store,
        request: request,
        side: side,
        fetch: fetch,
        idle: idle,
        reserve: reserve,
        idleInterval: idleInterval,
      );
      return (
        future: work.whenComplete(() {
          _active.remove(key);
        }),
        owner: side == 'owner',
      );
    });
    return acceptPushedEvidence
        ? _withPushedEvidence(store, request, side, fetched.future)
        : fetched.future;
  }

  /// A notice may arrive after HTTP retrieval starts. Deliver it to the same
  /// session verifier immediately, without cancelling or renewing that read's
  /// single-flight lease. Its eventual result remains observed and correlated.
  Future<Map<String, dynamic>?> _withPushedEvidence(
    SecureProtocolStore store,
    Map<String, dynamic> request,
    String side,
    Future<Map<String, dynamic>?> fetched,
  ) async {
    final ready = Completer<Map<String, dynamic>?>();
    Future<void> inspect() async {
      if (ready.isCompleted) return;
      try {
        final op = (await store.readSnapshot())['addAuto'];
        final evidence = op?['notices']?['evidence']?['body'];
        if (!ready.isCompleted &&
            op?['group'] == request['body']['group_id'] &&
            canonicalString(op?['evidenceRequest']) ==
                canonicalString(request) &&
            evidence != null &&
            canonicalString(evidence['body']['request']) ==
                canonicalString(request['body'])) {
          ready.complete(protocolMap(evidence));
        }
        // log-hygiene: ignore AddAutoTrace.failed reports late storage loss; the caller reports the propagated pre-completion error.
      } on Object catch (error, stack) {
        // The read caller owns reporting before completion. After completion,
        // the snapshot observer still reports any late storage failure.
        if (!ready.isCompleted) {
          ready.completeError(error, stack);
        } else {
          AddAutoTrace(
            AddAutoOperation.read,
            AddAutoSide.values.byName(side),
            phase: AddAutoPhase.recovery,
          ).failed(error);
        }
      }
    }

    final subscription = store.changes.listen((_) => unawaited(inspect()));
    // Attach both handlers before the first snapshot. The losing HTTP read
    // retains its normal lease/finally and must never become an unhandled error.
    unawaited(
      fetched.then(
        (value) {
          if (!ready.isCompleted) ready.complete(value);
        },
        // log-hygiene: ignore AddAutoTrace.failed reports late HTTP loss; the caller reports the propagated pre-completion error.
        onError: (Object error, StackTrace stack) {
          if (!ready.isCompleted) {
            ready.completeError(error, stack);
          } else {
            AddAutoTrace(
              AddAutoOperation.read,
              AddAutoSide.values.byName(side),
              phase: AddAutoPhase.recovery,
            ).failed(error);
          }
        },
      ),
    );
    unawaited(inspect());
    try {
      return await ready.future;
    } finally {
      await subscription.cancel();
    }
  }

  bool take(
    Map<String, dynamic> state,
    Map<String, dynamic> request,
    String side, {
    bool idle = false,
    int reserve = 0,
    Duration idleInterval = Duration.zero,
  }) {
    final endpoint = request['body']['device_id'] as String;
    final group = request['body']['group_id'];
    final budgets = protocolMap(
      state['r7EvidenceBudgets'] ?? <String, dynamic>{},
    );
    final local = state['addAuto'];
    final history = (state['r7OwnerHistory'] as Map? ?? {}).values.where(
      (row) => row['group'] == group,
    );
    final survivors = (state['r7Survivors'] as Map? ?? {}).values.where(
      (row) => row['start']['body']['group_id'] == group,
    );
    final budget = protocolMap(
      budgets[endpoint] ??
          <String, dynamic>{
            'statusReads':
                (local?['group'] == group
                    ? local['statusReads'] as int? ?? 0
                    : 0) +
                history.fold<int>(
                  0,
                  (sum, row) => sum + (row['statusReads'] as int? ?? 0),
                ) +
                survivors.fold<int>(
                  0,
                  (sum, row) => sum + (row['statusReads'] as int? ?? 0),
                ),
          },
    );
    final admitted = takeAddCodeStatusRead(
      budget,
      side,
      idle: idle,
      reserve: reserve,
      idleInterval: idleInterval,
    );
    budgets[endpoint] = budget;
    state['r7EvidenceBudgets'] = budgets;
    if (local?['group'] == group) {
      local['statusReads'] = budget['statusReads'];
    }
    for (final row in [...history, ...survivors]) {
      row['statusReads'] = budget['statusReads'];
    }
    return admitted;
  }

  Future<Map<String, dynamic>?> _read({
    required SecureProtocolStore store,
    required Map<String, dynamic> request,
    required String side,
    required Future<Map<String, dynamic>?> Function() fetch,
    required bool idle,
    required int reserve,
    required Duration idleInterval,
  }) async {
    final endpoint = request['body']['device_id'];
    Map<String, dynamic>? cached;
    final admitted = await store.transaction((s) async {
      final slot = s['r7EvidenceReads']?[endpoint];
      if (canonicalString(slot?['request']) != canonicalString(request)) {
        // Another group's unresolved endpoint job retains its relay slot.
        // The new group can publish but cannot submit a competing read yet.
        AddAutoTrace(
          AddAutoOperation.read,
          AddAutoSide.values.byName(side),
          phase: AddAutoPhase.pending,
        ).degrade(AddAutoFailure.workBusy);
        return false;
      }
      if (slot['evidence'] != null) {
        cached = protocolMap(slot['evidence']);
        return false;
      }
      _age(protocolMap(slot));
      if (slot['pollRemaining'] == 0) {
        // Stop before the earliest possible relay TTL, allowing the bounded
        // 12-second exchange to finish. Reusing an expired ID would admit a
        // new relay job just before renewal and conflict with the new ID.
        AddAutoTrace(
          AddAutoOperation.read,
          AddAutoSide.values.byName(side),
          phase: AddAutoPhase.pending,
        ).degrade(AddAutoFailure.idleTimeout);
        return false;
      }
      return take(
        s,
        request,
        side,
        idle: idle,
        reserve: reserve,
        idleInterval: idleInterval,
      );
    });
    if (!admitted) return cached;
    try {
      final evidence = await fetch();
      if (evidence != null) {
        await store.transaction((s) async {
          final slot = s['r7EvidenceReads']?[endpoint];
          if (canonicalString(slot?['request']) == canonicalString(request)) {
            slot['evidence'] = evidence;
          }
        });
      }
      return evidence;
    } finally {
      // Start the renewal wait after the first completed/uncertain exchange,
      // so slow admission cannot cause a second ID before relay job expiry.
      await store.transaction((s) async {
        final slot = s['r7EvidenceReads']?[endpoint];
        if (canonicalString(slot?['request']) == canonicalString(request) &&
            slot['dispatched'] != true) {
          _age(protocolMap(slot));
          slot['boot'] = boot;
          slot['sample'] = elapsed();
          slot['remaining'] = 61000;
          slot['dispatched'] = true;
        }
      });
    }
  }
}

final trustedAddAutoEvidenceReader = TrustedAddAutoEvidenceReader();

/// A single short burst retrieves queued work, then yields to the existing
/// five-second fallback. Every network retrieval still uses the saved budget.
const trustedAddAutoPendingReadDelays = [
  Duration(milliseconds: 250),
  Duration(milliseconds: 500),
  Duration(seconds: 1),
  Duration(seconds: 2),
  Duration(seconds: 5),
];
