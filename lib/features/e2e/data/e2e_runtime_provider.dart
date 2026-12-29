// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/widgets.dart';

import '../../../core/local_data/local_data_identity.dart';
import '../../../core/local_data/local_data_partition_controller.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/utils/log_ref.dart';
import '../../../services/logging/log_fields.dart';
import '../../../services/hermes/hermes_e2e_runtime.dart';
import '../../../services/hermes/hermes_e2e_mailbox.dart';
import '../../../services/e2e/e2e_push_registration.dart';
import '../../../services/e2e/e2e_binding_removal_provider.dart';
import '../../../services/e2e/protocol/protocol.dart';
import '../../../services/hermes/hermes_android_fcm.dart';
import '../../../services/hermes/hermes_relay_providers.dart'
    show
        hermesAdmittedPreviewOwnerProvider,
        hermesAndroidFcmBridgeProvider,
        hermesPreviewRegistrationProvider,
        hermesPushTokenSourceProvider;
import '../../../services/notifications/notification_content_settings.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/security/app_lock_service.dart';
import '../../hermes/hermes_messenger_provider.dart';
import '../../hermes/hermes_transient_status_provider.dart';
import '../application/agent_removal_controller.dart';
import 'e2e_gateway_providers.dart';
import 'add_code_provider.dart';
import 'e2e_relay_clock_provider.dart';
import 'manual_pairing_provider.dart' show readMailboxAccountBearer;

export '../../../services/hermes/hermes_e2e_runtime.dart'
    show HermesE2eConversationMutations, HermesE2eConversationPreparation;

/// Lives across route/runtime rebuilds, scoped to the local identity. Guest
/// uses the same native token source without waiting for account auth.
final e2ePushRegistrationProvider = Provider<E2ePushRegistration?>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  final source = ref.watch(hermesPushTokenSourceProvider);
  if (source == null) return null;
  var active = true;
  final registration = E2ePushRegistration(
    source: source,
    protocolStoreFor: (binding) => SecureProtocolStore(
      identity: identity,
      binding: binding,
      requireCurrent: () {
        if (!active ||
            !ref.mounted ||
            ref.read(localDataIdentityProvider) != identity) {
          throw StateError('Push registration owner unavailable');
        }
      },
    ),
  );
  ref.onDispose(() => active = false);
  ref.onDispose(
    () => unawaited(registration.close(readProtocolRecords: false)),
  );
  return registration;
});

/// Partition-scoped evidence does not wait for runtime initialization.
final hermesRuntimeConnectivityProvider = Provider<HermesRuntimeConnectivity>((
  ref,
) {
  ref.watch(localDataIdentityProvider);
  final evidence = HermesRuntimeConnectivity();
  ref.onDispose(evidence.dispose);
  return evidence;
});

/// Production transport; tests replace only the mailbox boundary.
final hermesE2eMailboxConnectorProvider = Provider<HermesMailboxConnector>(
  (_) => HermesE2eMailbox.connect,
);

