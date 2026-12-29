// SPDX-License-Identifier: MIT
import 'dart:async';

import 'connectivity_monitor.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/platform/linux_bus_clients.dart';
import '../../services/sync/supabase_connectivity_service.dart';

export 'connectivity_monitor.dart' show NetworkStatus;

/// Provider for connectivity stream
final platformConnectivityStreamProvider = StreamProvider<NetworkStatus>((ref) {
  try {
    return guardedConnectivityChanges().map((results) {
      if (!results.any((result) => result != ConnectivityResult.none)) {
        return NetworkStatus.offline;
      }
      return NetworkStatus.online;
    });
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.apiConnectivityStreamFailed,
      error: error,
      stackTrace: stackTrace,
    );
    rethrow;
  }
}, retry: _retryUnlessCaptured);

/// A captured listener failure is not restarted automatically. On Linux,
/// connectivity_plus discards the future of its client shutdown, so a restart
/// could reuse the client it is still closing. The connectivity monitor's
/// snapshot polling and foreground refresh recover the status instead. Every
/// other stream failure keeps Riverpod's default retry.
Duration? _retryUnlessCaptured(int retryCount, Object error) =>
    error is _ReportedListenerFailure
    ? null
    : ProviderContainer.defaultRetry(retryCount, error);

/// Platform connectivity changes through [_listenInOwnZone], for every
/// subscriber of the platform stream. Each failure is reported here once as
/// `api.connectivity_stream.failed` and then delivered to the subscriber, which
/// must not report it again.
Stream<List<ConnectivityResult>> guardedConnectivityChanges() =>
    _listenInOwnZone(Connectivity().onConnectivityChanged).handleError((
      Object error,
      StackTrace stackTrace,
    ) {
      // The zone boundary has already reported a captured failure.
      if (error is! _ReportedListenerFailure) {
        AppLogger.instance.event(
          LogEvents.apiConnectivityStreamFailed,
          error: error,
          stackTrace: stackTrace,
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    });

/// Listens to [source] in a zone owned by this subscription. The Linux plugin
/// starts its D-Bus listener from a void onListen callback, so a failed connect
/// is an unhandled future error in whichever zone listened. This boundary
/// reports that failure once, with its original error and stack, before
/// anything can drop it: a paused subscription buffers events, and cancelling
/// it discards them. A live subscription then receives the failure as a
/// [_ReportedListenerFailure]; a stopped subscription's late failure never
/// reaches a replacement subscription.
Stream<T> _listenInOwnZone<T>(Stream<T> source) {
  late final StreamController<T> controller;
  StreamSubscription<T>? subscription;
  controller = StreamController<T>(
    onListen: () => runZonedGuarded(
      () {
        subscription = source.listen(
          controller.add,
          onError: controller.addError,
          onDone: controller.close,
        );
      },
      (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.apiConnectivityStreamFailed,
          error: error,
          stackTrace: stackTrace,
        );
        if (controller.hasListener && !controller.isClosed) {
          controller.addError(_ReportedListenerFailure(error), stackTrace);
        }
      },
    ),
    onCancel: () => subscription?.cancel(),
  );
  return controller.stream;
}

/// A listener failure that [_listenInOwnZone] captured and already reported.
/// It carries the original [error] with the original stack. Diagnostics record
/// only that original, never this type, and Riverpod does not restart for it.
/// Unlike an identity mark, it also works for an error that is a string.
final class _ReportedListenerFailure {
  const _ReportedListenerFailure(this.error);

  final Object error;
}

/// Snapshot probe, independent of platform change notifications.
final connectivityCheckProvider = Provider<Future<NetworkStatus> Function()>(
  (ref) => () async {
    final results = await readConnectivityTransports();
    return results.any((result) => result != ConnectivityResult.none)
        ? NetworkStatus.online
        : NetworkStatus.offline;
  },
);

/// One transport snapshot. It always settles on Linux, at the latest at the
/// monitor's probe deadline, and then closes the bus client it opened.
Future<List<ConnectivityResult>> readConnectivityTransports() {
  final clients = LinuxBusClients();
  var snapshot = _snapshotInOwnZone(clients.checkConnectivity);
  if (clients.ownsConnectivity) {
    snapshot = snapshot.timeout(ConnectivityMonitor.probeTimeout);
  }
  return snapshot.whenComplete(
    () => clients.close(LogEvents.apiConnectivityProbeFailed),
  );
}

/// Runs [snapshot] in a zone owned by this call. On Linux the plugin's client
/// connect can leak an unhandled future error into the calling zone and then
/// never complete. The first error this zone captures, leaked or thrown,
/// completes the result at once and goes to the caller's diagnostic owner.
/// Nothing reaches the caller's zone. Later errors from the same attempt belong
/// to the failure already delivered.
Future<T> _snapshotInOwnZone<T>(Future<T> Function() snapshot) {
  final result = Completer<T>();
  runZonedGuarded(
    () async {
      final value = await snapshot();
      if (!result.isCompleted) result.complete(value);
    },
    (error, stackTrace) {
      if (!result.isCompleted) result.completeError(error, stackTrace);
    },
  );
  return result.future;
}

/// One owner for stream observations, bounded polling and foreground recovery.
final connectivityMonitorProvider = Provider.autoDispose<ConnectivityMonitor>((
  ref,
) {
  final monitor = ConnectivityMonitor(ref.watch(connectivityCheckProvider));
  ref.listen(platformConnectivityStreamProvider, (_, next) {
    next.whenData(monitor.observe);
    if (next.hasError) monitor.sourceFailed(next.error!, next.stackTrace!);
  }, fireImmediately: true);
  ref.onDispose(monitor.dispose);
  return monitor;
});

final connectivityStreamProvider = StreamProvider.autoDispose<NetworkStatus>(
  (ref) => ref.watch(connectivityMonitorProvider).stream,
);

/// Starts a fresh advisory snapshot without delaying or refusing user intent.
final connectivityRefreshProvider = Provider<void Function()>((ref) {
  return () {
    // UI owns this monitor. Headless sends attempt their transport directly.
    if (ref.exists(connectivityMonitorProvider)) {
      ref.read(connectivityMonitorProvider).refresh('send');
    }
  };
});

/// Provider for current connectivity status
/// Also notifies SupabaseConnectivityService when network is restored
final networkStatusProvider = Provider.autoDispose<NetworkStatus>((ref) {
  final connectivityAsync = ref.watch(connectivityStreamProvider);
  final supabaseConnectivity = ref.read(supabaseConnectivityProvider);

  return connectivityAsync.when(
    data: (status) {
      // When transitioning to online, notify Supabase connectivity service
      // to clear backoff and allow immediate sync retry
      if (status == NetworkStatus.online) {
        // Check if we were previously offline (consecutive failures > 0)
        if (supabaseConnectivity.consecutiveFailures > 0) {
          // Fire and forget - don't await to avoid blocking the provider
          supabaseConnectivity.onNetworkRestored();
        }
      }
      return status;
    },
    loading: () => NetworkStatus.unknown,
    error: (error, _) {
      AppLogger.instance.event(
        asyncFailureIsTimeout(error)
            ? LogEvents.apiHttpRequestTimedOut
            : LogEvents.apiProviderFailed,
        fields: asyncFailureFields(
          error,
          source: 'connectivity_provider',
          operation: 'observe',
          category: 'api',
        ),
      );
      return NetworkStatus.unknown;
    },
  );
});

/// Provider to check if online
final isOnlineProvider = Provider.autoDispose<bool>((ref) {
  final status = ref.watch(networkStatusProvider);
  return status == NetworkStatus.online || status == NetworkStatus.unknown;
});
