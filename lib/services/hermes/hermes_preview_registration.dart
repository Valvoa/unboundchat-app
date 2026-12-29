// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/async/bounded.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import 'hermes_android_fcm.dart';
import 'hermes_relay_client.dart';
import 'hermes_relay_session.dart';

/// Owns optional foreground mint work, independently of live-session readiness.
final class HermesPreviewRegistration {
  HermesPreviewRegistration({
    required HermesAndroidFcmBridge bridge,
    required Future<HermesPreviewCredential> Function(String, String) mint,
    required String relayOrigin,
    Future<void> Function(String)? requireLegacy,
    DateTime Function()? now,
    bool receiptBound = false,
    this.reconcile,
  }) : _bridge = bridge,
       _mint = mint,
       _relayOrigin = relayOrigin,
       _requireLegacy = requireLegacy,
       _now = now ?? DateTime.now,
       _receiptBound = receiptBound {
    _bridge.setPreviewRemintHandler(requestRemintForGateway);
  }

  final HermesAndroidFcmBridge _bridge;
  final Future<HermesPreviewCredential> Function(String, String) _mint;
  final String _relayOrigin;
  final Future<void> Function(String)? _requireLegacy;
  final DateTime Function() _now;
  final bool _receiptBound;

  /// Schedules a new admission after a scoped transport resume.
  final void Function()? reconcile;
  final Map<String, _Registration> _registrations = {};
  final Set<Future<void>> _work = {};
  final Set<String> _pendingRemints = {};
  String? _account;
  HermesPreviewOwner? _nativeOwner;
  int _epoch = 0;
  int _accountEpoch = 0;
  bool _showDetails = false;
  bool _accountLoaded = false;
  bool _choiceLoaded = false;

  bool get enabled => _enabled;
  bool _disposed = false;

  bool get _enabled => !_disposed && _account != null && _showDetails;

  void setAccount(String? account) {
    if (_disposed ||
        _bridge.previewAccountRetired(account) ||
        (_accountLoaded && account == _account)) {
      return;
    }
    final hadAccount = _accountLoaded;
    _accountLoaded = true;
    _epoch++;
    _account = account;
    _accountEpoch++;
    _registrations.clear();
    _pendingRemints.clear();
    if (_receiptBound) {
      _choiceLoaded = false;
      _showDetails = false;
      return;
    }
    // Native keeps the owner beside its encrypted credential across launches.
    if (hadAccount || account == null) {
      unawaited(_bridge.clearPreviewCredential());
    }
    unawaited(_bridge.setPreviewAccount(account));
    if (_choiceLoaded || account == null) {
      unawaited(_bridge.setPreviewEnabled(_enabled));
    }
  }

  /// Attaches a mint to the latest durable native owner.
  void setNativeOwner(HermesPreviewOwner owner) => _nativeOwner = owner;

  void setEnabled(bool enabled) {
    if (_disposed) return;
    final changed = !_choiceLoaded || _showDetails != enabled;
    _choiceLoaded = true;
    _showDetails = enabled;
    if (!_receiptBound) {
      unawaited(
        _bridge.setPreviewEnabled(_enabled, devicePreviewsEnabled: enabled),
      );
    }
    if (!changed) return;
    _epoch++;
    if (!_enabled) {
      _pendingRemints.clear();
    } else {
      for (final entry in _registrations.entries) {
        _pendingRemints.remove(entry.key);
        _startMint(entry.key, entry.value);
      }
    }
  }

  /// Capture account ownership before passing this hook to a session.
  HermesRegistrationCallback registrationCallback() {
    final account = _account;
    final accountEpoch = _accountEpoch;
    return (gatewayId, deviceId, isCurrent) {
      if (_disposed ||
          account == null ||
          account != _account ||
          accountEpoch != _accountEpoch) {
        return;
      }
      if (deviceId == null) {
        removeGateway(gatewayId);
        return;
      }
      final previous = _registrations[gatewayId];
      if (previous?.deviceId == deviceId && previous!.isCurrent()) return;
      final registration = _Registration(deviceId, isCurrent);
      _registrations[gatewayId] = registration;
      if (_enabled) {
        _pendingRemints.remove(gatewayId);
        _startMint(gatewayId, registration);
      }
    };
  }

  void removeGateway(String gatewayId) {
    _registrations.remove(gatewayId);
    _pendingRemints.remove(gatewayId);
    unawaited(_bridge.clearPreviewCredential(gatewayId: gatewayId));
  }

  HermesPreviewDeparture depart(String account, {Object? group}) {
    _epoch++;
    _accountEpoch++;
    _account = null;
    _registrations.clear();
    _pendingRemints.clear();
    return _bridge.closePreviewOwner(
      account,
      group: group == null ? null : (group, this),
    );
  }

  /// Rearm locally after the coordinator accepts the retained relay release.
  bool rearmDeparture(
    String account,
    Object group,
    Object partition,
    HermesPreviewOwner owner,
  ) =>
      !_disposed &&
      _bridge.rearmPreviewDeparture(account, (group, this), partition, owner);