/// One foreground mailbox owner for this local partition. No Supabase startup.
final Provider<_HermesE2eOwner>
_hermesE2eOwnerProvider = Provider<_HermesE2eOwner>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  final repository = ref.watch(hermesE2eRepositoryProvider);
  Map<String, dynamic>? routes;
  final push = ref.watch(e2ePushRegistrationProvider);
  var active = true;
  void requireCurrent() {
    if (!active ||
        !ref.mounted ||
        ref.read(localDataIdentityProvider) != identity ||
        ref.read(localDataPartitionAccessProvider) !=
            LocalDataPartitionAccess.ready) {
      throw const HermesRuntimeNotReadyException(
        LocalDataWorkAdmissionException(),
      );
    }
  }

  final bridge = ref.watch(hermesAndroidFcmBridgeProvider);
  ref.read(hermesPreviewRegistrationProvider);
  var previewOwner = ref.read(hermesAdmittedPreviewOwnerProvider);
  var previewRevision = 0;
  Future<void> mirrorPreview() async {
    final revision = ++previewRevision;
    final owner = previewOwner;
    try {
      final choice = await ref
          .read(notificationContentVisibilityProvider.notifier)
          .current();
      requireCurrent();
      if (revision != previewRevision || owner == null || routes == null) {
        return;
      }
      await bridge?.setE2ePreviewContext(
        owner: owner,
        gateways: routes!.keys.toList(),
        enabled: choice == NotificationContentVisibility.showContent,
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.apiHermesPreviewDegraded,
        fields: {
          'errorRuntimeType': LogValue.errorType(
            error is HermesRuntimeNotReadyException ? error.cause : error,
          ),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
    }
  }

  ref.listen(notificationContentVisibilityProvider, (_, _) {
    unawaited(mirrorPreview());
  });
  requireCurrent();
  ref.listen(hermesAdmittedPreviewOwnerProvider, (_, owner) {
    previewOwner = owner;
    unawaited(mirrorPreview());
  });
  // The general Guest vault follows route discovery. This runtime owns its
  // existing repository vault for the partition lifetime, so removing or
  // refreshing one route cannot revoke another binding's media owner.
  final vault = repository.createMediaVault(
    allowGuestE2e: identity.isGuest,
    identity: identity,
    admission: ref.watch(localDataWorkAdmissionBarrierProvider),
    exports: ref.watch(localDataExportOperationBarrierProvider),
    isCurrent: () =>
        active &&
        ref.mounted &&
        ref.read(localDataIdentityProvider) == identity &&
        ref.read(localDataPartitionAccessProvider) ==
            LocalDataPartitionAccess.ready,
  );
  ref.onDispose(vault.requestStop);
  final relayClock = ref.watch(e2eRelayClockProvider);
  final runtime = HermesE2eRuntime(
    identity: identity,
    connect: ref.watch(hermesE2eMailboxConnectorProvider),
    accountBearer: identity.isGuest
        ? null
        : () => readMailboxAccountBearer(ref, identity, requireCurrent),
    onRelayClock: relayClock.record,
    onConnectivity: ref.watch(hermesRuntimeConnectivityProvider).observe,
    repository: repository,
    pushRegistration: push,
    requireCurrent: requireCurrent,
    mediaVault: vault,
    transientStatus: ref.watch(hermesTransientStatusStoreProvider),
  );
  final lifecycle = AppLifecycleListener(
    onStateChange: (state) {
      runtime.setForeground(state == AppLifecycleState.resumed);
    },
  );
  runtime.setForeground(
    WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
  );
  ref.onDispose(lifecycle.dispose);
  // Route refresh is an input to the existing partition owner, never a reason
  // to dispose all its independently authenticated sessions.
  Future<void> updates = Future.value();
  Future<void> latest = updates;
  ref.listen(hermesE2eGatewaysProvider, (_, next) {
    final value = next.asData?.value;
    if (value != null) {
      // Publish local authority immediately, outside the network catch-up
      // queue. Later routes must remain visible even if an older catch-up stalls.
      final served = routes = Map<String, dynamic>.unmodifiable(value);
      final mirrored = mirrorPreview();
      final retained = (() async {
        try {
          await push?.retainBindings(served.keys.toSet());
        } on Object catch (error) {
          AppLogger.instance.event(
            LogEvents.apiHermesConnectDegraded,
            fields: {
              'stage': LogValue.token('route_retain'),
              'gateway': LogValue.ref(LogRef.opaque(null)),
              'reason': LogValue.token('route_retain_failed'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
            },
          );
        }
      })();
      latest = updates.then((_) async {
        await mirrored;
        await retained;
        requireCurrent();
        if (!identical(served, routes)) return;
        // Resolve durable intent before this runtime can admit any binding.
        // Failed removals remain in the catalog for retry, never in runtime.
        final runnable = await ref
            .read(e2eBindingRemovalProvider)
            .resumePending(
              served,
              remove: ref.read(agentRemovalControllerProvider.notifier).remove,
            );
        requireCurrent();
        if (!identical(served, routes)) return;
        await runtime.updateRoutes(runnable);
      });
      // Keep the queue usable after a failed refresh while startup callers
      // still observe the actual result of the latest admitted route update.
      updates = latest.then(
        (_) {},
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            LogEvents.apiHermesConnectDegraded,
            fields: {
              'stage': LogValue.token('route_refresh'),
              'gateway': LogValue.ref(LogRef.opaque(null)),
              'reason': LogValue.token('route_refresh_failed'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
            },
          );
        },
      );
    }
  }, fireImmediately: true);
  ref.onDispose(() {
    active = false;
    previewRevision++;
    _retireE2ePreview(bridge, previewOwner, routes);
    unawaited(runtime.close());
  });
  return _HermesE2eOwner(runtime, () => latest);
});

final class _HermesE2eOwner {
  const _HermesE2eOwner(this.runtime, this.settled);
  final HermesE2eRuntime runtime;
  final Future<void> Function() settled;
}

