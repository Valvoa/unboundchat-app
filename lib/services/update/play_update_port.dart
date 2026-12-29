// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unbound_platform/unbound_platform.dart';

export 'package:unbound_platform/unbound_platform.dart'
    show
        LeasedUpdatePort,
        PlatformResult,
        PlatformStatus,
        StoreUpdate,
        StoreUpdateOperation,
        StoreUpdatePhase,
        StoreUpdateReconciliation;

/// App-owned update flow result, independent of the native plugin.
enum PlayUpdateResult { success, userDeniedUpdate, inAppUpdateFailed }

/// Keeps the native store boundary replaceable in service tests.
abstract interface class PlayUpdatePort {
  /// Reads availability and pending installation state for this app.
  Future<StoreUpdate> checkForUpdate();

  /// Asks for consent and completes when the download is ready or declined.
  Future<PlayUpdateResult> startFlexibleUpdate();

  /// Hands the foreground installation flow to the store.
  Future<PlayUpdateResult> performImmediateUpdate();

  /// Installs the downloaded update after the user chooses Restart.
  Future<void> completeFlexibleUpdate();
}

/// Maps the distribution port to the existing update service seam.
final class NativePlayUpdatePort implements PlayUpdatePort {
  /// Construction never checks the store.
  const NativePlayUpdatePort({UpdatePort? updates}) : _updates = updates;
  final UpdatePort? _updates;
  UpdatePort get _port => _updates ?? platformUpdates;

  /// The operation-aware transport, when supplied by the distribution.
  LeasedUpdatePort? get leased {
    final port = _port;
    return port is LeasedUpdatePort ? port : null;
  }

  T _require<T>(PlatformResult<T> result) {
    if (result.status == PlatformStatus.ok) return result.value as T;
    if (result.status == PlatformStatus.timedOut) {
      throw TimeoutException('Store update outcome unknown');
    }
    throw StateError('Store update ${result.status.name}');
  }

  @override
  Future<StoreUpdate> checkForUpdate() async => _require(await _port.check());

  Future<PlayUpdateResult> _start(bool immediate) async {
    final result = await _port.start(immediate: immediate);
    final outcome = _require(result);
    return switch (outcome) {
      StoreUpdateOutcome.success => PlayUpdateResult.success,
      StoreUpdateOutcome.declined => PlayUpdateResult.userDeniedUpdate,
      StoreUpdateOutcome.failed => PlayUpdateResult.inAppUpdateFailed,
    };
  }

  @override
  Future<PlayUpdateResult> startFlexibleUpdate() => _start(false);
  @override
  Future<PlayUpdateResult> performImmediateUpdate() => _start(true);
  @override
  Future<void> completeFlexibleUpdate() async {
    _require<void>(await _port.complete());
  }
}
