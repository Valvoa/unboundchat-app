// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:math' show min;

import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../../core/async/bounded.dart';
import '../../../core/utils/log_ref.dart';
import '../../logging/app_logger.dart';
import '../../logging/failure_diagnostics.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../attachment_sync_operation.dart';
import '../auth/ciphertext_migration_gate.dart' show CiphertextMigrationGate;
import '../bounded_postgrest.dart';
import '../sync_auth_service.dart';
import '../sync_encryption_service.dart';
import '../sync_health_monitor.dart';
import '../sync_identity_guard.dart';
import '../sync_log.dart';
import '../sync_queue_manager.dart';
import '../sync_service.dart'
    show SyncStatus, SyncState, SyncStatusReason, SyncReasonException;
import 'sync_state_machine.dart';

/// Realtime cross-device coordination.
///
/// Listens to the user's row in `user_sync_profiles` via Supabase Realtime.
/// When another device pushes a change, the server-side trigger increments
/// `sync_version` — that update fires our Postgres-changes subscription, and
/// we react in one of three ways:
///
///   1. `sync_version > _lastKnownSyncVersion`: another device has new data.
///      Invoke [onVersionIncrease] (an orchestrator callback that runs a
///      full pull-with-attachments cycle).
///   2. `is_deleted == true` or `encryption_salt == 'DELETED'`: re-check the
///      authoritative cloud-account state. A confirmed remote wipe clears
///      the local queue + syncIds + encryption key, hands off to
///      `SyncAuthService.handleCloudAccountWiped`, and emits `ACCOUNT_WIPED`
///      on the status stream.
///   3. `sync_version < _lastKnownSyncVersion` within 1 s of our own
///      [incrementVersion]: stale replica notification, ignore. Otherwise
///      log a warning and accept the lower version (still trust the server).
///
/// ### Reconnection
///
/// Supabase channels can drop on network changes, token expiry, or server
/// restarts. We auto-reconnect with exponential backoff: 5s, 10s, 20s, 40s,
/// max 60s, up to 10 attempts. Beyond that the circuit breaker trips and we
/// wait 5 minutes before retrying. The breaker also tears down the existing
/// channel so Supabase's internal WebSocket loop stops firing error
/// callbacks that would reset our backoff timer.
///
/// JWT expiry is handled separately: we refresh the token first via
/// `SyncAuthService.ensureValidToken`, then schedule a reconnect.
///
/// ### sync_version increment
///
/// [incrementVersion] is called by the orchestrator after a successful push
/// batch. It bumps `sync_version` on the server (via RPC, with manual
/// fallback). After confirmation, it advances the local baseline only if
/// no realtime notification moved it during the write. It records the
/// confirmation time for the cooldown window above.
///
/// See `docs/multi_device_coordination.md` for cross-device flow and
/// `docs/sync_protocol.md` for the end-to-end push/pull model.
class RealtimeSubscription {
  final SupabaseClient _supabase;
  final SyncAuthService _auth;
  final SyncEncryptionService _encryption;
  final SyncQueueManager _queueManager;
  final SyncHealthMonitor _healthMonitor;
  final SyncStateMachine _state;
  final SyncTimeouts _timeouts;
  final Uuid _uuid = const Uuid();
  late final SyncIdentityGuard _ownershipGuard;

  /// Invoked when a remote device increments `sync_version`. The orchestrator
  /// wires its own pull-with-attachments routine here.
  final Future<void> Function() onVersionIncrease;
  final Future<bool> Function(String trigger)? explicitlyDisabled;

  /// Realtime subscription for profile changes (sync_version, is_deleted)
  RealtimeChannel? _profileChannel;
  int _lastKnownSyncVersion = 0;
  bool _hasKnownSyncVersion = false;
  bool _isRealtimeSubscribed = false;

  /// Whether a notice came during a sync and still needs its pull. Ends with
  /// the version baseline: at sign-out, account change and sync going off.
  bool pullOwed = false;
  int _subscriptionGeneration = 0;
  Future<void>? _accountWipeOperation;
  Completer<void>? _accountWipeDatabaseIdle;

  /// Track when we last incremented sync_version locally
  /// Used to ignore stale realtime notifications within a cooldown window
  DateTime? _lastIncrementTime;

  /// Timer for auto-reconnecting realtime subscription after failures
  Timer? _realtimeReconnectTimer;

  /// Reconnect attempt counter for exponential backoff
  int _realtimeReconnectAttempts = 0;

