// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/exceptions.dart';
import '../../logging/app_logger.dart';
import '../../logging/failure_diagnostics.dart';
import '../../logging/log_fields.dart';
import '../../subscription/device_management_service.dart';
import '../../subscription/device_session_availability.dart';
import '../bounded_postgrest.dart';

/// Device-session liveness, foreground polling and device presence registration.
final class DeviceSessionMonitor with WidgetsBindingObserver {
  DeviceSessionMonitor({
    required SupabaseClient supabase,
    required SyncTimeouts timeouts,
    required bool Function() isDisposed,
    required bool Function() isAuthenticated,
    required Future<bool> Function() ensureValidToken,
    required Future<bool> Function(
      Future<bool> Function() operation, {
      required String operationName,
    })
    boundedAuthRead,
    required Future<void> Function({
      String? departingUserId,
      String? departingAccessToken,
    })
    handleRevokedSession,
    Future<bool> Function()? deviceSessionProbe,
    Future<void> Function()? deviceRegistration,
  }) : _supabase = supabase,
       _timeouts = timeouts,
       _isDisposed = isDisposed,
       _isAuthenticated = isAuthenticated,
       _ensureValidToken = ensureValidToken,
       _boundedAuthRead = boundedAuthRead,
       _handleRevokedSession = handleRevokedSession,
       _deviceSessionProbe = deviceSessionProbe,
       _deviceRegistration = deviceRegistration;

  final SupabaseClient _supabase;
  final SyncTimeouts _timeouts;
  final bool Function() _isDisposed;
  final bool Function() _isAuthenticated;
  final Future<bool> Function() _ensureValidToken;
  final Future<bool> Function(
    Future<bool> Function() operation, {
    required String operationName,
  })
  _boundedAuthRead;
  final Future<void> Function({
    String? departingUserId,
    String? departingAccessToken,
  })
  _handleRevokedSession;
  final Future<bool> Function()? _deviceSessionProbe;
  final Future<void> Function()? _deviceRegistration;

  bool get _disposed => _isDisposed();
  bool get isAuthenticated => _isAuthenticated();

  bool _deviceSessionMonitoringStarted = false;
  Timer? _deviceSessionTimer;
  bool _deviceSessionPollBusy = false;
  bool _deviceSessionForeground = true;
  DateTime? _lastDeviceRegistrationAt;
  DateTime? _lastDeviceSessionProbeAt;

  // One probe per access token at a time; concurrent callers share its answer.
  Future<bool>? _inFlightDeviceProbe;
  String? _inFlightDeviceProbeToken;
  String? _lastDeviceSessionProbeToken;
  String? revokedDeviceSessionToken;
  DateTime? _lastDeviceProbeWarningAt;

  /// Started by the app provider, independently of sync and paid features.
  /// Offline checks keep local sign-in; only a server denial ends it.
  void start() {
    if (_deviceSessionMonitoringStarted || _disposed) return;
    _deviceSessionMonitoringStarted = true;
    WidgetsBinding.instance.addObserver(this);
    startPolling();
  }

  void startPolling() {
    if (!_deviceSessionMonitoringStarted ||
        _disposed ||
        !isAuthenticated ||
        DeviceSessionAvailability.forClient(_supabase).unavailable) {
      return;
    }
    _deviceSessionTimer ??= Timer.periodic(
      const Duration(seconds: 60),
      (_) => unawaited(_pollDeviceSession()),
    );
    unawaited(_pollDeviceSession());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _deviceSessionForeground = state == AppLifecycleState.resumed;
    if (_deviceSessionForeground) {
      _lastDeviceRegistrationAt = null;
      _lastDeviceSessionProbeAt = null;
      startPolling();
      unawaited(_pollDeviceSession());
    } else {
      _deviceSessionTimer?.cancel();
      _deviceSessionTimer = null;
    }
  }

  Future<void> _pollDeviceSession() async {
    if (_disposed ||
        !_deviceSessionForeground ||
        _deviceSessionPollBusy ||
        DeviceSessionAvailability.forClient(_supabase).unavailable ||
        !isAuthenticated) {
      return;
    }
    _deviceSessionPollBusy = true;
    _lastDeviceSessionProbeAt = null;
    try {
      if (await _ensureValidToken() &&
          !DeviceSessionAvailability.forClient(_supabase).unavailable &&
          (_lastDeviceRegistrationAt == null ||
              DateTime.now().difference(_lastDeviceRegistrationAt!) >=
                  const Duration(minutes: 15))) {
        // Failed writes also wait before retrying; an outage must not hammer
        // the account-row lock on every foreground probe.
        _lastDeviceRegistrationAt = DateTime.now();
        final register = _deviceRegistration;
        if (register != null) {
          await register();
        } else {
          await DeviceManagementService(
            _supabase,
            timeouts: _timeouts,
          ).registerDevice();
        }
      }
      // log-hygiene: ignore boundedRemote reports the timeout event.
    } on BoundedRemoteTimeout {
      // boundedRemote already reports the distinct unknown timeout outcome.
    } catch (error) {
      if (DeviceSessionAvailability.isMissingRpc(error)) {
        _disableDeviceSessionChecks();
        return;
      }
      final diagnostic = FailureDiagnostic.subscription(
        error,
        signedOut: !isAuthenticated,
        fallbackCode: AppErrorCode.subscriptionDeviceRegistrationFailed,
      );
      AppLogger.instance.event(
        diagnostic.deviceRegistrationEvent,
        fields: {
          ...diagnostic.fields,
          'stage': LogValue.token('device_presence'),
        },
        error: error,
      );
    } finally {
      _deviceSessionPollBusy = false;
    }
  }