  /// Re-mints only a current, enabled gateway after native credential refusal.
  void requestRemintForGateway(String gatewayId) {
    if (_disposed || _account == null || (_choiceLoaded && !_showDetails)) {
      return;
    }
    if (!_enabled) {
      _pendingRemints.add(gatewayId);
      return;
    }
    final registration = _registrations[gatewayId];
    if (registration == null) {
      _pendingRemints.add(gatewayId);
    } else if (registration.isCurrent()) {
      _startMint(gatewayId, registration);
    }
  }

  void dispose() {
    if (_disposed) return;
    setAccount(null);
    _disposed = true;
    _bridge.setPreviewRemintHandler(null);
  }

  /// Test/drain seam; live registration never waits for optional mint work.
  Future<void> waitForIdle() async {
    while (_work.isNotEmpty) {
      await Future.wait(_work.toList());
    }
  }

  void _startMint(String gatewayId, _Registration registration) {
    final epoch = _epoch;
    late final Future<void> work;
    work = _register(
      gatewayId,
      registration,
      epoch,
    ).whenComplete(() => _work.remove(work));
    _work.add(work);
    unawaited(work);
  }

  bool _current(String gatewayId, _Registration registration, int epoch) =>
      _enabled &&
      epoch == _epoch &&
      identical(_registrations[gatewayId], registration) &&
      registration.isCurrent();

  Future<void> _register(
    String gatewayId,
    _Registration registration,
    int epoch,
  ) async {
    try {
      if (!_current(gatewayId, registration, epoch)) return;
      final origin = Uri.tryParse(_relayOrigin);
      if (origin == null ||
          origin.scheme != 'https' ||
          origin.host.isEmpty ||
          origin.userInfo.isNotEmpty ||
          origin.hasQuery ||
          origin.hasFragment ||
          origin.path.isNotEmpty) {
        throw StateError('invalid preview origin');
      }
      HermesPreviewCredential? credential;
      // Only registration starts this loop. Startup/widget builds arm no timer.
      for (var attempt = 0; attempt < 3; attempt++) {
        if (!_current(gatewayId, registration, epoch)) return;
        credential = await boundedOr<HermesPreviewCredential?>(
          _mintSafely(gatewayId, registration, epoch),
          fallback: null,
          within: const Duration(seconds: 15),
          onFailure: LogEvents.apiHermesPreviewTimedOut,
        );
        if (!_current(gatewayId, registration, epoch)) return;
        if (registration.refused) return;
        if (credential != null) break;
        if (attempt < 2) {
          await Future<void>.delayed(Duration(milliseconds: 250 << attempt));
        }
      }
      // A transient outage does not revoke a still-valid native credential.
      if (credential == null) return;
      if (credential.credential.isEmpty ||
          credential.credential.length > 512 ||
          credential.expiresAt <= _now().millisecondsSinceEpoch) {
        throw StateError('invalid preview credential reply');
      }
      await _requireLegacy?.call(gatewayId);
      if (!_current(gatewayId, registration, epoch)) return;
      final owner = _nativeOwner;
      if (_receiptBound && owner == null) return;
      await _bridge.setPreviewCredential(
        owner: owner,
        gatewayId: gatewayId,
        deviceId: registration.deviceId,
        credential: credential,
        relayOrigin: _relayOrigin,
      );
    } on Object catch (error) {
      // Do not attach the exception: platform errors may echo call arguments.
      AppLogger.instance.event(LogEvents.apiHermesPreviewDegraded);
      if (error is HermesRelayTransportException &&
          (error.failure == HermesRelayTransportFailure.unauthenticated ||
              error.statusCode == 401 ||
              error.statusCode == 403) &&
          !_disposed &&
          epoch == _epoch &&
          identical(_registrations[gatewayId], registration)) {
        await _bridge.clearPreviewCredential(gatewayId: gatewayId);
      }
    }
  }

  Future<HermesPreviewCredential?> _mintSafely(
    String gatewayId,
    _Registration registration,
    int epoch,
  ) async {
    try {
      await _requireLegacy?.call(gatewayId);
      if (!_current(gatewayId, registration, epoch)) return null;
      return await _mint(gatewayId, registration.deviceId);
    } on Object catch (error) {
      if (error is HermesRelayTransportException &&
          (error.failure == HermesRelayTransportFailure.unauthenticated ||
              error.statusCode == 401 ||
              error.statusCode == 403)) {
        registration.refused = true;
        if (_current(gatewayId, registration, epoch)) {
          await _bridge.clearPreviewCredential(gatewayId: gatewayId);
        }
      }
      AppLogger.instance.event(
        error is HermesRelayTransportException &&
                error.failure == HermesRelayTransportFailure.timedOut
            ? LogEvents.apiHermesPreviewTimedOut
            : LogEvents.apiHermesPreviewDegraded,
      );
      return null;
    }
  }
}

final class _Registration {
  _Registration(this.deviceId, this.isCurrent);

  bool refused = false;

  final String deviceId;
  final bool Function() isCurrent;
}