  /// Maximum reconnect attempts before entering extended backoff (circuit breaker)
  static const int _maxRealtimeReconnectAttempts = 10;

  /// Extended backoff duration when circuit breaker trips (5 minutes)
  static const Duration _circuitBreakerBackoff = Duration(minutes: 5);

  /// Whether the circuit breaker is currently tripped
  bool _realtimeCircuitBreakerTripped = false;

  RealtimeSubscription({
    required SupabaseClient supabase,
    required SyncAuthService auth,
    required SyncEncryptionService encryption,
    required SyncQueueManager queueManager,
    required SyncHealthMonitor healthMonitor,
    required SyncStateMachine state,
    required this.onVersionIncrease,
    this.explicitlyDisabled,
    SyncIdentityGuard? ownershipGuard,
    SyncTimeouts timeouts = const SyncTimeouts(),
  }) : _supabase = supabase,
       _auth = auth,
       _encryption = encryption,
       _queueManager = queueManager,
       _healthMonitor = healthMonitor,
       _timeouts = timeouts,
       _state = state {
    _ownershipGuard =
        ownershipGuard ??
        SyncIdentityGuard.fromCurrentSession(
          currentSupabaseUserId: () => _supabase.auth.currentUser?.id,
        );
  }

  /// Subscribe to profile changes for real-time sync notifications
  /// When sync_version increases в†’ pull changes from other device
  /// When the profile is tombstoned в†’ verify account state before logout
  Future<bool> subscribe() async {
    final admissionGeneration = _subscriptionGeneration;
    final consent = explicitlyDisabled;
    if (consent != null && await consent('realtime_subscribe')) return false;
    if (admissionGeneration != _subscriptionGeneration) return false;
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    final userId = _auth.userId;
    if (userId == null) {
      AppLogger.instance.event(
        LogEvents.syncRealtimeSubscribeBlocked,
        fields: {'reason': LogValue.token('not_authenticated')},
      );
      return false;
    }
    if (_isRealtimeSubscribed) {
      AppLogger.instance.event(
        LogEvents.syncRealtimeSubscribeTrace,
        fields: {'reason': LogValue.token('already_subscribed')},
      );
      return true;
    }

    final operationId = _uuid.v4();
    var stage = 'account_state';
    var subscriptionGeneration = _subscriptionGeneration;
    try {
      final accountState = await _auth.getCloudAccountState();
      if (subscriptionGeneration != _subscriptionGeneration) return false;
      if (accountState != SyncCloudAccountState.current) {
        await _handleNonCurrentAccountState(accountState);
        AppLogger.instance.event(
          LogEvents.syncRealtimeSubscribeBlocked,
          fields: {
            'reason': LogValue.token('account_state'),
            'accountState': LogValue.name(accountState),
          },
        );
        return false;
      }

      if (_state.isWiping) return false;
      final previousSyncVersion = _lastKnownSyncVersion;
      final hadKnownSyncVersion = _hasKnownSyncVersion;

      // Invalidate any channel or subscribe attempt before asynchronous work.
      final nextGeneration = _subscriptionGeneration + 1;
      stage = 'unsubscribe';
      await _unsubscribe(clearVersionBaseline: false);
      if (nextGeneration != _subscriptionGeneration || _state.isWiping) {
        return false;
      }
      subscriptionGeneration = nextGeneration;

      // Get initial sync_version from server.
      stage = 'initial_profile';
      final profile = await boundedRemote(
        _supabase
            .from('user_sync_profiles')
            .select('sync_version, is_deleted, encryption_salt')
            .eq('id', userId)
            .maybeSingle(),
        event: LogEvents.syncPullTimedOut,
        within: _timeouts.read,
        fields: {
          'entityType': LogValue.token('realtime'),
          'operation': LogValue.token('initial_profile'),
          'budget': LogValue.elapsed(_timeouts.read),
        },
      );
      if (subscriptionGeneration != _subscriptionGeneration ||
          _state.isWiping) {
        return false;
      }

      var missedVersionIncrease = false;
      stage = 'reconcile_profile';
      if (profile != null) {
        final serverSyncVersion = (profile['sync_version'] as int?) ?? 0;
        missedVersionIncrease =
            hadKnownSyncVersion && serverSyncVersion > previousSyncVersion;
        _lastKnownSyncVersion = serverSyncVersion;
        _hasKnownSyncVersion = true;
        final isDeleted = profile['is_deleted'] == true;
        final salt = profile['encryption_salt'] as String?;
        final isSaltDeleted = salt == 'DELETED';

        AppLogger.instance.event(
          LogEvents.syncRealtimeSubscribeTrace,
          fields: {
            'phase': LogValue.token('initial_state'),
            'version': LogValue.number(_lastKnownSyncVersion),
            'deleted': LogValue.flag(isDeleted),
            'saltValid': LogValue.flag(salt != null && !isSaltDeleted),
          },
        );

        // This read is authoritative. Old-channel callbacks are rejected by
        // subscription generation, so a tombstone here is never a local echo.
        if (isDeleted || isSaltDeleted) {
          AppLogger.instance.event(
            LogEvents.syncRealtimeSubscribeBlocked,
            fields: {'reason': LogValue.token('profile_wiped')},
          );
          final authoritativeState = await _auth.getCloudAccountState();
          if (subscriptionGeneration != _subscriptionGeneration ||
              _state.isWiping) {
            return false;
          }
          await _handleNonCurrentAccountState(authoritativeState);
          return false;
        }
      } else {
        AppLogger.instance.event(
          LogEvents.syncRealtimeSubscribeBlocked,
          fields: {'reason': LogValue.token('profile_missing')},
        );
        final authoritativeState = await _auth.getCloudAccountState();
        if (subscriptionGeneration != _subscriptionGeneration ||
            _state.isWiping) {
          return false;
        }
        await _handleNonCurrentAccountState(authoritativeState);
        return false;
      }

      if (subscriptionGeneration != _subscriptionGeneration) return false;
      if (consent != null && await consent('realtime_subscribe')) return false;
      if (subscriptionGeneration != _subscriptionGeneration) return false;
      // Subscribe to changes on user_sync_profiles for this user
      stage = 'channel_setup';
      _profileChannel = _supabase
          .channel('profile_changes_${_ownershipGuard.identity.namespace}')
          .onPostgresChanges(
            event: PostgresChangeEvent.update,
            schema: 'public',
            table: 'user_sync_profiles',
            filter: PostgresChangeFilter(
              type: PostgresChangeFilterType.eq,
              column: 'id',
              value: userId,
            ),
            callback: (payload) => runDetachedAction(
              event: LogEvents.syncRealtimeUpdateFailed,
              action: () => _onProfileChanged(payload, subscriptionGeneration),
            ),
          )
          .subscribe((status, [error]) {
            if (subscriptionGeneration != _subscriptionGeneration) return;
            AppLogger.instance.event(
              LogEvents.syncRealtimeChannelTrace,
              fields: {'status': LogValue.name(status)},
            );
            if (status == RealtimeSubscribeStatus.subscribed) {
              _isRealtimeSubscribed = true;
              _resetRealtimeReconnectState();
              AppLogger.instance.event(
                LogEvents.syncRealtimeSubscribeObserved,
                fields: {
                  'phase': LogValue.token('subscribed'),
                  'version': LogValue.number(_lastKnownSyncVersion),
                },
              );
              return;
            }
            if (error != null) {
              // Channel errors here are transient and always handled below
              // (JWT refresh or scheduled reconnect), so this is a WARNING, not
              // an ERROR. Offline/DNS cases drop to INFO to avoid log spam.
              if (SyncLog.isNetworkError(error)) {
                AppLogger.instance.event(
                  LogEvents.syncRealtimeChannelDegraded,
                  fields: {'reason': LogValue.token('offline')},
                  error: error,
                  localErrorDetail: true,
                );
              } else {
                AppLogger.instance.event(
                  LogEvents.syncRealtimeChannelDegraded,
                  fields: {'reason': LogValue.token('channel_error')},
                  error: error,
                  localErrorDetail: true,
                );
              }

              // Detect JWT expiry or token revocation
              final errorStr = error.toString();
              if (errorStr.contains('refresh_token_not_found') ||
                  errorStr.contains('Refresh Token Not Found')) {
                AppLogger.instance.event(
                  LogEvents.syncRealtimeAuthRefreshDegraded,
                  fields: {'reason': LogValue.token('token_revoked')},
                );
                _isRealtimeSubscribed = false;
                // Don't reconnect вЂ” token is permanently invalid.
                // ensureValidToken will handle sign-out on next sync.
                return;
              }
              if (errorStr.contains('InvalidJWTToken') ||
                  errorStr.contains('expired')) {
                AppLogger.instance.event(
                  LogEvents.syncRealtimeAuthRefreshDegraded,
                  fields: {'reason': LogValue.token('jwt_expired')},
                );
                _auth
                    .ensureValidToken()
                    .then((refreshed) {
                      if (subscriptionGeneration != _subscriptionGeneration) {
                        return;
                      }
                      if (refreshed) {
                        AppLogger.instance.event(
                          LogEvents.syncRealtimeAuthRefreshObserved,
                          fields: {'reason': LogValue.token('refreshed')},
                        );
                      }
                      _isRealtimeSubscribed = false;
                      if (_realtimeCircuitBreakerTripped) return;
                      _scheduleRealtimeReconnect();
                    })
                    .catchError((e) {
                      AppLogger.instance.event(
                        e is TimeoutException
                            ? LogEvents.syncRealtimeObservationTimedOut
                            : LogEvents.syncRealtimeObservationDegraded,
                        fields: asyncFailureFields(
                          e,
                          source: 'realtime_subscription',
                          operation: 'subscribe',
                          category: 'sync',
                        ),
                      );

                      if (subscriptionGeneration != _subscriptionGeneration) {
                        return;
                      }
                      AppLogger.instance.event(
                        LogEvents.syncRealtimeAuthRefreshFailed,
                        error: SyncLog.unwrapCause(e),
                        localErrorDetail: true,
                      );
                      _isRealtimeSubscribed = false;
                      if (_realtimeCircuitBreakerTripped) return;
                      _scheduleRealtimeReconnect();
                    });
                return;
              }
            }

            // Handle subscription failures - auto-reconnect after timeout/close
            if (status == RealtimeSubscribeStatus.timedOut ||
                status == RealtimeSubscribeStatus.closed ||
                status == RealtimeSubscribeStatus.channelError) {
              _isRealtimeSubscribed = false;
              // Don't schedule reconnection if circuit breaker is active вЂ”
              // Supabase fires error callbacks every ~10s which would reset
              // the 5-minute backoff timer each time
              if (_realtimeCircuitBreakerTripped) {
                AppLogger.instance.event(
                  LogEvents.syncRealtimeSubscribeTrace,
                  fields: {'reason': LogValue.token('circuit_breaker')},
                );
                return;
              }
              AppLogger.instance.event(
                status == RealtimeSubscribeStatus.timedOut
                    ? LogEvents.syncRealtimeSubscribeTimedOut
                    : LogEvents.syncRealtimeSubscribeDegraded,
                fields: {
                  'status': LogValue.name(status),
                  'retryDelay': LogValue.elapsed(const Duration(seconds: 5)),
                },
              );
              _scheduleRealtimeReconnect();
            }
          });

      if (missedVersionIncrease) {
        AppLogger.instance.event(
          LogEvents.syncRealtimeSubscribeObserved,
          fields: {
            'phase': LogValue.token('missed_version'),
            'previousVersion': LogValue.number(previousSyncVersion),
            'nextVersion': LogValue.number(_lastKnownSyncVersion),
          },
        );
        runDetachedAction(
          event: LogEvents.syncRealtimeUpdateFailed,
          action: onVersionIncrease,
        );
      }
      return true;
    } catch (e, stackTrace) {
      final diagnostic = FailureDiagnostic.cloudAccount(e);
      final fields = {
        ...diagnostic.fields,
        'stage': LogValue.token(stage),
        'operationId': LogValue.ref(LogRef.opaque(operationId)),
      };
      if (e is BoundedRemoteTimeout) {
        AppLogger.instance.event(
          LogEvents.syncRealtimeSubscribeTimedOut,
          fields: fields,
          error: e,
        );
      } else if (SyncLog.isNetworkError(e)) {
        // Offline / DNS failure — expected; the reconnect loop retries and
        // logs its attempts separately. Keep this quiet and stack-free.
        AppLogger.instance.event(
          LogEvents.syncRealtimeSubscribeDegraded,
          fields: {...fields, 'reason': LogValue.token('offline')},
          error: e,
        );
      } else if (identical(
        diagnostic,
        CiphertextMigrationGate.bootstrapRetryBackoff,
      )) {
        // The account check skipped the bootstrap inside its retry window and
        // already logged it as blocked: the reconnect loop waits.
        AppLogger.instance.event(
          LogEvents.syncRealtimeSubscribeBlocked,
          fields: fields,
        );
      } else {
        AppLogger.instance.event(
          LogEvents.syncRealtimeSubscribeFailed,
          fields: fields,
          error: e,
          stackTrace: stackTrace,
        );
      }
      if (subscriptionGeneration != _subscriptionGeneration ||
          _state.isWiping) {
        return false;
      }
      _isRealtimeSubscribed = false;
      if (!_realtimeCircuitBreakerTripped) {
        _scheduleRealtimeReconnect();
      }
      return false;
    }
  }

