// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_event.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../errors/exceptions.dart';
import 'local_data_identity.dart';
import 'local_data_partition_state.dart';

/// Why an account's device keys and E2E records may be erased.
enum DepartedAccountErasureReason {
  explicitSignOut,
  signOutEverywhere,
  accountDeletion,
}

/// Authority to erase one departed account's device keys and E2E records.
///
/// A partition transition only quiesces and releases; it never erases. Only
/// the three explicit departures mint this value, each from its one owner:
/// `SyncAuthService.signOut`, `SyncAuthService.signOutAllDevices`, and the
/// account-deletion cutover hooks. An architecture test pins those callers.
/// Guest has no departure, so it can never be named.
final class DepartedAccountErasure {
  DepartedAccountErasure._(this.identity, this.reason) {
    if (!identity.isAuthenticated) {
      throw StateError('Only an authenticated account can depart');
    }
  }

  /// The person pressed Sign out on this device.
  factory DepartedAccountErasure.explicitSignOut(LocalDataIdentity identity) =>
      DepartedAccountErasure._(
        identity,
        DepartedAccountErasureReason.explicitSignOut,
      );

  /// The person pressed Sign out everywhere on this device.
  factory DepartedAccountErasure.signOutEverywhere(
    LocalDataIdentity identity,
  ) => DepartedAccountErasure._(
    identity,
    DepartedAccountErasureReason.signOutEverywhere,
  );

  /// The server confirmed the account's deletion.
  factory DepartedAccountErasure.accountDeletion(LocalDataIdentity identity) =>
      DepartedAccountErasure._(
        identity,
        DepartedAccountErasureReason.accountDeletion,
      );

  /// The departed account. Only its namespace is erased.
  final LocalDataIdentity identity;
  final DepartedAccountErasureReason reason;
}

/// Erases one departed account's device keys and E2E records.
typedef DepartedAccountEraser =
    Future<void> Function(DepartedAccountErasure erasure);

/// What the ledger reads from the local account partition: whether it is
/// ready, on which identity, and how many identity transitions finished.
typedef DepartedAccountPartitionView = ({
  bool isReady,
  LocalDataIdentity activeIdentity,
  LocalDataPartitionState state,
  Object notifier,
  int finishedIdentityTransitions,
});

/// Live access to the local account partition. [read] gives its view now;
/// [listen] is attached once and then delivers every later change.
final class DepartedAccountPartitionSource {
  const DepartedAccountPartitionSource({
    required this.read,
    required this.listen,
    required this.observe,
    required this.isCurrent,
  });

  final DepartedAccountPartitionView Function() read;
  final bool Function() isCurrent;
  final void Function(void Function(DepartedAccountPartitionView view)) listen;
  final void Function() Function(
    void Function(LocalDataPartitionState) change,
    void Function(Object) error,
  )
  observe;
}

final class _PendingErasure {
  _PendingErasure(this.erasure, this.recordedAt);

  final DepartedAccountErasure erasure;

  /// Finished identity transitions when the session went; null without a
  /// partition source.
  final int? recordedAt;
  Future<void>? running;

  /// The finished transition whose erase failed; a later one retries.
  int? failedAt;
  Object? failure;
  StackTrace? failureStackTrace;
}

/// Holds an explicit departure's erasure from the moment the departing
/// session is gone until the partition has left that account.
///
/// The one rule: once the account's session is gone, its erase is pending
/// until the partition is ready on another identity; then it runs. That is
/// the explicit switch, the identity follower's switch (to Guest or to a
/// newer session) or a later partition Retry, whichever finishes first. A
/// finished transition back into the account (it signed in again here)
/// drops the erase. A failed erase stays pending and runs again at the next
/// finished transition away from the account, or on the sign-out Retry.
///
/// It lives outside the rebuilt account graph, and it is memory only: a
/// restart before the erase keeps the departed account's keys until that
/// account signs in again on this device and signs out.
final class DepartedAccountErasureLedger {
  DepartedAccountErasureLedger({
    required DepartedAccountEraser erase,
    DepartedAccountPartitionSource? partition,
  }) : _erase = erase,
       _partition = partition;

  final DepartedAccountEraser _erase;
  final DepartedAccountPartitionSource? _partition;
  final Map<LocalDataIdentity, _PendingErasure> _pending = {};
  bool _listening = false;

  /// The erasures waiting for the partition to leave their account, or
  /// waiting for a retry after a failure. One per account.
  List<DepartedAccountErasure> get pending => [
    for (final entry in _pending.values) entry.erasure,
  ];

  DepartedAccountPartitionSource? get partitionSource => _partition;

  bool get hasPending => _pending.isNotEmpty;

