// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:math';

import 'package:drift/native.dart' show SqliteException;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/common.dart' show SqlError;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/database/database.dart';
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../logging/failure_diagnostics.dart';
import '../logging/failure_diagnosis.dart';
import '../logging/log_event.dart' show LogOutcome;
import '../sync/sync_log.dart';
import 'entitlement_clock.dart';
import 'subscription_ownership_fence_log.dart';
import 'subscription_status.dart';
import 'subscription_sync_response.dart';

/// Service for syncing subscription status between RevenueCat, Supabase, and local cache.
/// Ensures subscription status is available offline and synchronized across devices.
class SubscriptionSyncService {
  final SupabaseClient _supabase;
  final AppDatabase _db;
  final Future<void> Function(SubscriptionStatus status)? _cacheWrite;
  final Future<void> Function(String userId)? _cacheDelete;
  final bool Function()? _accountDeletionPending;
  final Duration _cacheRetryDelay;
  final Duration _writeDrainTimeout;
  final MonotonicEntitlementClock _entitlementClock;

  /// Supabase table name for user subscriptions
  static const String _tableName = 'user_subscriptions';

  /// How long to consider cache valid (24 hours)
  static const Duration _cacheValidDuration = Duration(hours: 24);
  static const int _cacheMutationAttempts = 3;

  /// Stream controller for subscription status updates
  final _statusController = StreamController<SubscriptionStatus>.broadcast();

  /// Stream of subscription status changes (from sync or realtime)
  Stream<SubscriptionStatus> get statusStream => _statusController.stream;

  /// Realtime subscription for database changes
  RealtimeChannel? _realtimeChannel;
  Future<void>? _realtimeRemoval;
  int _realtimeSetupGeneration = 0;

  bool _legacyTrialDegradationActive = false;
  bool _acceptingWriteStatus = true;
  bool _disposed = false;
  bool _cacheRetired = false;
  Future<void>? _serverRefresh;
  int _refreshTriggerCount = 0;
  int _suppressedRefreshCount = 0;
  int _rateLimitStreak = 0;
  DateTime? _refreshNotBefore;
  final Random _refreshJitter = Random();
  int _activeWriteStatusCount = 0;
  Completer<void>? _writeStatusIdle;

  SubscriptionSyncService(
    this._supabase,
    this._db, {
    @visibleForTesting
    Future<void> Function(SubscriptionStatus status)? cacheWrite,
    @visibleForTesting Future<void> Function(String userId)? cacheDelete,
    @visibleForTesting
    Duration cacheRetryDelay = const Duration(milliseconds: 20),
    @visibleForTesting Duration writeDrainTimeout = InteractionBudgets.network,
    MonotonicEntitlementClock? entitlementClock,
    bool Function()? accountDeletionPending,
  }) : _accountDeletionPending = accountDeletionPending,
       _cacheWrite = cacheWrite,
       _cacheDelete = cacheDelete,
       _cacheRetryDelay = cacheRetryDelay,
       _writeDrainTimeout = writeDrainTimeout,
       _entitlementClock =
           entitlementClock ??
           MonotonicEntitlementClock(wallNow: DateTime.now) {
    // Partition shutdown can close the DB before this facade is disposed.
    _db.addBeforeCloseHook(() async {
      _cacheRetired = true;
    });
  }

  /// Device-wide latch, outside the encrypted account database, like the
  /// browser erase marker. Values contain only the departing account id.
  static const departurePendingPrefix = 'subscription_cache_erase_pending_v1.';
  static final _pendingDepartures = <String>{};
  static Future<void>? _admissionTail;

  static Future<T> _serializeAdmission<T>(Future<T> Function() action) async {
    final previous = _admissionTail;
    final released = Completer<void>.sync();
    _admissionTail = released.future;
    if (previous != null) await previous;
    try {
      return await action();
    } finally {
      // An idle queue must not retain a completed future owned by a retired
      // provider/test zone. Active callers still retain their predecessor.
      if (identical(_admissionTail, released.future)) _admissionTail = null;
      released.complete();
    }
  }

  /// Cold departures record intent without opening the database. Open owners
  /// erase under the partition close boundary after writers have drained.
  static Future<bool> retireDepartingCache(
    String userId, {
    AppDatabase? openDatabase,
  }) {
    _pendingDepartures.add(userId);
    final reports = _DepartureStepReports('departure_erase');
    return _boundedDeparture(() async {
      SharedPreferences? preferences;
      var markerSettled = false;
      final marker = reports.step(() async {
        try {
          preferences = await SharedPreferences.getInstance();
          await _persistDepartureMarker(preferences!, userId);
        } finally {
          markerSettled = true;
        }
        AppLogger.instance.event(
          LogEvents.subscriptionCacheMutationTrace,
          fields: {'phase': LogValue.token('departure_pending')},
        );
        return true;
      });
      // Accepted windows: an unopened database whose marker write fails, or
      // an open database whose SQL delete and marker write both fail.
      // Only the departing account may reuse its own row in either window,
      // until its next server refresh; never Guest or another account.
      if (openDatabase == null) {
        await marker;
        return false;
      }
      // Quiesce retires writers synchronously before this boundary. Start SQL
      // without waiting for admission or preferences; neither owns this erase.
      final erase = reports.step(() async {
        if (openDatabase.localDataIdentity.userId != userId) {
          throw const FailureDiagnostic(
            reason: 'departure_ownership_mismatch',
            errorCode: AppErrorCode.syncIdentityMismatch,
          );
        }
        await _deleteDepartingCache(openDatabase, userId);
        return true;
      });
      await marker;
      final markerUnresolved = !markerSettled;
      final erased = await erase;
      // A timeout cannot cancel the preference write. Retain the process latch
      // and any late durable marker for admission to reconcile by erasing again.
      // Known marker failures can still be retired by the independent SQL erase.
      if (markerUnresolved || !erased) return false;
      return reports.step(() => _clearDepartureMarker(preferences, userId));
    });
  }