  /// Handle realtime profile change notification
  Future<void> _onProfileChanged(
    PostgresChangePayload payload,
    int subscriptionGeneration,
  ) async {
    final consent = explicitlyDisabled;
    if (consent != null && await consent('realtime_update')) return;
    if (!_ownershipGuard.permitsSync) {
      AppLogger.instance.event(
        LogEvents.syncRealtimeUpdateBlocked,
        fields: {'reason': LogValue.token('ownership_changed')},
      );
      return;
    }
    if (subscriptionGeneration != _subscriptionGeneration) {
      AppLogger.instance.event(
        LogEvents.syncRealtimeUpdateTrace,
        fields: {'reason': LogValue.token('stale_subscription')},
      );
      return;
    }
    final accountState = await _readProfileAccountState();
    if (accountState == null ||
        subscriptionGeneration != _subscriptionGeneration ||
        _state.isWiping ||
        !_ownershipGuard.permitsSync) {
      return;
    }
    if (accountState != SyncCloudAccountState.current) {
      await _handleNonCurrentAccountState(accountState);
      return;
    }
    final newData = payload.newRecord;
    final isDeleted = newData['is_deleted'] == true;
    final newVersion = (newData['sync_version'] as int?) ?? 0;
    final salt = newData['encryption_salt'] as String?;
    final isSaltDeleted = salt == 'DELETED';

    AppLogger.instance.event(
      LogEvents.syncRealtimeUpdateTrace,
      fields: {
        'reason': LogValue.token('received'),
        'previousVersion': LogValue.number(_lastKnownSyncVersion),
        'nextVersion': LogValue.number(newVersion),
        'deleted': LogValue.flag(isDeleted),
        'saltDeleted': LogValue.flag(isSaltDeleted),
      },
    );

    if (isDeleted || isSaltDeleted) {
      final authoritativeState = await _readProfileAccountState();
      if (authoritativeState != null &&
          subscriptionGeneration == _subscriptionGeneration &&
          !_state.isWiping) {
        await _handleNonCurrentAccountState(authoritativeState);
      }
      return;
    }

    // Check for version inconsistency (version going backwards)
    // This can indicate Supabase replication lag or sync state corruption
    if (newVersion < _lastKnownSyncVersion && _lastKnownSyncVersion > 0) {
      // Ignore stale realtime notifications within 1 second of our own increment
      // These are likely out-of-order deliveries due to Supabase replica lag
      if (_lastIncrementTime != null &&
          DateTime.now().difference(_lastIncrementTime!) <
              const Duration(seconds: 1)) {
        AppLogger.instance.event(
          LogEvents.syncRealtimeUpdateTrace,
          fields: {
            'reason': LogValue.token('cooldown'),
            'previousVersion': LogValue.number(_lastKnownSyncVersion),
            'nextVersion': LogValue.number(newVersion),
          },
        );
        return; // Don't update local version, don't trigger warning
      }

      AppLogger.instance.event(
        LogEvents.syncRealtimeUpdateDegraded,
        fields: {
          'reason': LogValue.token('version_regression'),
          'previousVersion': LogValue.number(_lastKnownSyncVersion),
          'nextVersion': LogValue.number(newVersion),
        },
      );
      // Still update to the lower version to stay in sync with server
      // The next push will increment it again
      _lastKnownSyncVersion = newVersion;
      return;
    }

    // New changes pushed from another device
    if (newVersion > _lastKnownSyncVersion) {
      _lastKnownSyncVersion = newVersion;
      runDetachedAction(
        event: LogEvents.syncRealtimeUpdateFailed,
        action: onVersionIncrease,
      );
    }
  }

