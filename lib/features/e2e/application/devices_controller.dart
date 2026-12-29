// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/foundation.dart' show VoidCallback, listEquals;

import '../../../services/e2e/protocol/trusted_add.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';

/// Public device identity from the owner-signed list, never private key bytes.
final class E2eDeviceRow {
  const E2eDeviceRow({
    required this.id,
    required this.fingerprint,
    required this.current,
    this.name,
    this.platform,
    this.addedAt,
    this.addedFromDevice,
    this.addedFromFingerprint,
    this.addedBy,
    this.lastSeenAt,
    this.presenceFresh = true,
    this.membershipHash,
  });
  final String id, fingerprint;
  final bool current;
  final bool presenceFresh;
  final String? name,
      platform,
      addedFromDevice,
      addedFromFingerprint,
      addedBy,
      membershipHash;
  final DateTime? addedAt, lastSeenAt;
}

enum E2eAddAuthority { checking, allowed, ownerRequired, busy, unavailable }

enum E2eDeviceChange { applied, pending, unknown }

/// Feature port for device-list rotation. Removing a row is never a local edit.
abstract interface class E2eDeviceActions {
  Future<List<E2eDeviceRow>> load();
  Future<E2eDeviceChange> revoke(String endpoint);
}

/// Refreshes only display data; rows still come from the signed membership list.
abstract interface class E2eDeviceProfileActions {
  Future<void> refreshProfiles();
}

/// Owner authority and reconciliation of invitations saved by older versions.
abstract interface class E2eTrustedDeviceActions {
  Future<E2eAddAuthority> authority();
  Stream<void> get authorityChanges;
  Future<bool> closeOffer();
  Future<bool> cancellationPending();
}

/// Published display data at one controller notification boundary.
final class E2eDevicesState {
  const E2eDevicesState({
    required this.devices,
    required this.busy,
    required this.unavailable,
    required this.result,
    required this.offerCancelled,
    required this.cancelling,
    required this.addAuthority,
  });
  final List<E2eDeviceRow> devices;
  final bool busy;
  final bool unavailable;
  final E2eDeviceChange? result;
  final bool offerCancelled;
  final bool cancelling;
  final E2eAddAuthority addAuthority;
  bool get canAdd => addAuthority == E2eAddAuthority.allowed;
  bool get canRevoke => canAdd || addAuthority == E2eAddAuthority.busy;
}

/// Keeps an unconfirmed device visible; timeout never means revocation worked.
final class E2eDevicesController extends Notifier<E2eDevicesState> {
  E2eDevicesController(
    this.createActions, {
    VoidCallback? refreshAvailability,
    VoidCallback? authorityChanged,
    this.onAuthorityChanged,
    this.onRefreshAvailability,
  }) : _refreshAvailability = refreshAvailability,
       _authorityChanged = authorityChanged;
  final E2eDeviceActions Function(Ref ref) createActions;
  final VoidCallback? _refreshAvailability, _authorityChanged;
  VoidCallback? get refreshAvailability => _operation.refreshAvailability;
  VoidCallback? get authorityChanged => _operation.authorityChanged;
  final void Function(Ref ref)? onAuthorityChanged, onRefreshAvailability;
  E2eDeviceActions get actions => _operation.actions;
  late _E2eDevicesControllerOperation _operation;

  /// Identifies the operation when Riverpod rebuilds this notifier in place.
  Object get operationScope => _operation;
  @override
  E2eDevicesState build() {
    late final _E2eDevicesControllerOperation operation;
    operation = _E2eDevicesControllerOperation(
      createActions(ref),
      () => state = operation._snapshot(),
      refreshAvailability: () {
        _refreshAvailability?.call();
        onRefreshAvailability?.call(ref);
      },
      authorityChanged: () {
        _authorityChanged?.call();
        onAuthorityChanged?.call(ref);
      },
    );
    _operation = operation;
    ref.onDispose(operation._dispose);
    return operation._snapshot();
  }

  // Preserve every notification, even when display values repeat.
  @override
  bool updateShouldNotify(E2eDevicesState previous, E2eDevicesState next) =>
      true;