  /// Records [erasure] once its account's session is gone, before the switch
  /// away from it. If the partition already left that account, it runs now.
  void record(DepartedAccountErasure erasure) {
    final source = _partition;
    final view = source?.read();
    _pending[erasure.identity] = _PendingErasure(
      erasure,
      view?.finishedIdentityTransitions,
    );
    if (source == null || view == null) return;
    if (!_listening) {
      _listening = true;
      source.listen(_observe);
    }
    _observe(view);
  }

  /// Waits for [identity]'s pending erasure where the caller can report it.
  ///
  /// If the partition has left [identity], this joins the running erase or
  /// starts it, and rethrows its failure. If the partition is still on
  /// [identity], the erase stays pending for the next finished transition and
  /// this returns. Without a partition source, [switchedAway] (the caller's
  /// own switch result) stands in for the partition. A failure at the current
  /// transition is rethrown, unless [retry] asks to run it again.
  Future<void> settle(
    LocalDataIdentity identity, {
    required bool switchedAway,
    bool retry = false,
  }) async {
    final entry = _pending[identity];
    if (entry == null) return;
    final source = _partition;
    int? epoch;
    if (source == null) {
      if (!switchedAway) return;
    } else {
      final view = source.read();
      _observe(view);
      if (!identical(_pending[identity], entry)) return;
      // Still on the account (or not ready): the next finished transition
      // away from it runs the erase.
      if (!view.isReady || view.activeIdentity == identity) return;
      epoch = view.finishedIdentityTransitions;
    }
    final running = entry.running;
    if (running != null) return running;
    final failure = entry.failure;
    if (!retry && failure != null && entry.failedAt == epoch) {
      Error.throwWithStackTrace(failure, entry.failureStackTrace!);
    }
    return _run(entry, epoch, trigger: retry ? 'retry' : 'sign_out');
  }

  /// [settle] for every pending account; the sign-out Retry with nobody
  /// signed in. Every account is attempted; the first failure is rethrown.
  Future<void> settleAll({required bool switchedAway}) async {
    Object? firstError;
    StackTrace? firstStackTrace;
    for (final identity in _pending.keys.toList()) {
      try {
        await settle(identity, switchedAway: switchedAway, retry: true);
      } catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    }
    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStackTrace!);
    }
  }

  void _observe(DepartedAccountPartitionView view) {
    for (final entry in _pending.values.toList()) {
      final identity = entry.erasure.identity;
      if (view.activeIdentity == identity) {
        final recordedAt = entry.recordedAt;
        if (view.isReady &&
            recordedAt != null &&
            view.finishedIdentityTransitions != recordedAt) {
          // A transition into the account finished after its session went:
          // it signed in again here, and its new keys are its own.
          _pending.remove(identity);
          AppLogger.instance.event(
            LogEvents.syncDepartedErasureCancelled,
            fields: {
              'departure': LogValue.name(entry.erasure.reason),
              'stage': LogValue.token('account_returned'),
              'pendingCount': LogValue.count(_pending.length),
            },
          );
        }
        continue;
      }
      if (!view.isReady || entry.running != null) continue;
      if (entry.failure != null &&
          entry.failedAt == view.finishedIdentityTransitions) {
        continue;
      }
      // The failure is logged in _run; Retry or the next transition reruns.
      _run(
        entry,
        view.finishedIdentityTransitions,
        trigger: 'partition_ready',
      ).ignore();
    }
  }

  Future<void> _run(
    _PendingErasure entry,
    int? epoch, {
    required String trigger,
  }) {
    final attempt = _attempt(entry, epoch, trigger);
    entry.running = attempt;
    attempt.whenComplete(() {
      if (identical(entry.running, attempt)) entry.running = null;
    }).ignore();
    return attempt;
  }

  Future<void> _attempt(
    _PendingErasure entry,
    int? epoch,
    String trigger,
  ) async {
    // Never inline: _run publishes this attempt as running before it starts.
    await Future<void>.value();
    final identity = entry.erasure.identity;
    final fields = {
      'departure': LogValue.name(entry.erasure.reason),
      'trigger': LogValue.token(trigger),
    };
    try {
      await _erase(entry.erasure);
    } catch (error, stackTrace) {
      entry
        ..failedAt = epoch
        ..failure = error
        ..failureStackTrace = stackTrace;
      AppLogger.instance.event(
        LogEvents.syncDepartedErasureFailed,
        fields: {
          ...fields,
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.syncAuthUnexpectedException,
          ),
        },
        error: error,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      rethrow;
    }
    if (identical(_pending[identity], entry)) _pending.remove(identity);
    AppLogger.instance.event(
      LogEvents.syncDepartedErasureOk,
      fields: {...fields, 'pendingCount': LogValue.count(_pending.length)},
    );
  }
}

