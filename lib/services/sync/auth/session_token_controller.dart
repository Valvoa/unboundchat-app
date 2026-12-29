// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/exceptions.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../../logging/failure_diagnosis.dart';
import '../../storage/secure_supabase_auth_storage.dart';
import '../bounded_postgrest.dart';
import '../sync_identity_guard.dart';
import 'device_session_monitor.dart';

/// Session token refresh and permanent revocation recovery behind the auth facade.
final class SessionTokenController {
  SessionTokenController({
    required SupabaseClient supabase,
    required SyncIdentityGuard ownershipGuard,
    required DeviceSessionMonitor deviceSessionMonitor,
    required bool Function() isDisposed,
    required Future<T> Function<T>(
      Future<T> Function() operation, {
      required String operationName,
      Duration? within,
    })
    boundedAuthRead,
    required Future<void> Function({
      required bool Function() matchesDeparting,
      required Future<void> Function({required bool Function() isCurrent})
      action,
    })
    runRevocationTransition,
    required Future<void> Function(SignOutScope scope) signOutDepartingSession,
    required Future<bool> Function(
      String? userId, {
      required bool Function() isCurrent,
    })
    activateLocalDataIdentity,
    required Future<void> Function({bool Function()? isCurrent})
    clearLocalSyncData,
    required Future<void> Function({bool Function()? isCurrent})
    clearDepartingKey,
    required void Function() onSignedOut,
    required void Function() onError,
  }) : _supabase = supabase,
       _ownershipGuard = ownershipGuard,
       _deviceSessionMonitor = deviceSessionMonitor,
       _isDisposed = isDisposed,
       _boundedAuthRead = boundedAuthRead,
       _runRevocationTransition = runRevocationTransition,
       _signOutDepartingSession = signOutDepartingSession,
       _activateLocalDataIdentity = activateLocalDataIdentity,
       _clearLocalSyncData = clearLocalSyncData,
       _clearDepartingKey = clearDepartingKey,
       _onSignedOut = onSignedOut,
       _onError = onError;

  final SupabaseClient _supabase;
  final SyncIdentityGuard _ownershipGuard;
  final DeviceSessionMonitor _deviceSessionMonitor;
  final bool Function() _isDisposed;
  final Future<T> Function<T>(
    Future<T> Function() operation, {
    required String operationName,
    Duration? within,
  })
  _boundedAuthRead;
  final Future<void> Function({
    required bool Function() matchesDeparting,
    required Future<void> Function({required bool Function() isCurrent}) action,
  })
  _runRevocationTransition;
  final Future<void> Function(SignOutScope scope) _signOutDepartingSession;
  final Future<bool> Function(
    String? userId, {
    required bool Function() isCurrent,
  })
  _activateLocalDataIdentity;
  final Future<void> Function({bool Function()? isCurrent}) _clearLocalSyncData;
  final Future<void> Function({bool Function()? isCurrent}) _clearDepartingKey;
  final void Function() _onSignedOut;
  final void Function() _onError;

  /// Proactively refresh the auth token if it's about to expire
  ///
  /// Returns true if token is valid (refreshed or not expired).
  /// Returns false if refresh failed or no session exists.
  Future<bool> ensureValidToken() async {
    final session = _supabase.auth.currentSession;
    if (session == null) return false;
    if (_deviceSessionMonitor.revokedDeviceSessionToken ==
        session.accessToken) {
      return false;
    }
    _ownershipGuard.requireOwnedAuthenticatedPartition();

    final expiresAt = session.expiresAt;
    if (expiresAt == null) return _deviceSessionMonitor.checkSession();

    // Calculate seconds until expiry
    final expiresIn =
        expiresAt - (DateTime.now().millisecondsSinceEpoch ~/ 1000);

    // Refresh if expiring in next 5 minutes (300 seconds)
    if (expiresIn < 300) {
      try {
        final refreshed = await _boundedAuthRead(
          () => _supabase.auth.refreshSession(),
          operationName: 'device_session_refresh',
        );
        if (_isDisposed() ||
            refreshed.session == null ||
            refreshed.session!.user.id != session.user.id ||
            _supabase.auth.currentSession?.accessToken !=
                refreshed.session!.accessToken) {
          return false;
        }
        AppLogger.instance.event(
          LogEvents.syncAuthTokenRefreshOk,
          fields: {'expiresInSeconds': LogValue.number(expiresIn)},
        );
        return _deviceSessionMonitor.checkSession();
        // log-hygiene: ignore _boundedAuthRead reports the timeout event.
      } on BoundedRemoteTimeout {
        return false;
      } catch (e) {
        // Removal is GoTrue's revocation path; only a replacement is stale.
        if (_isDisposed() ||
            (_supabase.auth.currentSession != null &&
                _supabase.auth.currentSession?.accessToken !=
                    session.accessToken)) {
          return false;
        }
        // Check for permanent token revocation (unrecoverable)
        if (isRefreshTokenRevoked(e)) {
          _deviceSessionMonitor.revokedDeviceSessionToken = session.accessToken;
          // Return before cleanup waits for a sign-in or departure lease.
          unawaited(
            handleRevokedSession(
              departingUserId: session.user.id,
              departingAccessToken: session.accessToken,
            ),
          );
          return false;
        }
        AppLogger.instance.event(
          LogEvents.syncAuthTokenRefreshDegraded,
          error: e,
        );
        return false;
      }
    }
    return _deviceSessionMonitor.checkSession();
  }

