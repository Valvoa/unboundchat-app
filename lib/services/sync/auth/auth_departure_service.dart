// SPDX-License-Identifier: MIT
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/async/bounded.dart';
import '../../../core/errors/exceptions.dart';
import '../../logging/app_logger.dart';
import '../../logging/failure_diagnosis.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../auth_departure_coordinator.dart';
import 'sync_sign_in_operation.dart';

/// Prepares auth departure and joins the departing session's durable removal.
/// Root leases and replacement freshness remain owned by the facade.
final class AuthDepartureService {
  AuthDepartureService({
    required SupabaseClient supabase,
    required AuthDepartureCoordinator accountReplacementCoordinator,
    required SyncSignInOperation? Function() replacementOperation,
    required bool Function() replacementLeaseIsActive,
    required void Function() requireReplacementCurrent,
    required bool Function() isDisposed,
    required Future<void> Function(
      Future<void> Function() operation, {
      required String operationName,
    })
    boundedAuthWrite,
    Future<void> Function(AuthDepartureLease?)? prepareAuthDeparture,
    Future<AuthDepartureResumeHandle?> Function()?
    prepareReversibleAuthDeparture,
    Future<void> Function()? confirmDurableSessionRemoved,
  }) : _supabase = supabase,
       _accountReplacementCoordinator = accountReplacementCoordinator,
       _readReplacementOperation = replacementOperation,
       _replacementLeaseIsActive = replacementLeaseIsActive,
       _requireReplacementCurrent = requireReplacementCurrent,
       _isDisposed = isDisposed,
       _boundedAuthWrite = boundedAuthWrite,
       _prepareAuthDeparture = prepareAuthDeparture,
       _prepareReversibleAuthDeparture = prepareReversibleAuthDeparture,
       _confirmDurableSessionRemoved = confirmDurableSessionRemoved;

  final SupabaseClient _supabase;
  final AuthDepartureCoordinator _accountReplacementCoordinator;
  final SyncSignInOperation? Function() _readReplacementOperation;
  final bool Function() _replacementLeaseIsActive;
  final void Function() _requireReplacementCurrent;
  final bool Function() _isDisposed;
  final Future<void> Function(
    Future<void> Function() operation, {
    required String operationName,
  })
  _boundedAuthWrite;
  final Future<void> Function(AuthDepartureLease?)? _prepareAuthDeparture;
  final Future<AuthDepartureResumeHandle?> Function()?
  _prepareReversibleAuthDeparture;

  /// Joins the SDK's asynchronous durable-session removal and throws unless
  /// the session is provably absent. Null without owned auth storage.
  final Future<void> Function()? _confirmDurableSessionRemoved;

  SyncSignInOperation? get _replacementOperation => _readReplacementOperation();
  bool get _disposed => _isDisposed();
  User? get currentUser => _supabase.auth.currentUser;