  Future<SyncCloudAccountState?> _readProfileAccountState() async {
    try {
      return await _auth.getCloudAccountState();
    } on BoundedRemoteTimeout catch (error) {
      AppLogger.instance.event(LogEvents.syncPullTimedOut, error: error);
      return null;
    } on SyncReasonException catch (error) {
      AppLogger.instance.event(
        LogEvents.syncRealtimeUpdateDegraded,
        fields: {'reason': LogValue.token('cloud_state_unknown')},
        error: error,
      );
      return null;
    }
  }

  Future<void> _handleNonCurrentAccountState(
    SyncCloudAccountState accountState,
  ) async {
    switch (accountState) {
      case SyncCloudAccountState.current:
        return;
      case SyncCloudAccountState.accountWiped:
        await _handleOrJoinAccountWipe();
        return;
      case SyncCloudAccountState.reauthenticationRequired:
        await unsubscribe();
        _state.setStatus(
          SyncStatus(
            state: SyncState.error,
            reason: SyncStatusReason.reauthenticationRequired,
            errorMessage: SyncStatusReason.reauthenticationRequired.code,
          ),
        );
        return;
      case SyncCloudAccountState.ownedResetPending:
      case SyncCloudAccountState.setupRequired:
      case SyncCloudAccountState.unauthenticated:
        await unsubscribe();
        return;
    }
  }

