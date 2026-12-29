// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../hermes/hermes_e2e_mailbox.dart';
import '../hermes/hermes_relay_client.dart';
import '../hermes/hermes_relay_session.dart' show HermesPushTokenSource;
import '../logging/app_logger.dart';
import '../logging/failure_diagnosis.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'protocol/protocol.dart';

/// Push owns a separate authenticated reader. Optional relay support, token
/// refresh and target failures can never consume a chat reply or delay chat.
/// Only live routing credentials are retained; no account or persisted state.
class E2ePushRegistration {
  E2ePushRegistration({
    required HermesPushTokenSource source,
    this.protocolStoreFor,
    int Function()? now,
  }) : _source = source,
       _now = now ?? (() => DateTime.now().millisecondsSinceEpoch) {
    _subscription = source.tokenChanges.listen(
      _rotated,
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          failureIsTimedOut(error)
              ? LogEvents.apiE2ePushTimedOut
              : failureIsUnavailable(error)
              ? LogEvents.apiE2ePushDegraded
              : LogEvents.apiE2ePushFailed,
          fields: {
            ...failureReasonFields(
              error,
              fallbackCode: AppErrorCode.e2ePushTokenFailed,
            ),
            'operation': LogValue.token('token_stream'),
          },
        );
      },
    );
    // Native refreshes are useful before pairing, but explicitly acquiring a
    // token is only needed once an authenticated mailbox can receive it.
    AppLogger.instance.event(
      LogEvents.apiE2ePushObserved,
      fields: {
        'operation': LogValue.token('current_token'),
        'state': LogValue.token('awaiting_authenticated_binding'),
      },
    );
  }

  Future<void> _readToken() {
    if (_closed || _known || _now() < _tokenRetryAt) return Future.value();
    // Every authenticated binding shares retries, not just the initial read.
    return _ready ??= _acquireToken().whenComplete(() => _ready = null);
  }

  Future<void> _acquireToken() async {
    final revision = _revision;
    try {
      // This read is idempotent. Diagnose transitions here so a persistent SDK
      // state does not produce a new failure on every bounded retry.
      final token = await bounded(
        Future.sync(_source.currentToken),
        within: const Duration(seconds: 10),
        onTimeout: LogEvents.apiE2ePushTimedOut,
        reportError: (error, elapsed) {
          if (!_closed && revision == _revision) {
            _reportTokenFailure(error, elapsed);
          }
        },
      );
      if (!_closed && revision == _revision) {
        _token = token;
        _known = true;
        _tokenFailures = 0;
        _tokenRetryAt = 0;
        _observeTokenAvailable();
      }
      // bounded delegates diagnostics to _reportTokenFailure.
    } on Object {
      if (_closed || revision != _revision) return;
      _tokenFailures = (_tokenFailures + 1).clamp(1, 9);
      _tokenRetryAt =
          _now() + (2000 * (1 << (_tokenFailures - 1))).clamp(0, 300000);
    }
  }

  void _reportTokenFailure(Object error, Duration elapsed) {
    final diagnosis = diagnoseFailure(
      error,
      fallbackCode: AppErrorCode.e2ePushTokenFailed,
    );
    final state = '${diagnosis.reason}:${diagnosis.code}';
    if (_tokenFailureState == state) return;
    _tokenFailureState = state;
    AppLogger.instance.event(
      failureIsTimedOut(error)
          ? LogEvents.apiE2ePushTimedOut
          : failureIsUnavailable(error)
          ? LogEvents.apiE2ePushDegraded
          : LogEvents.apiE2ePushFailed,
      fields: {
        ...failureReasonFields(
          error,
          fallbackCode: AppErrorCode.e2ePushTokenFailed,
        ),
        'operation': LogValue.token('current_token'),
        'elapsedMs': LogValue.elapsed(elapsed),
        'timedOut': LogValue.flag(failureIsTimedOut(error)),
      },
    );
  }

  void _observeTokenAvailable() {
    if (_tokenFailureState == null) return;
    _tokenFailureState = null;
    AppLogger.instance.event(
      LogEvents.apiE2ePushObserved,
      fields: {
        'operation': LogValue.token('current_token'),
        'state': LogValue.token('token_available'),
      },
    );
  }

  final HermesPushTokenSource _source;

  /// Protected lifecycle reader, scoped to this registration owner's identity.
  final SecureProtocolStore Function(String)? protocolStoreFor;
  int _tokenFailures = 0, _tokenRetryAt = 0;

  final int Function() _now;
  final _bindings = <String, _PushBinding>{};
  late final StreamSubscription<HermesPushToken?> _subscription;
  Future<void>? _ready;
  String? _tokenFailureState;
  HermesPushToken? _token;
  bool _known = false, _closed = false;
  bool _readProtocolRecords = true;
  int _revision = 0;

  /// Called only after the foreground binding passed mailbox authentication.
  /// The factory makes another device-key session with the same pinned scope.
  /// [session] is a foreground opportunity, not a registration identity: relay
  /// targets survive reconnects. Only a successful registration starts the TTL.
  Future<void> authenticated(
    String binding,
    Future<HermesMailboxSession> Function() connect, {
    Object? session,
  }) async {
    if (_closed) return;
    final retiring = _bindings[binding];
    if (retiring?.removed == true) {
      // A re-pair must register after the previous clear has settled.
      await retiring!.tail;
      if (_closed) return;
    }
    final entry = _bindings.putIfAbsent(
      binding,
      () => _PushBinding(binding, connect, protocolStoreFor?.call(binding)),
    );
    entry.connect = connect;
    await _readToken();
    await _enqueue(entry, () => _register(entry));
  }

  void _rotated(HermesPushToken? token) {
    if (_closed) return;
    if (_known && _same(_token, token)) return;
    _revision++;
    _known = true;
    _tokenFailures = 0;
    _tokenRetryAt = 0;
    _observeTokenAvailable();
    _token = token;
    AppLogger.instance.event(
      LogEvents.apiE2ePushRotatedObserved,
      fields: {'count': LogValue.count(_bindings.length)},
    );
    for (final entry in _bindings.values) {
      // Rotation coalesces to the latest token; it does not bypass backoff.
      unawaited(_enqueue(entry, () => _register(entry)));
    }
  }

  static bool _same(HermesPushToken? a, HermesPushToken? b) =>
      a?.provider == b?.provider &&
      a?.value == b?.value &&
      a?.environment == b?.environment &&
      a?.topic == b?.topic;

  Future<void> _enqueue(_PushBinding entry, Future<void> Function() action) {
    return entry.tail = entry.tail.then((_) => action());
  }

  Future<void> _register(_PushBinding entry) async {
    if (_closed || entry.removed || !_known || _now() < entry.retryAt) return;
    final age = _now() - entry.registeredAt;
    if (entry.registered &&
        _same(entry.token, _token) &&
        age >= 0 &&
        age < const Duration(hours: 24).inMilliseconds) {
      AppLogger.instance.event(
        LogEvents.apiE2ePushCachedObserved,
        fields: {
          'binding': LogValue.ref(LogRef.gateway(entry.binding)),
          'ageMs': LogValue.elapsed(Duration(milliseconds: age)),
        },
      );
      return;
    }
    final token = _token;
    final watch = Stopwatch()..start();
    try {
      final target = _target(token);
      await _closeSession(entry);
      final session = await entry.connect();
      entry.session = session;
      // Removal/identity disposal during authentication must never re-register.
      if (_closed || entry.removed) return;
      await _exchange(session, target, entry.binding);
      entry.token = token;
      entry.registered = true;
      entry.registeredAt = _now();
      entry.failures = 0;
      entry.retryAt = 0;
      AppLogger.instance.event(
        target == null ? LogEvents.apiE2ePushClearedOk : LogEvents.apiE2ePushOk,
        fields: {
          'binding': LogValue.ref(LogRef.gateway(entry.binding)),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
    } on Object catch (error) {
      entry.registered = false;
      entry.failures = (entry.failures + 1).clamp(1, 8);
      entry.retryAt =
          _now() + (2000 * (1 << (entry.failures - 1))).clamp(0, 300000);
      if (error is! _PushUnsupported) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.apiE2ePushTimedOut
              : LogEvents.apiE2ePushFailed,
          fields: {
            'operation': LogValue.token('register'),
            'binding': LogValue.ref(LogRef.gateway(entry.binding)),
            ...failureReasonFields(
              error,
              fallbackCode: AppErrorCode.e2ePushRegistrationFailed,
            ),
            if (error is _PushRejected) 'reason': LogValue.name(error.reason),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              AppErrorCode.e2ePushRegistrationFailed,
            ),
          },
        );
      }
      await _closeSession(entry);
    }
  }

  static Map<String, dynamic>? _target(HermesPushToken? token) {
    if (token == null) return null;
    token.validate();
    switch (token.provider) {
      case HermesPushProvider.fcm:
        if (!RegExp(r'^[cdef][A-Za-z0-9_-]{21}$').hasMatch(token.value)) {
          throw const FormatException('invalid_push_target');
        }
        return {'provider': 'fcm', 'fid': token.value};
      case HermesPushProvider.unifiedPush:
        return {'provider': 'unifiedpush', 'token': token.value};
      case HermesPushProvider.apns:
        if (token.environment == null || token.topic == null) {
          throw const FormatException('invalid_push_target');
        }
        return {
          'provider': 'apns',
          'token': token.value.toLowerCase(),
          'environment': token.environment,
          'topic': token.topic,
        };
    }
  }

  static Future<void> _exchange(
    HermesMailboxSession session,
    Map<String, dynamic>? target,
    String binding,
  ) async {
    AppLogger.instance.event(
      LogEvents.apiE2ePushStarted,
      fields: {'binding': LogValue.ref(LogRef.gateway(binding))},
    );
    session.send({
      'type': 'push_target',
      'body': {'target': target},
    });
    final reply = await bounded(
      session.next(),
      within: const Duration(seconds: 10),
      onTimeout: LogEvents.apiE2ePushTimedOut,
    );
    if (reply.length == 1 && reply['type'] == 'push_target_ok') return;
    // Older rev-2 relays used downgrade_refused for unknown operations.
    final unsupported =
        reply.length == 2 &&
        reply['type'] == 'error' &&
        const {
          'unknown_operation',
          'downgrade_refused',
        }.contains(reply['code']);
    if (unsupported) {
      AppLogger.instance.event(
        LogEvents.apiE2ePushUnsupportedDegraded,
        fields: {
          'binding': LogValue.ref(LogRef.gateway(binding)),
          'reason': LogValue.token('relay_push_unsupported'),
          'errorRuntimeType': LogValue.errorType(const FormatException()),
          'errorCode': LogValue.errorCode(AppErrorCode.e2ePushUnsupported),
        },
      );
      throw const _PushUnsupported();
    }
    throw _PushRejected(switch (reply['code']) {
      'mailbox_deleted' => _PushRefusal.mailboxDeleted,
      'rate_limited' => _PushRefusal.rateLimited,
      'unauthenticated' => _PushRefusal.unauthenticated,
      'forbidden' => _PushRefusal.forbidden,
      'invalid_shape' || 'limit_exceeded' => _PushRefusal.malformed,
      'temporarily_unavailable' => _PushRefusal.unavailable,
      _ => _PushRefusal.other,
    });
  }

  /// Route removal/unpair clears only the captured device sessions. Keeping
  /// this owner above runtime rebuilds prevents an old close clearing a new
  /// runtime's registration for a binding that remains paired.
  Future<void> retainBindings(Set<String> bindings) async {
    final removed = _bindings.keys
        .where((id) => !bindings.contains(id))
        .toList();
    await Future.wait(removed.map(removeBinding));
  }

  /// Removal has a total deadline, including queued registration and mailbox
  /// authentication. Late connects are closed without sending a target.
  Future<void> removeBinding(
    String binding, {
    Future<HermesMailboxSession> Function()? connect,
    Duration within = const Duration(seconds: 3),
  }) async {
    final entry =
        _bindings[binding] ??
        (connect == null
            ? null
            : _PushBinding(binding, connect, protocolStoreFor?.call(binding)));
    if (entry == null) return;
    _bindings[binding] = entry;
    entry.removed = true;
    try {
      await _boundedClear(
        entry,
        _enqueue(entry, () => _clear(entry, checkRecord: _readProtocolRecords)),
        within,
      );
    } finally {
      if (identical(_bindings[binding], entry)) _bindings.remove(binding);
    }
  }

  /// A device without a live token source must still clear an old relay target.
  static Future<void> clearDeviceTarget(
    String binding,
    Future<HermesMailboxSession> Function() connect, {
    Duration within = const Duration(seconds: 3),
    SecureProtocolStore? protocolStore,
  }) async {
    final entry = _PushBinding(binding, connect, protocolStore)..removed = true;
    await _boundedClear(entry, _clear(entry), within);
  }

  static Future<void> _boundedClear(
    _PushBinding entry,
    Future<void> clearing,
    Duration within,
  ) async {
    try {
      await bounded(
        clearing,
        within: within,
        onTimeout: LogEvents.apiE2ePushTimedOut,
        fields: {
          'operation': LogValue.token('remove'),
          'binding': LogValue.ref(LogRef.gateway(entry.binding)),
          'errorCode': LogValue.errorCode(
            AppErrorCode.e2eBindingPushClearFailed,
          ),
        },
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiE2ePushTimedOut
            : LogEvents.apiE2ePushFailed,
        fields: {
          'operation': LogValue.token('remove'),
          'binding': LogValue.ref(LogRef.gateway(entry.binding)),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.e2ePushRegistrationFailed,
          ),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            AppErrorCode.e2eBindingPushClearFailed,
          ),
        },
      );
    } finally {
      entry.clearExpired = true;
      // Closing is also bounded by the removal deadline; a stalled platform
      // close must not retain registration cache or block local erasure.
      unawaited(_closeSession(entry));
    }
  }

  static Future<void> _clear(
    _PushBinding entry, {
    bool checkRecord = true,
  }) async {
    final watch = Stopwatch()..start();
    for (var attempt = 0; attempt < 2; attempt++) {
      final captured = entry.session != null;
      try {
        // Identity disposal retains the existing captured-session cleanup;
        // its revoked store handle must not be used to read protected state.
        final gone = await _clearGoneState(entry, checkRecord: checkRecord);
        if (gone != null) {
          _observeClearGone(entry.binding, gone);
          return;
        }
        // A captured session can clear after local keys are gone. If it has
        // expired, retry once with current keys while the owner is available.
        try {
          final session = entry.session ??= await entry.connect();
          if (entry.clearExpired) return;
          await _exchange(session, null, entry.binding);
        } on Object catch (error) {
          if (error is TimeoutException) rethrow;
          final gone =
              error is _PushRejected &&
                      error.reason == _PushRefusal.mailboxDeleted ||
                  error is HermesMailboxDeletedException ||
                  error is WebSocketException && error.httpStatusCode == 410
              ? 'mailbox_deleted'
              : await _clearGoneState(entry, checkRecord: checkRecord);
          if (gone == null) rethrow;
          _observeClearGone(entry.binding, gone, error: error);
          return;
        }
        AppLogger.instance.event(
          LogEvents.apiE2ePushClearedOk,
          fields: {
            'binding': LogValue.ref(LogRef.gateway(entry.binding)),
            'durationMs': LogValue.elapsed(watch.elapsed),
          },
        );
        return;
      } on Object catch (error) {
        if (error is! _PushUnsupported) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.apiE2ePushTimedOut
                : LogEvents.apiE2ePushFailed,
            fields: {
              'operation': LogValue.token('clear'),
              'binding': LogValue.ref(LogRef.gateway(entry.binding)),
              ...failureReasonFields(
                error,
                fallbackCode: AppErrorCode.e2ePushRegistrationFailed,
              ),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(
                AppErrorCode.e2ePushRegistrationFailed,
              ),
            },
          );
        }
        if (!captured || error is _PushUnsupported) return;
      } finally {
        await _closeSession(entry);
      }
    }
  }

  static Future<String?> _clearGoneState(
    _PushBinding entry, {
    required bool checkRecord,
  }) async {
    final record = checkRecord ? await entry.protocolStore?.readRecord() : null;
    if (record == null) return null;
    if (record.state != ProtocolRecordState.active) return record.state.name;
    final deletion = record.snapshot?['pendingMailboxDelete'];
    return deletion is Map && deletion['acknowledged'] == true
        ? 'mailbox_deleted'
        : null;
  }

  static void _observeClearGone(String binding, String state, {Object? error}) {
    AppLogger.instance.event(
      LogEvents.apiE2ePushObserved,
      fields: {
        'operation': LogValue.token('clear'),
        'binding': LogValue.ref(LogRef.gateway(binding)),
        'state': LogValue.token(state),
        if (error != null) 'errorRuntimeType': LogValue.errorType(error),
        if (error != null)
          'errorCode': LogValue.errorCode(
            state == 'mailbox_deleted'
                ? AppErrorCode.mailboxDeleted
                : AppErrorCode.e2eBindingPushClearFailed,
          ),
      },
    );
  }

  static Future<void> _closeSession(_PushBinding entry) async {
    final session = entry.session;
    entry.session = null;
    try {
      await session?.close();
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiE2ePushTimedOut
            : LogEvents.apiE2ePushFailed,
        fields: {
          'operation': LogValue.token('close'),
          'binding': LogValue.ref(LogRef.gateway(entry.binding)),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.e2ePushRegistrationFailed,
          ),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            AppErrorCode.e2ePushRegistrationFailed,
          ),
        },
      );
    }
  }

  /// Joins token rotation work for tests and shutdown without a polling timer.
  Future<void> get settled async {
    await _ready;
    await Future.wait(_bindings.values.map((entry) => entry.tail));
  }

  /// Clears captured registrations. Identity disposal disables protected reads
  /// because its store handles have already been revoked by the provider.
  Future<void> close({bool readProtocolRecords = true}) async {
    if (_closed) return;
    _closed = true;
    _readProtocolRecords = readProtocolRecords;
    await _subscription.cancel();
    await retainBindings({});
  }
}

final class _PushBinding {
  _PushBinding(this.binding, this.connect, this.protocolStore);
  final String binding;
  final SecureProtocolStore? protocolStore;
  Future<HermesMailboxSession> Function() connect;
  Future<void> tail = Future.value();
  HermesMailboxSession? session;
  HermesPushToken? token;
  bool registered = false, removed = false, clearExpired = false;
  int failures = 0, retryAt = 0, registeredAt = 0;
}

final class _PushUnsupported implements Exception {
  const _PushUnsupported();
}

enum _PushRefusal {
  mailboxDeleted,
  rateLimited,
  unauthenticated,
  forbidden,
  malformed,
  unavailable,
  other,
}

final class _PushRejected implements Exception {
  const _PushRejected(this.reason);
  final _PushRefusal reason;
}