  Future<AuthDepartureLease?> beginAuthDeparture() async {
    AppLogger.instance.event(
      LogEvents.syncAuthenticationStarted,
      fields: {'stage': LogValue.token('departure_lease')},
    );
    try {
      final replacement = _replacementOperation;
      if (replacement != null && _replacementLeaseIsActive()) {
        _requireReplacementCurrent();
        return null;
      }
      return await _accountReplacementCoordinator.beginAuthDeparture();
    } catch (error) {
      AppLogger.instance.event(
        failureIsTimedOut(error)
            ? LogEvents.syncAuthenticationTimedOut
            : LogEvents.syncAuthSessionFailed,
        fields: {
          'stage': LogValue.token('departure_lease'),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.syncAuthUnexpectedException,
          ),
        },
        error: error,
      );
      rethrow;
    }
  }

  void finishAuthDeparture(AuthDepartureLease? transition) {
    if (transition != null) {
      transition.release();
    } else {
      _replacementOperation?.cancel();
    }
  }

  Future<void> signOutWithinTransition(SignOutScope scope) async {
    _requireReplacementCurrent();
    final operation = _replacementOperation;
    final departing = _supabase.auth.currentSession;
    operation?.expectSignedOut();
    await _supabase.auth.signOut(scope: scope);
    if (departing != null) operation?.bindSignedOut(departing);
    _requireReplacementCurrent();
  }

  Future<void> signOutDepartingSession(SignOutScope scope) async {
    _requireReplacementCurrent();
    final operation = _replacementOperation;
    final departing = _supabase.auth.currentSession;
    operation?.expectSignedOut();
    // GoTrue clears memory before PKCE removal. Only signedOut proves it
    // reached supabase_flutter's durable-session removal boundary; a null
    // currentSession alone also occurs when PKCE removal failed first.
    var signedOutObserved = false;
    final observation = _supabase.auth.onAuthStateChange.listen(
      (state) {
        if (state.event == AuthChangeEvent.signedOut && state.session == null) {
          signedOutObserved = true;
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          failureIsTimedOut(error)
              ? LogEvents.syncAuthObservationTimedOut
              : LogEvents.syncAuthObservationDegraded,
          fields: {
            'operation': LogValue.token('departure_session_observation'),
            ...failureReasonFields(
              error,
              fallbackCode: AppErrorCode.syncAuthUnexpectedException,
            ),
          },
          error: error,
          stackTrace: stackTrace,
        );
      },
    );
    try {
      try {
        await _boundedAuthWrite(
          () => _supabase.auth.signOut(scope: scope),
          operationName: 'sdk_sign_out',
        );
      } catch (error) {
        AppLogger.instance.event(
          failureIsTimedOut(error)
              ? LogEvents.syncAuthenticationTimedOut
              : LogEvents.syncAuthSessionFailed,
          fields: {
            'stage': LogValue.token('sdk_sign_out'),
            'sessionRemoved': LogValue.flag(
              _supabase.auth.currentSession == null && signedOutObserved,
            ),
            ...failureReasonFields(
              error,
              fallbackCode: AppErrorCode.syncAuthUnexpectedException,
            ),
          },
          error: error,
        );
        if (_supabase.auth.currentSession != null || !signedOutObserved) {
          rethrow;
        }
      }
      // signedOut only starts supabase_flutter's durable removal, and the SDK
      // reports its failure without propagating it. Later steps erase the
      // departing flags and key, so the removal is joined and proved first.
      final confirmRemoved = _confirmDurableSessionRemoved;
      if (confirmRemoved != null) {
        try {
          await _boundedAuthWrite(
            confirmRemoved,
            operationName: 'durable_session_removal',
          );
        } catch (error) {
          AppLogger.instance.event(
            failureIsTimedOut(error)
                ? LogEvents.syncAuthenticationTimedOut
                : LogEvents.syncAuthSessionFailed,
            fields: {
              'stage': LogValue.token('durable_session_removal'),
              'sessionRemoved': LogValue.flag(false),
              ...failureReasonFields(
                error,
                fallbackCode: AppErrorCode.syncAuthUnexpectedException,
              ),
            },
            error: error,
          );
          rethrow;
        }
      }
      if (departing != null) operation?.bindSignedOut(departing);
      _requireReplacementCurrent();
    } finally {
      // Cancellation stops delivery synchronously. Joining a broadcast
      // cancellation can re-zone its completion into the retired listener's
      // scheduler; it must not hold the departure's root lease open.
      runDetachedAction(
        event: LogEvents.syncAuthObservationDegraded,
        action: observation.cancel,
        fields: {'operation': LogValue.token('departure_observer_cleanup')},
      );
    }
  }

  Future<void> prepareForAuthDeparture([AuthDepartureLease? lease]) async {
    _requireReplacementCurrent();
    if (_supabase.auth.currentUser == null) return;
    final prepare = _prepareAuthDeparture;
    if (prepare != null) await prepare(lease);
    _requireReplacementCurrent();
  }

  Future<AuthDepartureResumeHandle?> prepareForReversibleAuthDeparture() async {
    if (_supabase.auth.currentUser == null) return null;
    final prepareReversible = _prepareReversibleAuthDeparture;
    return prepareReversible == null ? null : prepareReversible();
  }

  Future<void> resumeAuthDepartureIfIdentityRetained(
    String? departingUserId,
    AuthDepartureResumeHandle? resumeHandle,
  ) async {
    if (_disposed ||
        !(_replacementOperation?.isCurrent() ?? true) ||
        resumeHandle == null ||
        departingUserId == null ||
        currentUser?.id != departingUserId) {
      return;
    }
    await resumeHandle.resume();
  }
}