  List<E2eDeviceRow> get devices => _operation.devices;
  bool get busy => _operation.busy;
  bool get unavailable => _operation.unavailable;
  E2eDeviceChange? get result => _operation.result;
  bool get offerCancelled => _operation.offerCancelled;
  bool get cancelling => _operation.cancelling;
  E2eAddAuthority get addAuthority => _operation.addAuthority;
  bool get canAdd => _operation.canAdd;
  bool get canRevoke => _operation.canRevoke;
  Future<void> refreshAuthority() => _operation.refreshAuthority();
  Future<void> closeOffer() => _operation.closeOffer();
  Future<void> refresh() => _operation.refresh();
  void refreshProfiles({bool afterMembership = false}) =>
      _operation.refreshProfiles(afterMembership: afterMembership);
  Future<void> revoke(String id) => _operation.revoke(id);
}

final class _E2eDevicesControllerOperation {
  _E2eDevicesControllerOperation(
    this.actions,
    this._publish, {
    this.refreshAvailability,
    this.authorityChanged,
  }) {
    if (actions case final E2eTrustedDeviceActions trusted) {
      _authorityChanges = trusted.authorityChanges.listen((_) {
        unawaited(refreshAuthority());
      });
    }
  }
  final E2eDeviceActions actions;
  final void Function() _publish;
  final VoidCallback? refreshAvailability, authorityChanged;
  List<E2eDeviceRow> devices = const [];
  bool busy = false, unavailable = false;
  E2eDeviceChange? result;
  bool _disposed = false;
  bool _refreshingProfiles = false, _profileRefreshPending = false;
  bool offerCancelled = false, cancelling = false;
  E2eAddAuthority addAuthority = E2eAddAuthority.checking;
  StreamSubscription<void>? _authorityChanges;
  int _authorityRevision = 0;
  String? _revokeEndpoint;
  bool get canAdd => addAuthority == E2eAddAuthority.allowed;
  // Busy is returned only after owner membership and signer checks pass.
  // An outstanding add must not hide the owner's device-management controls.
  bool get canRevoke =>
      addAuthority == E2eAddAuthority.allowed ||
      addAuthority == E2eAddAuthority.busy;
  Future<void> refreshAuthority() async {
    if (_disposed) return;
    final revision = ++_authorityRevision;
    try {
      // A signed list can arrive after the foreground revoke timed out. Its
      // durable notification updates rows as well as the Add authority.
      final rows = List<E2eDeviceRow>.unmodifiable(await actions.load());
      if (_disposed || revision != _authorityRevision) return;
      final value = actions is E2eTrustedDeviceActions
          ? await (actions as E2eTrustedDeviceActions).authority()
          : E2eAddAuthority.unavailable;
      if (_disposed || revision != _authorityRevision) return;
      final membershipChanged = !listEquals(
        devices
            .map((row) => (row.id, row.fingerprint, row.membershipHash))
            .toList(),
        rows
            .map((row) => (row.id, row.fingerprint, row.membershipHash))
            .toList(),
      );
      final authorityWasAllowed = canAdd;
      final authorityRecovered =
          addAuthority != E2eAddAuthority.checking &&
          addAuthority != E2eAddAuthority.allowed &&
          value == E2eAddAuthority.allowed;
      final refreshPresence = membershipChanged && devices.isNotEmpty;
      devices = rows;
      addAuthority = value;
      if (refreshPresence) refreshProfiles(afterMembership: true);
      if (_revokeEndpoint != null &&
          value == E2eAddAuthority.allowed &&
          (result == E2eDeviceChange.unknown ||
              result == E2eDeviceChange.pending) &&
          !rows.any((row) => row.id == _revokeEndpoint)) {
        result = E2eDeviceChange.applied;
        unavailable = false;
        trustedAddEvent('revoke_reconciled');
      }
      if (authorityWasAllowed != canAdd &&
          (authorityWasAllowed || authorityRecovered)) {
        authorityChanged?.call();
      }
    } on Object catch (error) {
      trustedAddEvent('authority_unknown', error: error);
      if (_disposed || revision != _authorityRevision) return;
      final authorityWasAllowed = canAdd;
      addAuthority = E2eAddAuthority.unavailable;
      if (authorityWasAllowed) authorityChanged?.call();
      unavailable = true;
    }
    if (!_disposed) _publish();
  }