final _syncDeletePermit = Object();
final _syncDeleteVeto = Object();

/// Adds a synchronous veto for one handle during this delete.
/// The veto supplies no departure authority and preserves any enclosing veto.
Future<void> withSyncStorageDeleteVeto(
  Object storage,
  void Function() check,
  Future<void> Function() delete,
) async {
  final outer = Zone.current[_syncDeleteVeto] as void Function(Object)?;
  var active = true;
  try {
    await runZoned(
      delete,
      zoneValues: {
        _syncDeleteVeto: (Object candidate) {
          outer?.call(candidate);
          if (active && identical(storage, candidate)) check();
        },
      },
    );
  } finally {
    active = false;
  }
}

final _syncWriteVeto = Object();

/// Rechecks a captured sync operation at every backend write attempt.
Future<T> withSyncStorageWriteVeto<T>(
  Object storage,
  void Function() check,
  Future<T> Function() write,
) {
  final outer = Zone.current[_syncWriteVeto] as void Function(Object)?;
  return runZoned(
    write,
    zoneValues: {
      _syncWriteVeto: (Object candidate) {
        outer?.call(candidate);
        if (identical(storage, candidate)) check();
      },
    },
  );
}

void checkSyncStorageWrite(Object storage) =>
    (Zone.current[_syncWriteVeto] as void Function(Object)?)?.call(storage);

/// Rechecks the admitted operation immediately before a protected delete.
bool checkSyncStorageDelete(Object storage) {
  final permit = Zone.current[_syncDeletePermit] as (Object, void Function())?;
  final departure = permit != null && identical(permit.$1, storage)
      ? permit
      : null;
  if (departure != null) departure.$2();
  (Zone.current[_syncDeleteVeto] as void Function(Object)?)?.call(storage);
  return departure != null;
}

/// Signals that a guarded delete reached the backend boundary without authority.
final class SyncStorageDeleteRefused implements Exception {
  const SyncStorageDeleteRefused();
}

/// In-memory observation of one explicit departure's metadata and key cleanup.
final class DepartedSyncCleanup {
  DepartedSyncCleanup(
    this._source,
    this._identity,
    this._matched,
    this._guard,
    this._scope,
  ) {
    final source = _source;
    if (source != null) {
      try {
        _unsubscribe = source.observe(_observe, _sourceFailed);
        _initial = _latest = _read();
        // log-hygiene: ignore The cleanup terminal reports the subscription failure
      } catch (error) {
        _sourceFailed(error);
      }
    }
    _reportEvent(LogEvents.syncEncryptionKeyStarted);
  }

  final DepartedAccountPartitionSource? _source;
  final LocalDataIdentity _identity;
  final String _scope;
  final bool _matched;
  final bool Function() _guard;
  final _clock = Stopwatch()..start();
  static final _activationKey = Object();
  static int _nextAttempt = 0;
  final int _attemptId = ++_nextAttempt;
  void Function()? _unsubscribe;
  DepartedAccountPartitionView? _initial, _latest, _receipt;
  bool _returned = false, _missing = false, _gap = false, _switched = false;
  bool _reported = false;
  Object? _observationError;
  Future<void> Function()? _resume;
  Zone? _resumeZone;

  void _sourceFailed(Object error) {
    _missing = true;
    _observationError ??= error;
    _abandon();
  }

  /// Keeps this cleanup after a failed switch away from the account until the
  /// next ready publication, then decides once with the checks a finished
  /// switch uses and runs [resume] in the caller's zone. Returns false and
  /// changes nothing when the departure can no longer be proven.
  bool defer(Future<void> Function() resume) {
    final initial = _initial, latest = _latest;
    if (_reported ||
        _resume != null ||
        _unsubscribe == null ||
        initial == null ||
        !initial.isReady ||
        latest == null ||
        !_matched ||
        _returned ||
        _missing ||
        _gap ||
        identical(latest.state, initial.state)) {
      return false;
    }
    _resume = resume;
    _resumeZone = Zone.current;
    if (latest.isReady) _decide();
    return true;
  }

  void _decide() {
    final resume = _resume, zone = _resumeZone;
    final latest = _latest, source = _source;
    if (resume == null || zone == null || latest == null || source == null) {
      return;
    }
    _resume = null;
    _resumeZone = null;
    zone.run(() {
      runZoned(
        () => confirm(latest.notifier, latest.state, source.isCurrent),
        zoneValues: {_activationKey: this},
      );
      _switched = _receipt != null;
      // erase or close reports the terminal. whenComplete, not then: erase
      // rethrows a refusal without a stage unreported, and close reports it.
      Future.microtask(resume).whenComplete(close).ignore();
    });
  }