  static Future<void> _persistDepartureMarker(
    SharedPreferences preferences,
    String userId,
  ) async {
    if (!await preferences.setString(
      '$departurePendingPrefix$userId',
      userId,
    )) {
      throw const FailureDiagnostic(
        reason: 'departure_marker_write',
        errorCode: AppErrorCode.subscriptionCacheMutationFailed,
      );
    }
  }

  static Future<bool> _erasePendingCache(
    AppDatabase database,
    SharedPreferences? preferences,
    String userId,
  ) async {
    await _deleteDepartingCache(database, userId);
    return _clearDepartureMarker(preferences, userId);
  }

  static Future<void> _deleteDepartingCache(
    AppDatabase database,
    String userId,
  ) async {
    await (database.delete(
      database.subscriptionCache,
    )..where((table) => table.userId.equals(userId))).go();
  }

  static Future<bool> _clearDepartureMarker(
    SharedPreferences? preferences,
    String userId,
  ) async {
    _pendingDepartures.remove(userId);
    if (preferences != null &&
        !await preferences.remove('$departurePendingPrefix$userId')) {
      throw const FailureDiagnostic(
        reason: 'departure_marker_clear',
        errorCode: AppErrorCode.subscriptionCacheMutationFailed,
      );
    }
    AppLogger.instance.event(
      LogEvents.subscriptionCacheMutationTrace,
      fields: {'phase': LogValue.token('departure_clear')},
    );
    return true;
  }

  // Steps own all mutation diagnostics, including work finishing after this
  // total deadline. Expiry here only bounds the caller's wait.
  static Future<bool> _boundedDeparture(Future<bool> Function() action) =>
      Future<bool>.sync(
        action,
      ).timeout(const Duration(seconds: 2), onTimeout: () => false);

  static Future<bool> _boundedDepartureStep(
    Future<bool> Function() action, {
    required _DepartureStepReports reports,
  }) async {
    try {
      return await bounded(
        Future<bool>.sync(action),
        within: const Duration(seconds: 2),
        onTimeout: LogEvents.subscriptionCacheMutationFailed,
        reportError: (error, elapsed) {
          final timedOut = error is TimeoutException;
          AppLogger.instance.event(
            LogEvents.subscriptionCacheMutationFailed,
            fields: {
              'phase': LogValue.token(reports.phase),
              ...FailureDiagnostic.subscription(
                error,
                cache: true,
                fallbackCode: AppErrorCode.subscriptionCacheMutationFailed,
              ).fields,
              'elapsedMs': LogValue.elapsed(elapsed),
              'timedOut': LogValue.flag(timedOut),
            },
          );
        },
      );
      // log-hygiene: ignore bounded reports failures and deadlines above.
    } catch (error) {
      return false;
    }
  }

  /// Shared admission for foreground and local-only headless cache readers.
  /// No auth session or subscription SDK is started by this recovery boundary.
  static Future<bool> admitPersistedCache(AppDatabase database) {
    final userId = database.localDataIdentity.userId;
    if (userId == null) return Future.value(true);
    final reports = _DepartureStepReports('departure_recovery');
    return _boundedDeparture(
      () => _serializeAdmission(() async {
        SharedPreferences? preferences;
        final observed = await reports.step(() async {
          preferences = await SharedPreferences.getInstance();
          // Headless engines have their own preferences cache. Observe a marker
          // written by the foreground engine before admitting this cache row.
          await preferences!.reload();
          return true;
        });
        if (!observed) {
          // Unknown marker state cannot authorize a cached grant. With SQL in
          // hand, erase conservatively even when preferences are unavailable.
          _pendingDepartures.add(userId);
          await reports.step(() => _erasePendingCache(database, null, userId));
          return false;
        }
        if (!_pendingDepartures.contains(userId) &&
            !preferences!.containsKey('$departurePendingPrefix$userId')) {
          return true;
        }
        _pendingDepartures.add(userId);
        // A previous persistence failure may have left only the process latch.
        // Try to persist it for restart safety even if the SQL retry also fails.
        await reports.step(() async {
          await _persistDepartureMarker(preferences!, userId);
          return true;
        });
        return reports.step(
          () => _erasePendingCache(database, preferences, userId),
        );
      }),
    );
  }

  void _requireActiveCache() {
    if (_disposed || _cacheRetired) {
      throw const FailureDiagnostic(
        reason: 'cache_retired',
        errorCode: AppErrorCode.subscriptionCacheRetired,
        outcome: LogOutcome.cancelled,
      );
    }
  }

  FailureDiagnostic _cacheDiagnostic(Object error, {bool mutation = false}) =>
      FailureDiagnostic.subscription(
        error,
        cache: true,
        retired: _disposed || _cacheRetired,
        fallbackCode: mutation
            ? AppErrorCode.subscriptionCacheMutationFailed
            : AppErrorCode.subscriptionCacheReadFailed,
      );

  String? get _partitionUserId => _db.localDataIdentity.userId;

  bool _ownsUser(String userId) =>
      _partitionUserId == userId && _supabase.auth.currentUser?.id == userId;

  bool _signedInOnGuest(String userId) =>
      _partitionUserId == null && _supabase.auth.currentUser?.id == userId;

  SubscriptionStatus _unknownStatus(String? userId) => SubscriptionStatus.free(
    userId: userId,
    verification: EntitlementVerification.unknown,
  );