  Future<void> closeOffer() async {
    if (busy || _disposed || !cancelling) return;
    cancelling = true;
    offerCancelled = false;
    result = E2eDeviceChange.pending;
    await _run('cancel', () async {
      final confirmed = await (actions as E2eTrustedDeviceActions).closeOffer();
      if (!confirmed) {
        throw StateError('Invitation cancellation unconfirmed');
      }
      cancelling = false;
      result = null;
      offerCancelled = true;
    });
  }

  Future<void> refresh() async {
    if (_disposed || busy) return;
    await _run('load', () async {
      devices = List.unmodifiable(await actions.load());
      if (_disposed) return;
      if (actions is E2eTrustedDeviceActions) {
        cancelling = await (actions as E2eTrustedDeviceActions)
            .cancellationPending();
        if (_disposed) return;
        if (cancelling) result = E2eDeviceChange.pending;
      }
      await refreshAuthority();
    });
    if (!_disposed && !unavailable && !_refreshingProfiles) {
      if (actions case final E2eDeviceProfileActions profiles) {
        unawaited(_enrichProfiles(profiles));
      }
    }
  }

  /// Visible/resumed screens share one metadata read with membership updates.
  void refreshProfiles({bool afterMembership = false}) {
    if (_disposed) return;
    if (_refreshingProfiles || busy) {
      _profileRefreshPending |= afterMembership;
      return;
    }
    if (actions case final E2eDeviceProfileActions profiles) {
      unawaited(_enrichProfiles(profiles));
    }
  }

  Future<void> _enrichProfiles(E2eDeviceProfileActions profiles) async {
    // Local membership and controls stay usable during a connector read. Reuse
    // an outstanding read rather than queuing one for every Refresh tap.
    _refreshingProfiles = true;
    try {
      await profiles.refreshProfiles();
      if (_disposed || busy) return;
      final revision = _authorityRevision;
      final rows = List<E2eDeviceRow>.unmodifiable(await actions.load());
      // A membership change or mutation owns its newer row projection.
      if (_disposed || busy || revision != _authorityRevision) return;
      devices = rows;
      _publish();
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiDeviceProfilesTimedOut
            : LogEvents.apiDeviceProfilesDegraded,
        fields: deviceProfileFailureFields(error, 'load'),
      );
    } finally {
      _refreshingProfiles = false;
      if (_profileRefreshPending) {
        _profileRefreshPending = false;
        refreshProfiles();
      }
    }
  }

  Future<void> revoke(String id) => _run('revoke', () async {
    _revokeEndpoint = id;
    result = await actions.revoke(id);
    if (_disposed) return;
    devices = List.unmodifiable(await actions.load());
  });
  Future<void> _run(String operation, Future<void> Function() action) async {
    if (_disposed || busy) return;
    ++_authorityRevision;
    busy = true;
    unavailable = false;
    if (operation != 'cancel') result = null;
    _publish();
    final watch = Stopwatch()..start();
    trustedAddEvent('${operation}_started');
    try {
      await action();
      if (result == E2eDeviceChange.pending ||
          result == E2eDeviceChange.unknown) {
        trustedAddEvent(
          '${operation}_${result!.name}',
          error: StateError('Device change unconfirmed'),
          elapsed: watch.elapsed,
        );
      } else {
        trustedAddEvent('${operation}_ok', elapsed: watch.elapsed);
      }
    } on Object catch (error) {
      trustedAddEvent(
        '${operation}_unknown',
        error: error,
        elapsed: watch.elapsed,
      );
      unavailable = true;
      result = E2eDeviceChange.unknown;
    } finally {
      busy = false;
      if (_profileRefreshPending) {
        _profileRefreshPending = false;
        refreshProfiles();
      }
      if (!_disposed) {
        // The existing Refresh action also retries uncertain discovery. A
        // failed cached probe must not disable Add for the screen's lifetime.
        if (operation == 'load' || operation == 'revoke') {
          refreshAvailability?.call();
        }
        _publish();
      }
    }
  }

  E2eDevicesState _snapshot() => E2eDevicesState(
    devices: devices,
    busy: busy,
    unavailable: unavailable,
    result: result,
    offerCancelled: offerCancelled,
    cancelling: cancelling,
    addAuthority: addAuthority,
  );

  void _dispose() {
    unawaited(_authorityChanges?.cancel());
    _disposed = true;
  }
}
