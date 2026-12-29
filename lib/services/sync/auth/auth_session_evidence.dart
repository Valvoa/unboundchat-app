// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart' show protected;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../logging/app_logger.dart';
import '../../logging/log_event.dart' show LogOutcome;
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../sync_auth_failure.dart';

/// Tracks whether the captured auth session still authorizes an operation.
abstract base class AuthSessionEvidence {
  AuthSessionEvidence({
    required this.session,
    required Stream<AuthState> authEvents,
    required bool Function() isDisposed,
  }) : _isDisposed = isDisposed {
    late final StreamSubscription<AuthState> subscription;
    _subscription = (
      events: authEvents,
      match: () => !_invalidated && (!_isDisposed() || _ownsPartitionCutover)
          ? _matches
          : null,
      onData: (state) {
        if (!_matches(state.session)) _invalidated = true;
      },
      onError: (Object error, StackTrace stackTrace) {
        final diagnostic = syncAuthenticationFailure(error);
        AppLogger.instance.event(
          diagnostic.outcome == LogOutcome.timedOut
              ? LogEvents.syncAuthObservationTimedOut
              : LogEvents.syncAuthObservationDegraded,
          fields: {
            ...diagnostic.fields,
            'operation': LogValue.token('cloud_account_observation'),
          },
        );
        if (diagnostic.outcome != LogOutcome.degraded &&
            diagnostic.outcome != LogOutcome.timedOut) {
          _invalidated = true;
        }
      },
      attach: (value) => subscription = value,
      current: () => subscription,
    );
  }

  final bool Function() _isDisposed;
  late final ({
    Stream<AuthState> events,
    bool Function(Session?)? Function() match,
    void Function(AuthState) onData,
    void Function(Object, StackTrace) onError,
    void Function(StreamSubscription<AuthState>) attach,
    StreamSubscription<AuthState> Function() current,
  })
  _subscription;
  final Session? session;
  bool _invalidated = false;
  bool _signedOutExpected = false;
  bool _ownsPartitionCutover = false;

  bool _matches(Session? current) =>
      _signedOutExpected && current == null ||
      current?.user.id == session?.user.id &&
          current?.accessToken == session?.accessToken;

  /// The observation handlers and the guarded predicate for a live SDK read.
  @protected
  ({
    Stream<AuthState> events,
    bool Function(Session?)? Function() match,
    void Function(AuthState) onData,
    void Function(Object, StackTrace) onError,
    void Function(StreamSubscription<AuthState>) attach,
    StreamSubscription<AuthState> Function() current,
  })
  get currentSessionMatcher => _subscription;

  bool isCurrent();

  void requireCurrent();

  void expectSignedOut() {
    requireCurrent();
    // The production follower can rebuild Guest during SDK signOut, before
    // its server response settles. Claim this request's cutover before that
    // event can retire the facade, while retaining the session/ABA fence.
    _ownsPartitionCutover = true;
    _signedOutExpected = true;
  }

  Future<void> close() {
    _invalidated = true;
    return _subscription.current().cancel();
  }
}