/// Synchronous access for removal, independent of network catch-up.
final hermesE2eRuntimeOwnerProvider = Provider<HermesE2eRuntime>(
  (ref) => ref.watch(_hermesE2eOwnerProvider).runtime,
);

/// Startup can wait for catch-up; removal reads the synchronous owner so one
/// slow binding cannot delay stopping a different binding.
// Recovery follows the watched partition/routes. Retrying this projection would
// hide their settled failure behind a loading future (including at startup).
final hermesE2eRuntimeProvider = FutureProvider<HermesE2eRuntime>(
  retry: (_, _) => null,
  (ref) async {
    // A caller arriving during cutover must not cache a failed synchronous owner.
    // Readiness follows ready access without replacing an already retained owner.
    final access = ref.watch(localDataPartitionAccessProvider);
    if (access != LocalDataPartitionAccess.ready) {
      throw const HermesRuntimeNotReadyException(
        LocalDataWorkAdmissionException(),
      );
    }
    final owner = ref.watch(_hermesE2eOwnerProvider);
    // Watch readiness, retaining the same owner while route discovery recovers.
    final routes = ref.watch(hermesE2eGatewaysProvider.future);
    try {
      await routes;
      await owner.settled();
      return owner.runtime;
    } on Object catch (error) {
      if (error is HermesRuntimeNotReadyException) rethrow;
      throw HermesRuntimeNotReadyException(error);
    }
  },
);

void _retireE2ePreview(
  HermesAndroidFcmBridge? bridge,
  HermesPreviewOwner? owner,
  Map<String, dynamic>? routes,
) {
  if (bridge == null || owner == null || routes == null || routes.isEmpty) {
    return;
  }
  unawaited(
    bridge.setE2ePreviewContext(
      owner: owner,
      gateways: routes.keys.toList(),
      enabled: false,
    ),
  );
}

/// Presentation gets gateway IDs only; E2E never needs account auth readiness.
final e2eUsableGatewayIdsProvider = Provider<Set<String>>((ref) {
  final routes = ref.watch(hermesE2eGatewaysProvider).asData?.value;
  if (routes == null || routes.isEmpty) return const {};
  final runtime = ref.watch(hermesE2eRuntimeProvider).asData?.value;
  if (runtime == null) return const {};
  return routes.keys.where(runtime.ownsGateway).toSet();
});

/// Records the card's projection separately from action admission and probes.
void recordAgentStatusProjection(
  String binding, {
  required String state,
  required bool startupPending,
}) {
  AppLogger.instance.event(
    LogEvents.apiHermesPathObserved,
    fields: {
      'operation': LogValue.token('agent_status'),
      'gateway': LogValue.ref(LogRef.gateway(binding)),
      'state': LogValue.token(state),
      'startupPending': LogValue.flag(startupPending),
    },
  );
}

/// The app root retains the existing partition owner independently of navigation.
final hermesE2eStartupProvider = Provider<void>((ref) {
  ref.watch(hermesPreviewRegistrationProvider);
  final partition = ref.watch(localDataPartitionControllerProvider);
  final identity = ref.watch(localDataIdentityProvider);
  final access = ref.watch(localDataPartitionAccessProvider);
  final resolved = ref.watch(isAppLockResolvedProvider);
  final locked = ref.watch(isAppLockedProvider);
  if (!partition.isReady ||
      partition.activeIdentity != identity ||
      access != LocalDataPartitionAccess.ready ||
      !resolved ||
      locked) {
    return;
  }
  final watch = Stopwatch()..start();
  AppLogger.instance.event(
    LogEvents.apiHermesStartupStarted,
    fields: {'elapsedMs': LogValue.elapsed(watch.elapsed)},
  );
  // Reading the future starts asynchronous recovery; rendering never joins it.
  final starting = ref.watch(hermesE2eRuntimeProvider.future);
  ref.watch(addCodeRecoveryProvider);
  unawaited(() async {
    try {
      await starting;
      AppLogger.instance.event(
        LogEvents.apiHermesStartupOk,
        fields: {'elapsedMs': LogValue.elapsed(watch.elapsed)},
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException ||
                error is HermesRuntimeNotReadyException &&
                    error.cause is TimeoutException
            ? LogEvents.apiHermesStartupTimedOut
            : LogEvents.apiHermesStartupFailed,
        fields: {
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'errorRuntimeType': LogValue.errorType(
            error is HermesRuntimeNotReadyException ? error.cause : error,
          ),
          'errorCode': LogValue.errorCode(
            error is LoggableError
                ? error.errorCode
                : AppErrorCode.asyncReadFailed,
          ),
        },
      );
    }
  }());
});