  /// Ends a session GoTrue reported as expired. Only a typed revocation of its
  /// own refresh token, recorded at the auth transport, erases the departing
  /// account's sync slots; any other expiry still activates Guest.
  Future<void> handleExpiredSession(
    Session? departing, {
    String? departingUserId,
  }) {
    final answer = supabaseRefreshAnswer(_supabase, departing?.refreshToken);
    return _endDepartingSession(
      departingUserId: departingUserId,
      departingAccessToken: departing?.accessToken,
      unprovenAnswer: answer == SupabaseRefreshAnswer.revoked
          ? null
          : answer?.name ?? 'none',
    );
  }

  /// Handle permanent refresh token revocation.
  ///
  /// When the server responds with `refresh_token_not_found`, the token
  /// has been permanently deleted (global sign-out, token rotation, or
  /// server-side cleanup). No amount of retrying will fix it — the only
  /// recovery is to sign out locally and prompt re-authentication.
  Future<void> handleRevokedSession({
    String? departingUserId,
    String? departingAccessToken,
  }) => _endDepartingSession(
    departingUserId: departingUserId,
    departingAccessToken: departingAccessToken,
  );

  /// [unprovenAnswer] names the refresh answer when nothing proves revocation;
  /// the departing account's sync slots then stay for its next sign-in.
  Future<void> _endDepartingSession({
    String? departingUserId,
    String? departingAccessToken,
    String? unprovenAnswer,
  }) async {
    final user =
        departingUserId ??
        _supabase.auth.currentSession?.user.id ??
        _ownershipGuard.identity.userId;
    final token =
        departingAccessToken ?? _supabase.auth.currentSession?.accessToken;
    bool matchesDeparting() {
      final session = _supabase.auth.currentSession;
      return user != null &&
          _ownershipGuard.identity.userId == user &&
          (session == null ||
              (session.user.id == user && session.accessToken == token));
    }

    await _runRevocationTransition(
      matchesDeparting: matchesDeparting,
      action: ({required isCurrent}) => _endSessionWithinTransition(
        isCurrent: isCurrent,
        unprovenAnswer: unprovenAnswer,
      ),
    );
  }

  Future<void> _endSessionWithinTransition({
    required bool Function() isCurrent,
    required String? unprovenAnswer,
  }) async {
    // A sign-in that finished while we waited owns a different session.
    if (!isCurrent()) return;
    final trigger = unprovenAnswer == null
        ? 'token_revocation'
        : 'session_expiry';
    if (unprovenAnswer == null) {
      AppLogger.instance.event(
        LogEvents.syncAuthSessionBlocked,
        fields: {'reason': LogValue.token('refresh_token_revoked')},
      );
    } else {
      AppLogger.instance.event(
        LogEvents.syncAuthTokenRefreshDegraded,
        fields: {
          'reason': LogValue.token('session_expired_unproven'),
          'refreshAnswer': LogValue.token(unprovenAnswer),
        },
      );
    }
    try {
      // Revoked credentials cannot finish remote departure work. The local
      // partition switch fences active work without requiring server access.
      await _signOutDepartingSession(SignOutScope.local);
      if (!isCurrent()) return;
      if (!await _activateLocalDataIdentity(null, isCurrent: isCurrent)) {
        throw StateError('Local account partition switch failed');
      }
      if (!isCurrent()) return;
      if (unprovenAnswer == null) {
        await _clearLocalSyncData(isCurrent: isCurrent);
        await _clearDepartingKey(isCurrent: isCurrent);
      }
      _onSignedOut();
      AppLogger.instance.event(
        LogEvents.syncAuthSessionOk,
        fields: {'trigger': LogValue.token(trigger)},
      );
    } catch (e) {
      AppLogger.instance.event(
        failureIsTimedOut(e)
            ? LogEvents.syncAuthenticationTimedOut
            : LogEvents.syncAuthSessionFailed,
        fields: {
          'trigger': LogValue.token(trigger),
          ...failureReasonFields(
            e,
            fallbackCode: AppErrorCode.syncAuthUnexpectedException,
          ),
        },
        error: e,
        localErrorDetail: true,
      );
      if (isCurrent()) _onError();
    }
  }

  /// Check if an error indicates the refresh token was permanently
  /// revoked on the server (not a transient/network error).
  static bool isRefreshTokenRevoked(Object error) {
    if (error is AuthApiException) {
      return supabaseRefreshRevocationCodes.contains(error.code);
    }
    // Fallback: obfuscated builds may wrap the exception
    final s = error.toString();
    return s.contains('refresh_token_not_found') ||
        s.contains('Refresh Token Not Found') ||
        s.contains('refresh_token_already_used') ||
        s.contains('Invalid Refresh Token: Already Used');
  }
}