  Future<bool> checkSession() async {
    final session = _supabase.auth.currentSession;
    if (session == null) return false;
    if (revokedDeviceSessionToken == session.accessToken) return false;
    if (DeviceSessionAvailability.forClient(_supabase).unavailable) return true;
    if (_lastDeviceSessionProbeToken == session.accessToken &&
        _lastDeviceSessionProbeAt != null &&
        DateTime.now().difference(_lastDeviceSessionProbeAt!) <
            const Duration(seconds: 60)) {
      return true;
    }
    final inFlight = _inFlightDeviceProbe;
    if (inFlight != null && _inFlightDeviceProbeToken == session.accessToken) {
      return inFlight;
    }
    final probe = _probeDeviceSession(session);
    _inFlightDeviceProbe = probe;
    _inFlightDeviceProbeToken = session.accessToken;
    try {
      final live = await probe;
      // Only a live answer may be served from cache; a revocation is final.
      if (live) {
        _lastDeviceSessionProbeToken = session.accessToken;
        _lastDeviceSessionProbeAt = DateTime.now();
      }
      return live;
    } finally {
      if (identical(_inFlightDeviceProbe, probe)) {
        _inFlightDeviceProbe = null;
        _inFlightDeviceProbeToken = null;
      }
    }
  }

  Future<bool> _probeDeviceSession(Session session) async {
    try {
      final live = await _boundedAuthRead(() async {
        try {
          return await (_deviceSessionProbe?.call() ??
              _supabase.rpc<bool>('is_own_auth_session_live'));
          // log-hygiene: ignore _recordDeviceProbeError reports capability or throttled warning.
        } catch (error) {
          // Missing support is a capability result, not a failed operation.
          // Classify before boundedRemote can emit a second failure row.
          _recordDeviceProbeError(error);
          return true;
        }
      }, operationName: 'device_session_probe');
      // A reply for an account/token replaced during the read has no authority.
      if (_disposed ||
          _supabase.auth.currentSession?.accessToken != session.accessToken) {
        return false;
      }
      if (!live) {
        revokedDeviceSessionToken = session.accessToken;
        // Departure preparation may hold the same lease cleanup needs.
        unawaited(
          _handleRevokedSession(
            departingUserId: session.user.id,
            departingAccessToken: session.accessToken,
          ),
        );
      }
      return live;
      // log-hygiene: ignore _boundedAuthRead reports the timeout event.
    } on BoundedRemoteTimeout {
      return true;
      // log-hygiene: ignore _recordDeviceProbeError reports capability or throttled warning.
    } catch (error) {
      _recordDeviceProbeError(error);
      return true;
    }
  }

  void _recordDeviceProbeError(Object error) {
    if (DeviceSessionAvailability.isMissingRpc(error)) {
      _disableDeviceSessionChecks();
      return;
    }
    final now = DateTime.now();
    if (_lastDeviceProbeWarningAt != null &&
        now.difference(_lastDeviceProbeWarningAt!) <
            const Duration(minutes: 15)) {
      return;
    }
    _lastDeviceProbeWarningAt = now;
    final diagnostic = FailureDiagnostic.subscription(
      error,
      signedOut: !isAuthenticated,
      fallbackCode: AppErrorCode.subscriptionDeviceSessionProbeFailed,
    );
    AppLogger.instance.event(
      diagnostic.deviceSessionProbeEvent,
      fields: {
        ...diagnostic.fields,
        'stage': LogValue.token('device_session_probe'),
      },
      error: error,
    );
  }

  void _disableDeviceSessionChecks() {
    DeviceSessionAvailability.forClient(_supabase).markUnavailable();
    _deviceSessionTimer?.cancel();
    _deviceSessionTimer = null;
  }

  /// Auth departure stops polling and invalidates presence/probe timestamps.
  void resetAfterSignOut() {
    _deviceSessionTimer?.cancel();
    _deviceSessionTimer = null;
    _lastDeviceRegistrationAt = null;
    _lastDeviceSessionProbeAt = null;
  }

  /// Release the timer and lifecycle observation owned by this monitor.
  void dispose() {
    _deviceSessionTimer?.cancel();
    _deviceSessionTimer = null;
    if (_deviceSessionMonitoringStarted) {
      WidgetsBinding.instance.removeObserver(this);
      _deviceSessionMonitoringStarted = false;
    }
  }
}