  /// Sync subscription status from Supabase to local cache
  /// Returns the current status after sync
  Future<SubscriptionStatus> syncStatus() async {
    final stopwatch = Stopwatch()..start();
    final operationId = identityHashCode(stopwatch);
    AppLogger.instance.event(
      LogEvents.subscriptionSyncStarted,
      fields: {
        'phase': LogValue.token('status_read'),
        'operationId': LogValue.count(operationId),
      },
    );
    final userId = _supabase.auth.currentUser?.id;
    if (_disposed || _cacheRetired) {
      AppLogger.instance.event(
        LogEvents.subscriptionSyncCancelled,
        fields: {
          'phase': LogValue.token('status_read'),
          'reason': LogValue.token('cache_retired'),
          'errorCode': LogValue.errorCode(
            AppErrorCode.subscriptionCacheRetired,
          ),
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
      return _unknownStatus(userId);
    }

    if (userId == null) {
      // A temporarily unavailable session can still use the cache belonging
      // to this authenticated physical partition. Guest never inherits an
      // account entitlement.
      AppLogger.instance.event(
        LogEvents.subscriptionSyncOk,
        fields: {
          'operationId': LogValue.count(operationId),
          'reason': LogValue.token('signed_out_cache_only'),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          'phase': LogValue.token('active_partition_cache'),
          'authenticated': LogValue.flag(false),
        },
      );
      return _getCachedStatus(refreshStale: false);
    }
    if (!_ownsUser(userId)) {
      logSubscriptionOwnershipFence(
        signingIn: _signedInOnGuest(userId),
        blocked: LogEvents.subscriptionSyncBlocked,
        transition: LogEvents.subscriptionSyncOk, // INFO: ends sync.started.
        phase: 'status_read',
        mismatchCode: AppErrorCode.syncIdentityMismatch,
        fields: {
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
      return _unknownStatus(userId);
    }

    try {
      // Fetch from Supabase (timeout prevents indefinite hang when offline)
      Future<({Map<String, dynamic>? row, bool rejected})> read() async {
        try {
          final row = await _supabase
              .from(_tableName)
              .select()
              .eq('user_id', userId)
              .maybeSingle();
          return (row: row, rejected: false);
        } catch (error) {
          final diagnostic = FailureDiagnostic.subscription(
            error,
            signedOut:
                _supabase.auth.currentUser?.id != userId ||
                (_accountDeletionPending?.call() ?? false),
          );
          AppLogger.instance.event(
            diagnostic.outcome == LogOutcome.observed
                ? LogEvents.subscriptionSyncCancelled
                : diagnostic.subscriptionSyncEvent,
            fields: {
              'phase': LogValue.token('status_read'),
              'operationId': LogValue.count(operationId),
              ...diagnostic.fields,
              'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
            },
          );
          return (row: null, rejected: true);
        }
      }

      final result = await bounded(
        read(),
        within: const Duration(seconds: 5),
        onTimeout: LogEvents.subscriptionSyncTimedOut,
        fields: {
          'phase': LogValue.token('status_read'),
          'operationId': LogValue.count(operationId),
          'reason': LogValue.token('deadline_exceeded'),
          'errorCode': LogValue.errorCode(
            AppErrorCode.subscriptionReadOutcomeUnknown,
          ),
        },
      );

      if (result.rejected) return _getCachedStatus(refreshStale: false);
      final response = result.row;
      if (!_ownsUser(userId)) {
        AppLogger.instance.event(
          LogEvents.subscriptionSyncBlocked,
          fields: {
            'phase': LogValue.token('status_read'),
            'reason': LogValue.token('ownership_changed'),
            'errorCode': LogValue.errorCode(AppErrorCode.syncIdentityMismatch),
            'operationId': LogValue.count(operationId),
            'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          },
        );
        return _unknownStatus(userId);
      }

      if (response == null) {
        // A missing row is not an authoritative entitlement denial. It can be
        // caused by a transient replica/read gap or a server-side writer race,
        // so preserve only the trusted cache owned by this same account.
        AppLogger.instance.event(
          LogEvents.subscriptionSyncOk,
          fields: {
            'phase': LogValue.token('record_missing'),
            'operationId': LogValue.count(operationId),
            'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
            'cachePreserved': LogValue.flag(true),
          },
        );
        return _getCachedStatus(refreshStale: false);
      }

      // Map response to status
      final status = SubscriptionStatus.fromJson(response);
      if (status.userId != userId) {
        AppLogger.instance.event(
          LogEvents.subscriptionSyncDegraded,
          fields: {
            'phase': LogValue.token('response_owner'),
            'reason': LogValue.token('ownership_mismatch'),
            'errorCode': LogValue.errorCode(AppErrorCode.syncIdentityMismatch),
            'operationId': LogValue.count(operationId),
            'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          },
        );
        return _unknownStatus(userId);
      }
      _observeLegacyTrialDiagnostic(status);

      // Only server-authoritative trials/promos may seed offline grants before
      // P134 hardens paid writers. Generic server paid/free rows stay source
      // snapshots and cannot be laundered into a trusted cached entitlement.
      final cacheConsistent = await _cacheServerStatus(
        status,
        _entitlementClock.now(),
      );
      _requireActiveCache();
      if (!cacheConsistent) {
        AppLogger.instance.event(
          LogEvents.subscriptionSyncFailed,
          fields: {
            'phase': LogValue.token('cache_consistency'),
            ...const FailureDiagnostic(
              reason: 'cache_mutation_failed',
              errorCode: AppErrorCode.subscriptionCacheInconsistent,
            ).fields,
          },
        );
      }
      if (!_ownsUser(userId)) {
        return _unknownStatus(userId);
      }
      _publishStatus(status);

      AppLogger.instance.event(
        LogEvents.subscriptionSyncOk,
        fields: {
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          'phase': LogValue.token('status_applied'),
          'plan': LogValue.token(status.planId),
        },
      );
      return status;
      // log-hygiene: ignore bounded records the deadline with phase, code and operationId.
    } on TimeoutException {
      // The bounded deadline above already records the unknown outcome.
      return _getCachedStatus(refreshStale: false);
    } catch (e) {
      final diagnostic = FailureDiagnostic.subscription(
        e,
        signedOut:
            _supabase.auth.currentUser?.id != userId ||
            (_accountDeletionPending?.call() ?? false),
      );
      AppLogger.instance.event(
        diagnostic.outcome == LogOutcome.observed
            ? LogEvents.subscriptionSyncCancelled
            : diagnostic.subscriptionSyncEvent,
        fields: {
          'phase': LogValue.token('status_read'),
          'operationId': LogValue.count(operationId),
          ...diagnostic.fields,
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );

      // Fall back to local cache
      return _getCachedStatus(refreshStale: false);
    }
  }

  Future<bool> _cacheServerStatus(
    SubscriptionStatus status,
    DateTime now,
  ) async {
    if (status.verification == EntitlementVerification.serverBilling) {
      if (status.effectivelyProAt(now) || status.canUseSyncAt(now)) {
        return _updateLocalCache(status);
      } else if (status.canConfirmEntitlementDenialAt(now) &&
          status.userId != null) {
        return _deleteLocalCacheRow(status.userId!);
      }
      return true;
    }
    if (status.verification != EntitlementVerification.server) return true;
    final serverMayGrantOffline =
        status.isInTrialAt(now) ||
        status.hasValidPromoAccessAt(now) ||
        (status.promoAccessExpiresAt != null && status.canUseSyncAt(now));
    if (!serverMayGrantOffline) return true;
    final userId = status.userId;
    if (userId == null ||
        status.canonicalizedAt(now).planId != 'promo' ||
        status.promoAccessExpiresAt == null) {
      return _updateLocalCache(status);
    }
    // A promotion-only row is cached as promo with its own end. It must not
    // overwrite a trusted paid term that outlasts it, or the
    // next offline launch ends Pro at the promotion date. Write the same union
    // the reconciler shows instead.
    final SubscriptionStatus? cached;
    try {
      cached = await _readCachedStatusAt(userId, now);
    } catch (error) {
      final diagnostic = _cacheDiagnostic(error);
      AppLogger.instance.event(
        diagnostic.outcome == LogOutcome.cancelled
            ? LogEvents.subscriptionCacheMutationCancelled
            : LogEvents.subscriptionCacheMutationFailed,
        fields: {...diagnostic.fields, 'phase': LogValue.token('merge_read')},
        error: error,
        localErrorDetail: true,
      );
      // Without the current row the write could replace a longer paid term.
      return false;
    }
    final union =
        SubscriptionEntitlementReconciler.promoWithLongerCachedPaidTermAt(
          server: status,
          cachedPaid: cached,
          now: now,
        );
    if (union == null) return _updateLocalCache(status);
    AppLogger.instance.event(
      LogEvents.subscriptionCacheMutationTrace,
      fields: {'phase': LogValue.token('paid_term_kept')},
    );
    return _updateLocalCache(union);
  }

  /// The cache row of [userId] read at [now], or null when there is none.
  ///
  /// Ambiguous duplicate rows count as none: they cannot authorize a grant,
  /// and the next write replaces them.
  Future<SubscriptionStatus?> _readCachedStatusAt(
    String userId,
    DateTime now,
  ) async {
    _requireActiveCache();
    if (!_ownsUser(userId) || !await admitPersistedCache(_db)) return null;
    _requireActiveCache();
    final rows =
        await (_db.select(_db.subscriptionCache)
              ..where((table) => table.userId.equals(userId))
              ..limit(2))
            .get();
    if (rows.length != 1) return null;
    return SubscriptionStatus.fromCacheAt(rows.single, now);
  }

  @visibleForTesting
  Future<bool> cacheServerStatusForTesting(
    SubscriptionStatus status,
    DateTime now,
  ) {
    return _cacheServerStatus(status, now);
  }

  /// Update local cache with subscription status.
  Future<bool> _updateLocalCache(SubscriptionStatus status) async {
    if (status.deviceStoreOnly) {
      AppLogger.instance.event(
        LogEvents.subscriptionCacheMutationTrace,
        fields: {'phase': LogValue.token('device_store_only_skipped')},
      );
      return true;
    }
    final userId = status.userId;
    if (userId == null || !_ownsUser(userId)) {
      AppLogger.instance.event(
        LogEvents.subscriptionCacheMutationBlocked,
        fields: {
          'phase': LogValue.token('write'),
          'reason': LogValue.token('ownership_mismatch'),
        },
      );
      return false;
    }
    for (var attempt = 1; attempt <= _cacheMutationAttempts; attempt++) {
      try {
        _requireActiveCache();
        if (!await admitPersistedCache(_db)) return false;
        _requireActiveCache();
        final cacheWrite = _cacheWrite;
        if (cacheWrite != null) {
          await cacheWrite(status);
        } else {
          await _db.transaction(() async {
            await (_db.delete(
              _db.subscriptionCache,
            )..where((table) => table.userId.equals(userId))).go();
            await _db
                .into(_db.subscriptionCache)
                .insert(status.toCacheCompanion());
          });
        }
        AppLogger.instance.event(
          LogEvents.subscriptionCacheMutationTrace,
          fields: {'phase': LogValue.token('write')},
        );
        return true;
      } catch (error, stackTrace) {
        final cause = SyncLog.unwrapCause(error);
        final retryable =
            cause is SqliteException &&
            (cause.resultCode == SqlError.SQLITE_BUSY ||
                cause.resultCode == SqlError.SQLITE_LOCKED);
        if (!retryable || attempt == _cacheMutationAttempts) {
          final diagnostic = _cacheDiagnostic(cause, mutation: true);
          AppLogger.instance.event(
            diagnostic.outcome == LogOutcome.cancelled
                ? LogEvents.subscriptionCacheMutationCancelled
                : LogEvents.subscriptionCacheMutationFailed,
            fields: {
              ...diagnostic.fields,
              'phase': LogValue.token('write'),
              'attemptCount': LogValue.count(attempt),
              'retryable': LogValue.flag(retryable),
            },
            error: cause,
            stackTrace: stackTrace,
            localErrorDetail: true,
          );
          return false;
        }
        await Future<void>.delayed(_cacheRetryDelay);
      }
    }
    return false;
  }

  Future<bool> _deleteLocalCacheRow(String userId) async {
    if (!_ownsUser(userId)) {
      AppLogger.instance.event(
        LogEvents.subscriptionCacheMutationBlocked,
        fields: {
          'phase': LogValue.token('delete'),
          'reason': LogValue.token('ownership_mismatch'),
        },
      );
      return false;
    }
    for (var attempt = 1; attempt <= _cacheMutationAttempts; attempt++) {
      try {
        _requireActiveCache();
        final cacheDelete = _cacheDelete;
        if (cacheDelete != null) {
          await cacheDelete(userId);
        } else {
          await (_db.delete(
            _db.subscriptionCache,
          )..where((table) => table.userId.equals(userId))).go();
        }
        AppLogger.instance.event(
          LogEvents.subscriptionCacheMutationTrace,
          fields: {'phase': LogValue.token('delete')},
        );
        return true;
      } catch (error) {
        final diagnostic = _cacheDiagnostic(error, mutation: true);
        if (diagnostic.outcome == LogOutcome.cancelled ||
            attempt == _cacheMutationAttempts) {
          AppLogger.instance.event(
            diagnostic.outcome == LogOutcome.cancelled
                ? LogEvents.subscriptionCacheMutationCancelled
                : LogEvents.subscriptionCacheMutationFailed,
            fields: {
              ...diagnostic.fields,
              'phase': LogValue.token('delete'),
              'attemptCount': LogValue.count(attempt),
            },
            error: error,
            localErrorDetail: true,
          );
          return false;
        }
        await Future<void>.delayed(_cacheRetryDelay);
      }
    }
    return false;
  }

  /// Get cached subscription status for offline access
  Future<SubscriptionStatus> getCachedStatus() {
    return _getCachedStatus(refreshStale: true);
  }

  Future<SubscriptionStatus> _getCachedStatus({
    required bool refreshStale,
  }) async {
    final stopwatch = Stopwatch()..start();
    final operationId = identityHashCode(stopwatch);
    var failed = false;
    var found = false;
    var cacheStep = 'ownership';
    AppLogger.instance.event(
      LogEvents.subscriptionSyncStarted,
      fields: {
        'phase': LogValue.token('cache_read'),
        'operationId': LogValue.count(operationId),
      },
    );
    try {
      _requireActiveCache();
      final currentUserId = _supabase.auth.currentUser?.id;
      final partitionUserId = _partitionUserId;
      if (partitionUserId == null ||
          (currentUserId != null && currentUserId != partitionUserId)) {
        return _unknownStatus(currentUserId);
      }

      if (!await admitPersistedCache(_db)) {
        return _unknownStatus(partitionUserId);
      }
      _requireActiveCache();
      cacheStep = 'query';
      // Read at most two: ambiguous legacy rows cannot authorize a grant.
      final rows =
          await (_db.select(_db.subscriptionCache)
                ..where((table) => table.userId.equals(partitionUserId))
                ..limit(2))
              .get();
      if (rows.length > 1) {
        throw const FailureDiagnostic(
          reason: 'cache_duplicate_rows',
          errorCode: AppErrorCode.subscriptionCacheReadFailed,
        );
      }
      final cached = rows.singleOrNull;

      if (cached == null) {
        return _unknownStatus(currentUserId ?? partitionUserId);
      }

      found = true;
      // Check if cache is stale
      final cacheAge = DateTime.now().difference(cached.cachedAt);
      if (refreshStale && cacheAge > _cacheValidDuration) {
        AppLogger.instance.event(
          LogEvents.subscriptionCacheStaleTrace,
          fields: {'ageMs': LogValue.elapsed(cacheAge)},
        );
        // Trigger background refresh but return cached value
        unawaited(
          syncStatus().catchError((Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              FailureDiagnostic.subscription(error).subscriptionSyncEvent,
              fields: {
                'phase': LogValue.token('background_refresh'),
                ...FailureDiagnostic.subscription(error).fields,
              },
            );
            return _unknownStatus(currentUserId ?? partitionUserId);
          }),
        );
      }

      cacheStep = 'status_decode';
      return SubscriptionStatus.fromCache(cached);
    } catch (e) {
      failed = true;
      final diagnostic = _cacheDiagnostic(e);
      AppLogger.instance.event(
        diagnostic.subscriptionSyncEvent,
        fields: {
          'phase': LogValue.token('cache_read'),
          'cacheStep': LogValue.token(cacheStep),
          'disposed': LogValue.flag(_disposed),
          'operationId': LogValue.count(operationId),
          ...diagnostic.fields,
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
      return SubscriptionStatus.free(
        verification: EntitlementVerification.unknown,
      );
    } finally {
      if (!failed) {
        AppLogger.instance.event(
          LogEvents.subscriptionSyncOk,
          fields: {
            'phase': LogValue.token('cache_read'),
            'operationId': LogValue.count(operationId),
            'found': LogValue.flag(found),
            'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          },
        );
      }
    }
  }

  /// Ask the server to refresh subscription status from RevenueCat.
  ///
  /// The caller's [status] is intentionally not written to Supabase. It may
  /// come from a client SDK or desktop REST check, so the authoritative write
  /// happens in the `sync-subscription` Edge Function with server-side
  /// RevenueCat credentials.
  Future<void> writeStatus(SubscriptionStatus status) {
    if (!_acceptingWriteStatus) {
      AppLogger.instance.event(
        LogEvents.subscriptionSyncBlocked,
        fields: {
          'phase': LogValue.token('server_refresh'),
          'reason': LogValue.token('service_quiescing'),
        },
      );
      return Future<void>.value();
    }

    final inFlight = _serverRefresh;
    if (inFlight != null) {
      _refreshTriggerCount++;
      return inFlight;
    }
    final notBefore = _refreshNotBefore;
    if (notBefore != null && _entitlementClock.now().isBefore(notBefore)) {
      _suppressedRefreshCount++;
      return Future<void>.value();
    }

    _refreshTriggerCount = 1;
    _activeWriteStatusCount++;
    // Schedule after publishing the flight so even synchronous failures and
    // reentrant triggers belong to the same burst.
    return _serverRefresh = Future<void>.microtask(() => _writeStatus(status))
        .whenComplete(() {
          _serverRefresh = null;
          _completeWriteStatus();
        });
  }

  Future<void> _writeStatus(SubscriptionStatus status) async {
    final userId = _supabase.auth.currentUser?.id;
    if (userId == null) {
      AppLogger.instance.event(
        LogEvents.subscriptionServerRefreshTrace,
        fields: {'reason': LogValue.token('unauthenticated')},
      );
      return;
    }
    if (!_ownsUser(userId)) {
      logSubscriptionOwnershipFence(
        signingIn: _signedInOnGuest(userId),
        blocked: LogEvents.subscriptionSyncBlocked,
        transition: LogEvents.subscriptionServerRefreshTrace,
        phase: 'server_refresh',
      );
      return;
    }
    final watch = Stopwatch()..start();
    final operationId = identityHashCode(watch);
    AppLogger.instance.event(
      LogEvents.subscriptionServerRefreshStarted,
      fields: {
        'operationId': LogValue.count(operationId),
        'phase': LogValue.token('request'),
        'suppressedCount': LogValue.count(_suppressedRefreshCount),
      },
    );
    _suppressedRefreshCount = 0;
    var requestCompleted = false;
    try {
      final response = await bounded(
        Future<FunctionResponse>.sync(() async {
          final response = await _supabase.functions.invoke(
            'sync-subscription',
            method: HttpMethod.post,
          );
          if (response.status < 200 || response.status >= 300) {
            throw FunctionException(status: response.status);
          }
          return response;
        }),
        within: const Duration(seconds: 10),
        onTimeout: LogEvents.subscriptionServerRefreshTimedOut,
        onFailure: LogEvents.subscriptionServerRefreshFailed,
        onDegraded: LogEvents.subscriptionServerRefreshDegraded,
        failureCode: AppErrorCode.subscriptionServerRefreshFailed,
        reportError: (error, elapsed) {
          Duration? backoff;
          if (error is FunctionException && error.status == 429) {
            // FunctionsClient discards Retry-After headers. The server's entire
            // admission window is 60s; never retry sooner than that window.
            // Cap the exponent, retaining positive jitter even at the ceiling.
            _rateLimitStreak = min(_rateLimitStreak + 1, 4);
            backoff = Duration(
              seconds:
                  min(60 * (1 << (_rateLimitStreak - 1)), 240) +
                  _refreshJitter.nextInt(16),
            );
            _refreshNotBefore = _entitlementClock.now().add(backoff);
          }
          final lifecycle = FailureDiagnostic.lifecycle(
            error,
            signedOut:
                _supabase.auth.currentUser?.id != userId ||
                (_accountDeletionPending?.call() ?? false),
          );
          final diagnostic = failureReasonFields(
            error,
            fallbackCode: AppErrorCode.subscriptionServerRefreshFailed,
          );
          AppLogger.instance.event(
            lifecycle?.outcome == LogOutcome.observed
                ? LogEvents.subscriptionServerRefreshObserved
                : lifecycle?.outcome == LogOutcome.blocked
                ? LogEvents.subscriptionServerRefreshBlocked
                : failureIsTimedOut(error)
                ? LogEvents.subscriptionServerRefreshTimedOut
                : failureIsUnavailable(error)
                ? LogEvents.subscriptionServerRefreshDegraded
                : LogEvents.subscriptionServerRefreshFailed,
            fields: {
              ...?lifecycle?.fields,
              if (lifecycle == null) ...diagnostic,
              'phase': LogValue.token('request'),
              'operationId': LogValue.count(operationId),
              'elapsedMs': LogValue.elapsed(elapsed),
              'triggerCount': LogValue.count(_refreshTriggerCount),
              if (backoff != null) 'backoffMs': LogValue.elapsed(backoff),
            },
          );
        },
        fields: {
          'operationId': LogValue.count(operationId),
          'phase': LogValue.token('request'),
        },
      );
      final sinceResponse = Stopwatch()..start();
      requestCompleted = true;
      _rateLimitStreak = 0;
      _refreshNotBefore = null;
      if (_disposed || _cacheRetired) {
        AppLogger.instance.event(
          LogEvents.subscriptionServerRefreshCancelled,
          fields: {
            'reason': LogValue.token('cache_retired'),
            'errorCode': LogValue.errorCode(
              AppErrorCode.subscriptionCacheRetired,
            ),
            'operationId': LogValue.count(operationId),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
        return;
      }

      switch (SubscriptionSyncResponseParser.parse(
        response.data,
        expectedUserId: userId,
      )) {
        case SubscriptionSyncVerified(:final status, :final serverNow):
          if (!_ownsUser(userId)) return;
          if (serverNow != null) {
            _entitlementClock.observeServerNow(
              serverNow,
              sinceResponse.elapsed,
            );
          }
          _observeLegacyTrialDiagnostic(status);
          final cacheConsistent = await _cacheServerStatus(
            status,
            _entitlementClock.now(),
          );
          _requireActiveCache();
          if (!_ownsUser(userId)) return;
          AppLogger.instance.event(
            cacheConsistent
                ? LogEvents.subscriptionServerRefreshOk
                : LogEvents.subscriptionServerRefreshFailed,
            fields: {
              'operationId': LogValue.count(operationId),
              'elapsedMs': LogValue.elapsed(watch.elapsed),
              'phase': LogValue.token(
                cacheConsistent ? 'verified' : 'cache_consistency',
              ),
              if (!cacheConsistent) ...{
                'reason': LogValue.token('cache_inconsistent'),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.subscriptionCacheInconsistent,
                ),
                'errorRuntimeType': LogValue.errorType(null),
              },
              'isPro': LogValue.flag(status.isPro),
              'plan': LogValue.token(status.planId),
              'status': LogValue.name(status.status),
            },
          );
          _publishStatus(status);
        case SubscriptionSyncAcknowledgedWithoutPayload():
          final cacheStatus = status.copyWith(userId: userId);
          var cacheConsistent = true;
          if (cacheStatus.verification == EntitlementVerification.store ||
              cacheStatus.verification == EntitlementVerification.reconciled) {
            cacheConsistent = await _updateLocalCache(cacheStatus);
          }
          _requireActiveCache();
          AppLogger.instance.event(
            cacheConsistent
                ? LogEvents.subscriptionServerRefreshOk
                : LogEvents.subscriptionServerRefreshFailed,
            fields: {
              'operationId': LogValue.count(operationId),
              'elapsedMs': LogValue.elapsed(watch.elapsed),
              'phase': LogValue.token('acknowledged_without_payload'),
              if (!cacheConsistent) ...{
                'reason': LogValue.token('cache_inconsistent'),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.subscriptionCacheInconsistent,
                ),
                'errorRuntimeType': LogValue.errorType(null),
              },
            },
          );
        case SubscriptionSyncMalformed(:final shape, :final state):
          AppLogger.instance.event(
            LogEvents.subscriptionSyncResponseDegraded,
            fields: {
              'operationId': LogValue.count(operationId),
              'elapsedMs': LogValue.elapsed(watch.elapsed),
              'reason': LogValue.token('response_malformed'),
              'errorCode': LogValue.errorCode(
                AppErrorCode.subscriptionServerRefreshFailed,
              ),
              'shape': LogValue.name(shape),
              'state': LogValue.name(state),
            },
          );
      }
    } catch (e, stackTrace) {
      // The bounded request owns its terminal diagnostic, including late results.
      if (!requestCompleted) return;
      AppLogger.instance.event(
        e is FailureDiagnostic && e.outcome == LogOutcome.cancelled
            ? LogEvents.subscriptionServerRefreshCancelled
            : LogEvents.subscriptionServerRefreshFailed,
        fields: {
          ...failureReasonFields(
            e,
            fallbackCode: AppErrorCode.subscriptionServerRefreshFailed,
          ),
          'operationId': LogValue.count(operationId),
          'phase': LogValue.token('response'),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: false,
      );
    }
  }

  void _completeWriteStatus() {
    _activeWriteStatusCount--;
    if (_activeWriteStatusCount != 0) return;
    final idle = _writeStatusIdle;
    _writeStatusIdle = null;
    if (idle != null && !idle.isCompleted) idle.complete();
  }

  /// Retires cache admission and waits a bounded time for active refreshes.
  /// Late reads/realtime responses must not repopulate a departing cache while
  /// the partition erases it before database close.
  Future<void> quiesce() async {
    _acceptingWriteStatus = false;
    _cacheRetired = true;
    if (_activeWriteStatusCount == 0) return;

    final idle = _writeStatusIdle ??= Completer<void>();
    await boundedOr<void>(
      idle.future,
      fallback: null,
      within: _writeDrainTimeout,
      onFailure: LogEvents.subscriptionWriteDrainTimedOut,
      fields: {'activeCount': LogValue.count(_activeWriteStatusCount)},
    );
  }

  /// Subscribe to realtime subscription updates from Supabase
  Future<void> subscribeToRealtimeUpdates() async {
    final generation = ++_realtimeSetupGeneration;
    if (_disposed) {
      _isCurrentRealtimeSetup(generation, null);
      return;
    }
    final userId = _supabase.auth.currentUser?.id;

    if (userId == null) {
      AppLogger.instance.event(
        LogEvents.subscriptionRealtimeTrace,
        fields: {'reason': LogValue.token('unauthenticated')},
      );
      return;
    }
    if (!_ownsUser(userId)) {
      logSubscriptionOwnershipFence(
        signingIn: _signedInOnGuest(userId),
        blocked: LogEvents.subscriptionRealtimeBlocked,
        transition: LogEvents.subscriptionRealtimeTrace,
      );
      return;
    }

    try {
      // Keep removals single-flight, and fence the continuation before it can
      // acquire resources for a retired service or superseded account/setup.
      await _removeRealtimeChannel();
      if (!_isCurrentRealtimeSetup(generation, userId)) return;
      final channel = _supabase
          .channel('user_subscriptions:$userId')
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: _tableName,
            filter: PostgresChangeFilter(
              type: PostgresChangeFilterType.eq,
              column: 'user_id',
              value: userId,
            ),
            callback: (payload) {
              if (_isCurrentRealtimeSetup(generation, userId)) {
                _onRealtimeUpdate(payload);
              }
            },
          )
          .subscribe();
      if (!_isCurrentRealtimeSetup(generation, userId)) {
        await _supabase.removeChannel(channel);
        return;
      }
      _realtimeChannel = channel;

      AppLogger.instance.event(
        LogEvents.subscriptionRealtimeTrace,
        fields: {'phase': LogValue.token('subscribed')},
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.subscriptionRealtimeFailed,
        fields: {
          'phase': LogValue.token('subscribe'),
          ...failureReasonFields(
            e,
            fallbackCode: AppErrorCode.subscriptionReadFailed,
          ),
        },
      );
    }
  }

  bool _isCurrentRealtimeSetup(int generation, String? userId) {
    if (!_disposed &&
        generation == _realtimeSetupGeneration &&
        userId != null &&
        _ownsUser(userId)) {
      return true;
    }
    AppLogger.instance.event(
      LogEvents.subscriptionRealtimeBlocked,
      fields: {
        'reason': LogValue.token('setup_superseded'),
        'errorCode': LogValue.errorCode(AppErrorCode.subscriptionReadCancelled),
      },
    );
    return false;
  }

  /// Handle realtime update from Supabase
  void _onRealtimeUpdate(PostgresChangePayload payload) {
    unawaited(
      _handleRealtimeUpdate(payload).catchError((
        Object error,
        StackTrace stackTrace,
      ) {
        AppLogger.instance.event(
          LogEvents.subscriptionRealtimeFailed,
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
  }

  Future<void> _handleRealtimeUpdate(PostgresChangePayload payload) async {
    if (_disposed) return;
    try {
      AppLogger.instance.event(
        LogEvents.subscriptionRealtimeTrace,
        fields: {'phase': LogValue.token('received')},
      );

      if (payload.schema != 'public' || payload.table != _tableName) {
        AppLogger.instance.event(
          LogEvents.subscriptionRealtimeDegraded,
          fields: {'reason': LogValue.token('unexpected_relation')},
        );
        return;
      }

      if (payload.eventType == PostgresChangeEvent.delete) {
        final deletedUserId = payload.oldRecord['user_id'];
        if (deletedUserId is! String || !_ownsUser(deletedUserId)) {
          AppLogger.instance.event(
            LogEvents.subscriptionRealtimeDegraded,
            fields: {
              'phase': LogValue.token('delete'),
              'reason': LogValue.token('account_transition'),
            },
          );
          return;
        }
        final cacheConsistent = await _deleteLocalCacheRow(deletedUserId);
        if (!cacheConsistent) {
          AppLogger.instance.event(
            LogEvents.subscriptionRealtimeFailed,
            fields: {'phase': LogValue.token('delete_cache_consistency')},
          );
        }
        if (!_ownsUser(deletedUserId)) return;
        _publishStatus(
          SubscriptionStatus.free(
            userId: deletedUserId,
            verification: EntitlementVerification.serverBilling,
          ),
        );
        AppLogger.instance.event(
          LogEvents.subscriptionRealtimeOk,
          fields: {'phase': LogValue.token('delete_applied')},
        );
        return;
      }

      final newData = payload.newRecord;
      if (newData.isEmpty) {
        return;
      }

      final status = SubscriptionStatus.fromJson(newData);
      final userId = status.userId;
      if (userId == null || !_ownsUser(userId)) {
        AppLogger.instance.event(
          LogEvents.subscriptionRealtimeDegraded,
          fields: {
            'phase': LogValue.token('update'),
            'reason': LogValue.token('account_transition'),
          },
        );
        return;
      }
      _observeLegacyTrialDiagnostic(status);
      final cacheConsistent = await _cacheServerStatus(
        status,
        _entitlementClock.now(),
      );
      if (!cacheConsistent) {
        AppLogger.instance.event(
          LogEvents.subscriptionRealtimeFailed,
          fields: {'phase': LogValue.token('update_cache_consistency')},
        );
      }
      if (!_ownsUser(userId)) return;
      _publishStatus(status);
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.subscriptionRealtimeFailed,
        fields: {'phase': LogValue.token('process')},
        error: e,
        localErrorDetail: true,
      );
    }
  }

  @visibleForTesting
  Future<void> handleRealtimeUpdateForTesting(PostgresChangePayload payload) {
    return _handleRealtimeUpdate(payload);
  }

  void _observeLegacyTrialDiagnostic(SubscriptionStatus status) {
    if (!status.hasLegacyTrialDegradation) {
      _legacyTrialDegradationActive = false;
      return;
    }
    if (_legacyTrialDegradationActive) return;

    _legacyTrialDegradationActive = true;
    AppLogger.instance.event(
      LogEvents.subscriptionLegacyTrialDegraded,
      fields: {
        'rawPlan': LogValue.token('free'),
        'rawStatus': LogValue.token('none'),
      },
    );
  }

  /// Unsubscribe from realtime updates
  Future<void> unsubscribeFromRealtimeUpdates() async {
    _realtimeSetupGeneration++;
    await _removeRealtimeChannel();
  }

  Future<void> _removeRealtimeChannel() async {
    final pending = _realtimeRemoval;
    if (pending != null) return pending;
    final channel = _realtimeChannel;
    if (channel == null) return;
    _realtimeChannel = null;
    final removal = _supabase.removeChannel(channel).then<void>((_) {});
    _realtimeRemoval = removal;
    try {
      await removal;
    } on Object {
      // Keep ownership so the next explicit unsubscribe can retry cleanup.
      _realtimeChannel ??= channel;
      rethrow;
    } finally {
      if (identical(_realtimeRemoval, removal)) _realtimeRemoval = null;
    }
  }

  /// Clear local cache (e.g., on logout)
  Future<void> clearCache({String? userId}) async {
    final partitionUserId = _partitionUserId;
    if (userId != null && userId != partitionUserId) {
      AppLogger.instance.event(
        LogEvents.subscriptionCacheMutationBlocked,
        fields: {
          'phase': LogValue.token('clear'),
          'reason': LogValue.token('ownership_mismatch'),
        },
      );
      return;
    }
    try {
      _requireActiveCache();
      final deletion = _db.delete(_db.subscriptionCache);
      if (userId != null) {
        deletion.where((table) => table.userId.equals(userId));
      }
      await deletion.go();

      final currentUserId = _supabase.auth.currentUser?.id;
      if (userId == null || currentUserId == null || currentUserId == userId) {
        _publishStatus(_unknownStatus(currentUserId));
      }
      AppLogger.instance.event(
        LogEvents.subscriptionCacheMutationTrace,
        fields: {'phase': LogValue.token('clear')},
      );
    } catch (e) {
      final diagnostic = _cacheDiagnostic(e, mutation: true);
      AppLogger.instance.event(
        diagnostic.outcome == LogOutcome.cancelled
            ? LogEvents.subscriptionCacheMutationCancelled
            : LogEvents.subscriptionCacheMutationFailed,
        fields: {...diagnostic.fields, 'phase': LogValue.token('clear')},
        error: e,
        localErrorDetail: true,
      );
    }
  }

  void _publishStatus(SubscriptionStatus status) {
    if (_statusController.isClosed) {
      AppLogger.instance.event(
        LogEvents.subscriptionStatusDegraded,
        fields: {
          'phase': LogValue.token('emit'),
          'reason': LogValue.token('controller_closed'),
        },
      );
      return;
    }
    _statusController.add(status);
  }

  /// Dispose resources
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _realtimeSetupGeneration++;
    _acceptingWriteStatus = false;
    unawaited(
      unsubscribeFromRealtimeUpdates().catchError((
        Object error,
        StackTrace stackTrace,
      ) {
        AppLogger.instance.event(
          LogEvents.subscriptionRealtimeFailed,
          fields: {'phase': LogValue.token('dispose')},
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
    unawaited(_statusController.close());
  }
}

/// Per-call diagnostic ownership; never participates in cache admission state.
class _DepartureStepReports {
  _DepartureStepReports(this.phase);
  final String phase;

  Future<bool> step(Future<bool> Function() action) =>
      SubscriptionSyncService._boundedDepartureStep(action, reports: this);
}