  void _abandon() {
    if (_resume == null) return;
    _resume = null;
    _resumeZone = null;
    close();
  }

  DepartedAccountPartitionView? _read() {
    try {
      final source = _source;
      if (source == null) return null;
      if (source.isCurrent()) return source.read();
      _missing = true;
      return null;
      // log-hygiene: ignore The cleanup terminal reports the observation failure
    } catch (error) {
      _sourceFailed(error);
      return null;
    }
  }

  void _observe(LocalDataPartitionState published) {
    final initial = _initial;
    if (initial == null) return;
    if (published.isReady &&
        published.activeIdentity == _identity &&
        initial.isReady &&
        initial.activeIdentity == _identity &&
        !identical(published, _latest?.state)) {
      _returned = true;
    }
    final view = _read();
    if (view == null) {
      _abandon();
      return;
    }
    final guest = published.activeIdentity.isGuest;
    final expectedEpoch = initial.finishedIdentityTransitions + 1;
    _gap |=
        (published.isReady &&
            (guest
                ? view.finishedIdentityTransitions != expectedEpoch
                : published.activeIdentity != _identity)) ||
        !identical(view.state, published) ||
        !identical(view.notifier, initial.notifier) ||
        (_receipt != null && view != _receipt);
    _latest = view;
    if (published.isReady) _decide();
  }

  Future<bool> activate(Future<bool> Function() switchToGuest) async {
    return _switched = await runZoned(
      switchToGuest,
      zoneValues: {_activationKey: this},
    );
  }

  static void confirm(
    Object notifier,
    LocalDataPartitionState returned,
    bool Function() isCurrent,
  ) {
    final attempt = Zone.current[_activationKey] as DepartedSyncCleanup?;
    if (attempt == null || !isCurrent() || !attempt._guardIsCurrent()) return;
    final initial = attempt._initial;
    final live = attempt._read();
    if (initial != null &&
        initial.isReady &&
        initial.activeIdentity == attempt._identity &&
        live != null &&
        live == attempt._latest &&
        identical(live.notifier, initial.notifier) &&
        identical(live.notifier, notifier) &&
        identical(live.state, returned) &&
        returned.isReady &&
        returned.activeIdentity.isGuest &&
        live.finishedIdentityTransitions ==
            initial.finishedIdentityTransitions + 1) {
      attempt._receipt = live;
    }
  }

  bool _guardIsCurrent() {
    try {
      return _guard();
    } catch (error) {
      _observationError ??= error;
      return false;
    }
  }

  String? _refusal() {
    final guarded = _matched && _switched && _guardIsCurrent();
    final live = _read();
    if (_returned) return 'account_returned';
    if (_missing) return 'partition_source_missing';
    if (live?.state.isReady == false || _initial?.state.isReady == false) {
      return 'partition_not_ready';
    }
    if (!guarded ||
        _gap ||
        (_source != null && (_receipt == null || live != _receipt))) {
      return 'departure_unproven';
    }
    return null;
  }

  Future<void> erase(
    Object storage,
    Future<void> Function(Future<void> Function()) serialize,
    Future<void> Function() delete,
  ) async {
    String? refusal;
    void check() {
      refusal = _refusal();
      if (refusal != null) throw const SyncStorageDeleteRefused();
    }

    try {
      await serialize(
        () => runZoned(() async {
          check();
          await delete();
        }, zoneValues: {_syncDeletePermit: (storage, check)}),
      );
      check();
      _report(LogEvents.syncEncryptionKeyOk);
    } on SyncStorageDeleteRefused {
      if (refusal == null) rethrow;
      _report(LogEvents.syncEncryptionKeyDegraded, refusal);
    } catch (error) {
      _report(LogEvents.syncEncryptionKeyFailed, 'backend_failed', error);
      rethrow;
    }
  }

  void close() {
    try {
      if (!_reported) {
        _report(
          LogEvents.syncEncryptionKeyDegraded,
          _refusal() ?? 'departure_unproven',
        );
      }
    } finally {
      _unsubscribe?.call();
    }
  }

  void _report(LogEvent event, [String? stage, Object? error]) {
    _reported = true;
    _reportEvent(event, stage, error ?? _observationError);
  }

  void _reportEvent(LogEvent event, [String? stage, Object? error]) {
    AppLogger.instance.event(
      event,
      fields: {
        'step': LogValue.token('persisted_departure_clear'),
        'trigger': LogValue.token('sync_local_cleanup'),
        'scope': LogValue.token(_scope),
        'operationId': LogValue.count(_attemptId),
        'elapsedMs': LogValue.elapsed(_clock.elapsed),
        if (stage != null) 'stage': LogValue.token(stage),
        if (error != null)
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.secureStorageFailureUnclassified,
          ),
      },
    );
  }
}