  Future<void> _handleOrJoinAccountWipe() {
    final active = _accountWipeOperation;
    if (active != null) return active;

    final databaseIdle = Completer<void>();
    _accountWipeDatabaseIdle = databaseIdle;
    final operation = _handleAccountWipedFromRealtime(databaseIdle);
    _accountWipeOperation = operation;
    unawaited(
      _observeAccountWipe(operation).catchError((
        Object error,
        StackTrace stackTrace,
      ) {
        AppLogger.instance.event(
          LogEvents.syncRealtimeAccountWipeFailed,
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
    return operation;
  }

  Future<void> _observeAccountWipe(Future<void> operation) async {
    try {
      await operation;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncRealtimeAccountWipeFailed,
        error: error.runtimeType,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      _state.setStatus(
        SyncStatus(
          state: SyncState.error,
          reason: SyncStatusReason.accountWipeHandlingFailed,
          errorMessage: SyncStatusReason.accountWipeHandlingFailed.code,
        ),
      );
    } finally {
      if (identical(_accountWipeOperation, operation)) {
        _accountWipeOperation = null;
      }
    }
  }

  /// Wait until a profile callback has stopped touching the active database.
  /// The remainder may itself await a partition switch, so waiting for the
  /// whole callback here would make that switch wait on itself.
  Future<void> waitUntilIdle() async {
    final databaseIdle = _accountWipeDatabaseIdle;
    if (databaseIdle != null) await databaseIdle.future;
  }

  /// Handle account wipe detected via realtime subscription
  Future<void> _handleAccountWipedFromRealtime(
    Completer<void> databaseIdle,
  ) async {
    AppLogger.instance.event(
      LogEvents.syncRealtimeAccountWipeDegraded,
      fields: {'source': LogValue.token('realtime')},
    );

    try {
      await _auth.prepareForAuthDeparture();

      // Unsubscribe first to avoid further notifications.
      await unsubscribe();

      // Finish all old-database work before invoking the auth transition.
      await _queueManager.clearQueue();
      await _queueManager.clearAllSyncIds();
      await _queueManager.clearSyncState();
    } finally {
      if (!databaseIdle.isCompleted) databaseIdle.complete();
      if (identical(_accountWipeDatabaseIdle, databaseIdle)) {
        _accountWipeDatabaseIdle = null;
      }
    }
    await _auth.handleCloudAccountWiped();

    // Update status to notify UI
    _state.setStatus(
      SyncStatus(
        state: SyncState.error,
        reason: SyncStatusReason.accountWiped,
        errorMessage: SyncStatusReason.accountWiped.code,
      ),
    );
  }

  /// Unsubscribe from realtime updates (call on logout)
  Future<void> unsubscribe() => _unsubscribe(clearVersionBaseline: true);

  Future<void> _unsubscribe({required bool clearVersionBaseline}) async {
    // Invalidate callbacks immediately, before channel teardown completes.
    _subscriptionGeneration++;
    if (clearVersionBaseline) pullOwed = false;
    // Cancel any pending reconnection attempt
    _realtimeReconnectTimer?.cancel();
    _realtimeReconnectTimer = null;

    if (_profileChannel != null) {
      try {
        await _profileChannel!.unsubscribe();
        AppLogger.instance.event(LogEvents.syncRealtimeUnsubscribeOk);
      } catch (e) {
        AppLogger.instance.event(
          LogEvents.syncRealtimeUnsubscribeDegraded,
          error: e,
          localErrorDetail: true,
        );
      }
      _profileChannel = null;
    }
    _isRealtimeSubscribed = false;
    if (clearVersionBaseline) {
      _lastKnownSyncVersion = 0;
      _hasKnownSyncVersion = false;
    }
  }

  /// Schedule a realtime reconnection attempt after subscription failure
  /// Called when subscription times out or is unexpectedly closed
  /// Uses exponential backoff: 5s, 10s, 20s, 40s, max 60s
  /// Circuit breaker: After 10 attempts, backs off for 5 minutes
  void _scheduleRealtimeReconnect() {
    if (_state.isWiping) return;
    // Cancel any existing timer
    _realtimeReconnectTimer?.cancel();

    _realtimeReconnectAttempts++;

    // Circuit breaker: After max attempts, enter extended backoff
    if (_realtimeReconnectAttempts > _maxRealtimeReconnectAttempts) {
      if (!_realtimeCircuitBreakerTripped) {
        _realtimeCircuitBreakerTripped = true;
        AppLogger.instance.event(
          LogEvents.syncRealtimeReconnectDegraded,
          fields: {
            'reason': LogValue.token('circuit_breaker'),
            'attempt': LogValue.count(_realtimeReconnectAttempts),
            'retryDelay': LogValue.elapsed(_circuitBreakerBackoff),
          },
        );

        // Notify health monitor of circuit breaker trip
        _healthMonitor.recordCircuitBreakerTripped(_circuitBreakerBackoff);

        // Tear down the existing channel to stop Supabase's internal
        // WebSocket retry loop from firing error callbacks during backoff.
        // Don't call unsubscribe() as it cancels the timer.
        if (_profileChannel != null) {
          unawaited(
            _profileChannel!.unsubscribe().catchError((error) {
              AppLogger.instance.event(
                error is TimeoutException
                    ? LogEvents.syncRealtimeObservationTimedOut
                    : LogEvents.syncRealtimeObservationDegraded,
                fields: asyncFailureFields(
                  error,
                  source: 'realtime_subscription',
                  operation: 'schedule_realtime_reconnect',
                  category: 'sync',
                ),
              );
              return 'ok';
            }),
          );
          _profileChannel = null;
        }
      }

      // Schedule extended backoff retry
      _realtimeReconnectTimer = Timer(
        _circuitBreakerBackoff,
        _attemptRealtimeReconnect,
      );
      return;
    }

    // Normal exponential backoff: 5s, 10s, 20s, 40s, max 60s
    final delaySeconds = min(5 * (1 << (_realtimeReconnectAttempts - 1)), 60);

    _realtimeReconnectTimer = Timer(
      Duration(seconds: delaySeconds),
      _attemptRealtimeReconnect,
    );
  }

  /// Attempt a realtime reconnection (called by timer)
  Future<void> _attemptRealtimeReconnect() async {
    if (!_ownershipGuard.permitsSync || _state.isWiping) return;
    final generation = _subscriptionGeneration;
    // Only reconnect if still not subscribed and encryption is ready
    if (!_isRealtimeSubscribed && _encryption.isInitialized) {
      AppLogger.instance.event(
        LogEvents.syncRealtimeReconnectObserved,
        fields: {
          'phase': LogValue.token('attempt'),
          'attempt': LogValue.count(_realtimeReconnectAttempts),
        },
      );

      // Refresh token before reconnecting (handles background expiry)
      final isValid = await _auth.ensureValidToken();
      if (generation != _subscriptionGeneration || _state.isWiping) return;
      if (isValid) {
        unawaited(
          subscribe().catchError((Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              LogEvents.syncRealtimeSubscribeFailed,
              error: error,
              stackTrace: stackTrace,
            );
            return false;
          }),
        );
      } else {
        AppLogger.instance.event(
          LogEvents.syncRealtimeAuthRefreshDegraded,
          fields: {'reason': LogValue.token('retry_scheduled')},
        );
        _scheduleRealtimeReconnect();
      }
    }
  }

  /// Reset realtime reconnection state (call on successful connection or network restore)
  void _resetRealtimeReconnectState() {
    final wasTripped = _realtimeCircuitBreakerTripped;
    _realtimeReconnectAttempts = 0;
    _realtimeCircuitBreakerTripped = false;

    // Notify health monitor if circuit breaker was tripped
    if (wasTripped) {
      _healthMonitor.recordCircuitBreakerReset();
    }
  }

  /// Reset realtime retries when network is restored (public for SyncScheduler)
  void resetRetries() {
    _realtimeReconnectTimer?.cancel();
    _resetRealtimeReconnectState();
    AppLogger.instance.event(
      LogEvents.syncRealtimeReconnectObserved,
      fields: {'phase': LogValue.token('reset')},
    );
  }

  /// Increment sync_version on server after successful push
  /// This notifies other devices that new data is available
  Future<void> incrementVersion() async {
    AttachmentSyncOperation.requireCurrent();
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    final userId = _auth.userId;
    if (userId == null) return;
    final requestId = _uuid.v4();
    final generation = _subscriptionGeneration;
    final baseVersion = _lastKnownSyncVersion;

    try {
      // Call RPC function for atomic increment
      await boundedRemote(
        _supabase.rpc(
          'increment_sync_version',
          params: {'p_user_id': userId, 'p_request_id': requestId},
        ),
        event: LogEvents.syncPushTimedOut,
        within: _timeouts.write,
        fields: {
          'entityType': LogValue.token('realtime'),
          'operation': LogValue.token('version_increment_rpc'),
          'budget': LogValue.elapsed(_timeouts.write),
        },
      );
      AttachmentSyncOperation.requireCurrent();
      if (generation != _subscriptionGeneration || _state.isWiping) return;
      final baselineMoved = _advanceVersionBaseline(baseVersion);
      _lastIncrementTime = DateTime.now();
      AppLogger.instance.event(
        LogEvents.syncVersionTrace,
        fields: {
          'phase': LogValue.token('rpc'),
          'version': LogValue.number(_lastKnownSyncVersion),
          'baselineMoved': LogValue.flag(baselineMoved),
          'requestRef': LogValue.ref(LogRef.uuid(requestId)),
        },
      );
    } on BoundedRemoteTimeout {
      AttachmentSyncOperation.requireCurrent();
      AppLogger.instance.event(
        LogEvents.syncVersionTimedOut,
        fields: {'requestRef': LogValue.ref(LogRef.uuid(requestId))},
      );
      return;
    } catch (e) {
      AttachmentSyncOperation.requireCurrent();
      // If RPC doesn't exist yet, fallback to manual increment
      AppLogger.instance.event(
        LogEvents.syncVersionDegraded,
        fields: {
          'phase': LogValue.token('rpc_fallback'),
          'requestRef': LogValue.ref(LogRef.uuid(requestId)),
        },
        error: e,
        localErrorDetail: true,
      );
      if (generation != _subscriptionGeneration || _state.isWiping) return;
      try {
        final manualBaseVersion = _lastKnownSyncVersion;
        await boundedRemote(
          _supabase
              .from('user_sync_profiles')
              .update({
                'sync_version': manualBaseVersion + 1,
                'updated_at': DateTime.now().toIso8601String(),
              })
              .eq('id', userId),
          event: LogEvents.syncPushTimedOut,
          within: _timeouts.write,
          fields: {
            'entityType': LogValue.token('realtime'),
            'operation': LogValue.token('version_increment_fallback'),
            'budget': LogValue.elapsed(_timeouts.write),
          },
        );
        AttachmentSyncOperation.requireCurrent();
        if (generation != _subscriptionGeneration || _state.isWiping) return;
        final baselineMoved = _advanceVersionBaseline(manualBaseVersion);
        _lastIncrementTime = DateTime.now();
        AppLogger.instance.event(
          LogEvents.syncVersionTrace,
          fields: {
            'phase': LogValue.token('manual'),
            'version': LogValue.number(_lastKnownSyncVersion),
            'baselineMoved': LogValue.flag(baselineMoved),
          },
        );
      } on BoundedRemoteTimeout {
        AttachmentSyncOperation.requireCurrent();
        AppLogger.instance.event(
          LogEvents.syncVersionTimedOut,
          fields: {'requestRef': LogValue.ref(LogRef.uuid(requestId))},
        );
      } catch (e2) {
        AttachmentSyncOperation.requireCurrent();
        AppLogger.instance.event(
          LogEvents.syncVersionFailed,
          error: SyncLog.errorSummary(e2),
          localErrorDetail: true,
        );
      }
    }
  }

  bool _advanceVersionBaseline(int baseVersion) {
    if (_lastKnownSyncVersion != baseVersion) return true;
    _lastKnownSyncVersion = baseVersion + 1;
    return false;
  }
}
