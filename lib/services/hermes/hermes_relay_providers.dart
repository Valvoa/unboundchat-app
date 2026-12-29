// SPDX-License-Identifier: MIT
import 'package:unbound_platform/unbound_platform.dart';
import 'hermes_platform_push.dart';
import '../helpers/helper_model_notifier.dart';
import 'hermes_media_picker.dart';
import '../../core/config/backend_build_profile.dart';

import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener, WidgetsBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/config/hermes_build_settings.dart';
import '../../core/config/store_config.dart';
import '../../core/config/supabase_providers.dart';
import '../../core/database/database_provider.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../features/hermes/hermes_interactive_messenger.dart';
import '../../features/e2e/data/e2e_gateway_providers.dart';
import '../../features/hermes/hermes_management_models.dart';
import '../../features/hermes/hermes_management_repository.dart';
import '../../features/hermes/hermes_messenger_provider.dart';
import '../../features/hermes/hermes_recovery.dart';
import '../../features/hermes/hermes_removed_agents.dart';
import '../../features/hermes/hermes_runtime_sync_status.dart';
import '../../features/hermes/hermes_transient_status_provider.dart';
import '../../shared/providers/connectivity_provider.dart';
import '../api/api_logging_interceptor.dart';
import '../cloud/cloud_grant_providers.dart';
import '../installation/installation_identity_service.dart';
import '../notifications/notification_content_settings.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../../core/utils/log_ref.dart';
import 'hermes_preview_registration.dart';
import 'hermes_preview_veto.dart';
import '../sync/auth_departure_coordinator.dart';
import '../sync/sync_auth_service.dart';
import '../sync/sync_identity_guard.dart';
import '../sync/sync_providers.dart';
import 'hermes_android_fcm.dart';
import 'hermes_ios_apns.dart';
import 'hermes_push_registration_departure.dart';
import 'hermes_relay_client.dart';
import 'hermes_e2e_gateway_store.dart' show HermesLegacyRouteBlocked;
import 'hermes_relay_connector.dart';
import 'hermes_relay_protocol.dart';
import 'hermes_relay_reachability.dart';
import 'hermes_relay_session.dart';
import 'hermes_relay_session_ownership.dart';
import 'hermes_relay_session_lifecycle.dart';

export 'hermes_relay_session_lifecycle.dart' show hermesLiveSuspendedFor;

part 'hermes_relay_startup_retry.dart';
part 'hermes_relay_authority.dart';
part 'hermes_relay_management_operation.dart';

String get _configuredRelayUrl =>
    BackendBuildProfile.selected.hermesRelayOrigin ?? '';
String get _configuredHermesEnvironment =>
    BackendBuildProfile.selected.hermesEnvironment;

/// Whether this build may send and receive Hermes media.
///
/// Picking must have a native implementation. Production needs a valid relay
/// configuration, because the relay admits media per gateway by itself and
/// simply omits the capability when it cannot. Staging keeps its explicit
/// opt-in so a synthetic-media test build stays a deliberate choice.
bool hermesMediaAllowed({
  required bool stagingRequested,
  required bool canPick,
  required String environment,
  required String relayUrl,
  required bool storeBuild,
  BackendBuildProfile? profile,
}) {
  if (!canPick) return false;
  final relayConfigured =
      hermesRelayBaseUriFromRuntimeConfiguration(
        environment: environment,
        relayUrl: relayUrl,
        storeBuild: storeBuild,
        profile: profile,
      ) !=
      null;
  if (!relayConfigured) return false;
  return switch (environment) {
    'production' => true,
    'staging' => stagingRequested && !storeBuild,
    _ => false,
  };
}

final hermesMediaEnabledProvider = Provider<bool>(
  (ref) => hermesMediaAllowed(
    stagingRequested: const bool.fromEnvironment(
      'UNBOUND_HERMES_A3_SYNTHETIC_MEDIA',
    ),
    canPick: hermesMediaPickingSupportedOn(defaultTargetPlatform),
    environment: _configuredHermesEnvironment,
    relayUrl: _configuredRelayUrl,
    storeBuild: StoreConfig.isStoreVersion,
  ),
);

/// Non-secret relay endpoint. Any invalid mode and URL pair disables relay.
final hermesRelayBaseUriProvider = Provider<Uri?>((ref) {
  return hermesRelayBaseUriFromRuntimeConfiguration(
    environment: _configuredHermesEnvironment,
    relayUrl: _configuredRelayUrl,
    storeBuild: StoreConfig.isStoreVersion,
  );
});

Uri? hermesRelayBaseUriFromConfiguration(String value) =>
    parseHermesRelayBaseUri(value);

/// Accepts only a compiled environment paired with its exact pinned origin.
///
/// Null is the fail-closed result for both an intentional off build and every
/// invalid runtime configuration.
Uri? hermesRelayBaseUriFromRuntimeConfiguration({
  required String environment,
  required String relayUrl,
  required bool storeBuild,
  BackendBuildProfile? profile,
}) {
  final buildProfile = profile ?? BackendBuildProfile.selected;
  final selectedEnvironment = HermesBuildEnvironment.tryParse(environment);
  if (selectedEnvironment == null) return null;

  if (!buildProfile.isConfigured ||
      selectedEnvironment == HermesBuildEnvironment.off ||
      environment != buildProfile.hermesEnvironment ||
      (storeBuild && buildProfile.isInternalStaging)) {
    return null;
  }
  final expectedRelayOrigin = buildProfile.hermesRelayOrigin;
  if (expectedRelayOrigin == null ||
      environment == 'staging' && relayUrl.isEmpty ||
      relayUrl.isNotEmpty && relayUrl != expectedRelayOrigin) {
    return null;
  }
  relayUrl = expectedRelayOrigin;

  final parsed = parseHermesRelayBaseUri(relayUrl);
  if (parsed == null ||
      parsed.scheme != 'https' ||
      parsed.userInfo.isNotEmpty ||
      parsed.hasQuery ||
      parsed.hasFragment ||
      parsed.path.isNotEmpty ||
      parsed.toString() != relayUrl) {
    return null;
  }
  return parsed;
}

/// Neutral, device-local identity source. This value is never part of a
/// portable backup.
final hermesInstallationIdentityServiceProvider =
    Provider<InstallationIdentityService>((ref) {
      return InstallationIdentityService.shared;
    });

/// Stable installation UUID, or null when durable persistence is unavailable.
final hermesRelayLocalDeviceIdProvider = FutureProvider.autoDispose<String?>((
  ref,
) async {
  try {
    final identity = await ref
        .watch(hermesInstallationIdentityServiceProvider)
        .getOrCreate();
    return identity.canonicalUuid;
    // log-hygiene: ignore null is the fail-closed unavailable-device state consumed by the session provider
  } on Object {
    return null;
  }
});

/// One app-wide native Android bridge for FID changes and generic wake hints.
final hermesAndroidFcmBridgeProvider = Provider<HermesAndroidFcmBridge?>((ref) {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return null;

  final bridge = HermesAndroidFcmBridge();
  ref.onDispose(() => unawaited(bridge.dispose()));
  return bridge;
});

/// iOS owns one foreground native bridge; background schedule engines do not.
final hermesIosApnsBridgeProvider = Provider<HermesIosApnsBridge?>((ref) {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return null;
  final bridge = HermesIosApnsBridge();
  ref.onDispose(() => unawaited(bridge.dispose()));
  return bridge;
});

/// Current durable native admission, independently of relay discovery.
final hermesAdmittedPreviewOwnerProvider = StateProvider<HermesPreviewOwner?>(
  (_) => null,
);

bool _previewAdmissionMatches(
  Ref ref,
  LocalDataIdentity identity,
  LocalDataWorkAdmissionBarrier barrier,
  int generation,
  NotificationContentVisibility choice,
) {
  final partition = ref.read(localDataPartitionControllerProvider);
  final account = identity.userId;
  return partition.isReady &&
      partition.activeIdentity == identity &&
      ref.read(localDataPartitionAccessProvider) ==
          LocalDataPartitionAccess.ready &&
      ref.read(currentUserProvider)?.id == account &&
      (!ref.read(supabaseReadyProvider) ||
          ref.read(supabaseClientProvider).auth.currentUser?.id == account) &&
      barrier.isCurrentGeneration(identity, generation) &&
      ref.read(notificationContentVisibilityProvider) == choice;
}

/// App-wide privacy mirror; starts even when no authenticated relay exists.
final Provider<HermesPreviewRegistration?>
hermesPreviewRegistrationProvider = Provider<HermesPreviewRegistration?>((ref) {
  final bridge = ref.watch(hermesAndroidFcmBridgeProvider);
  final veto = ref.watch(hermesPreviewVetoProvider);
  if (bridge == null || veto == null) return null;
  final origin = ref.watch(hermesRelayBaseUriProvider);
  late Future<void> Function() reconcilePreview;
  final previews = HermesPreviewRegistration(
    bridge: bridge,
    receiptBound: true,
    reconcile: () => unawaited(reconcilePreview()),
    requireLegacy: (gateway) =>
        ref.read(hermesE2eGatewayStoreProvider).requireLegacy(gateway),
    relayOrigin: origin?.toString() ?? '',
    mint: (gatewayId, deviceId) {
      final relay = ref.read(hermesRelayClientProvider);
      if (relay is! HermesPreviewTransport) {
        throw StateError('preview transport unavailable');
      }
      return (relay as HermesPreviewTransport).mintPreviewCredential(
        gatewayId,
        deviceId,
      );
    },
  );
  ref.onDispose(previews.dispose);
  var reconciliation = 0;

  Future<void> reconcile({bool resumed = false}) async {
    final attempt = ++reconciliation;
    bool isCurrent() => ref.mounted && reconciliation == attempt;
    try {
      final choice = await ref
          .read(notificationContentVisibilityProvider.notifier)
          .current();
      if (!isCurrent()) return;
      final partition = ref.read(localDataPartitionControllerProvider);
      final access = ref.read(localDataPartitionAccessProvider);
      final account = ref.read(currentUserProvider)?.id;
      if (!partition.isReady ||
          access != LocalDataPartitionAccess.ready ||
          partition.activeIdentity.userId != account) {
        return;
      }
      final identity = partition.activeIdentity;
      final barrier = ref.read(localDataWorkAdmissionBarrierProvider);
      final generation = barrier.graphGeneration;
      bool canAdmit() =>
          isCurrent() &&
          _previewAdmissionMatches(ref, identity, barrier, generation, choice);
      if (resumed && account != null) bridge.rearmRetainedPreviewOwner(account);
      await veto.reconcile(
        savedOn: choice == NotificationContentVisibility.showContent,
        isCurrent: canAdmit,
        admit: (enabled, terminal, revision) async {
          bool canConsume() => canAdmit() && veto.isCurrentRevision(revision);
          final owner = await bridge.admitPreviewOwner(
            account: account,
            partition: (identity, generation, veto.cutoverSequence),
            enabled: enabled,
            terminal: terminal,
            revision: revision,
            isCurrent: canConsume,
          );
          if (owner == null || !canConsume()) return false;
          previews.setAccount(account);
          previews.setNativeOwner(owner);
          previews.setEnabled(enabled);
          ref.read(hermesAdmittedPreviewOwnerProvider.notifier).state = owner;
          return true;
        },
      );
    } on Object {
      AppLogger.instance.event(LogEvents.apiHermesPreviewDegraded);
    }
  }

  reconcilePreview = reconcile;
  void reconcileDetached() => unawaited(reconcile());

  var readyIdentity = ref
      .read(localDataPartitionControllerProvider)
      .activeIdentity;
  ref.listen(localDataPartitionControllerProvider, (_, next) {
    if (next.isReady && next.activeIdentity != readyIdentity) {
      readyIdentity = next.activeIdentity;
      veto.completedCutover();
    }
    reconcileDetached();
  });
  ref.listen(localDataPartitionAccessProvider, (_, _) => reconcileDetached());
  ref.listen(currentUserProvider.select((user) => user?.id), (prior, account) {
    previews.setAccount(account);
    if (account == null || prior != null && prior != account) {
      unawaited(bridge.clearPreviewCredential());
    }
    if (account != null) unawaited(bridge.setPreviewAccount(account));
    reconcileDetached();
  }, fireImmediately: true);
  ref.listen(notificationContentVisibilityProvider, (_, choice) {
    if (choice == NotificationContentVisibility.anonymous) {
      previews.setEnabled(false);
      unawaited(bridge.setPreviewEnabled(false, devicePreviewsEnabled: false));
      unawaited(bridge.clearPreviewCredential());
    }
    reconcileDetached();
  }, fireImmediately: true);

  final lifecycle = AppLifecycleListener(
    onResume: () => unawaited(reconcile(resumed: true)),
  );
  ref.onDispose(lifecycle.dispose);
  return previews;
});

/// Android's current FID and refresh callbacks enter the encrypted relay seam.
final hermesPushTokenSourceProvider = Provider<HermesPushTokenSource?>((ref) {
  final bridge = ref.watch(hermesAndroidFcmBridgeProvider);
  if (bridge != null) {
    return platformDistribution == 'foss'
        ? HermesPlatformPushTokenSource(platformPush)
        : HermesAndroidFcmPushTokenSource(bridge);
  }
  final apple = ref.watch(hermesIosApnsBridgeProvider);
  return apple == null ? null : HermesIosApnsPushTokenSource(apple);
});

final hermesRelayStartupRetryDelaysProvider = Provider<List<Duration>>(
  (ref) => const [
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
    Duration(seconds: 16),
    Duration(seconds: 30),
  ],
);

/// Sleeps between relay startup attempts. Tests replace it to observe the
/// backoff without real time.
final hermesRelayStartupRetryWaitProvider =
    Provider<Future<void> Function(Duration delay)>(
      (ref) =>
          (delay) => Future<void>.delayed(delay),
    );

final _hermesRelaySessionGenerationProvider =
    StateProvider<
      ({int revision, int reloadRevision, HermesSocketRetireCause cause})?
    >((ref) => null);

/// Restarts the live relay session with an explicit cause for its retirement.
/// A shell refresh preserves the last published session during replacement.
final Provider<void Function(HermesSocketRetireCause, {bool refresh})>
hermesRelaySessionRestartProvider = Provider((ref) {
  return (cause, {refresh = false}) {
    final generation = ref.read(_hermesRelaySessionGenerationProvider.notifier);
    final previous = generation.state;
    generation.state = (
      revision: (previous?.revision ?? 0) + 1,
      reloadRevision: (previous?.reloadRevision ?? 0) + (refresh ? 0 : 1),
      cause: cause,
    );
    if (refresh) ref.invalidate(hermesRelaySessionProvider);
  };
});
final _hermesManagementGenerationProvider = StateProvider<int>((ref) => 0);

final _hermesRelayAccountStateProvider = Provider<_HermesRelayAccountState>((
  ref,
) {
  ref.watch(currentUserProvider.select((user) => user?.id));
  return _HermesRelayAccountState(
    authority: ref.watch(hermesAccountAuthorityProvider),
    onManagementStateChanged: () {
      scheduleMicrotask(() {
        if (!ref.mounted) return;
        final generation = ref.read(
          _hermesManagementGenerationProvider.notifier,
        );
        generation.state++;
      });
    },
  );
});

/// Supplies fresh Supabase bearer state and partition ownership checks.
final class SupabaseHermesRelayAuthSession implements HermesRelayAuthSession {
  const SupabaseHermesRelayAuthSession({
    required SyncAuthService syncAuth,
    required SupabaseClient supabase,
    required SyncIdentityGuard identityGuard,
  }) : _syncAuth = syncAuth,
       _supabase = supabase,
       _identityGuard = identityGuard;

  final SyncAuthService _syncAuth;
  final SupabaseClient _supabase;
  final SyncIdentityGuard _identityGuard;

  @override
  Future<bool> ensureValidToken() => _syncAuth.ensureValidToken();

  @override
  String? currentAccessToken() => _supabase.auth.currentSession?.accessToken;

  @override
  void verifyIdentity() {
    _identityGuard.requireOwnedAuthenticatedPartition();
  }
}

final hermesRelayClientProvider = Provider<HermesRelayTransport?>((ref) {
  final baseUri = ref.watch(hermesRelayBaseUriProvider);
  if (baseUri == null || !ref.watch(supabaseReadyProvider)) return null;
  final currentUserId = ref.watch(
    currentUserProvider.select((user) => user?.id),
  );
  if (currentUserId == null) return null;

  final dio = Dio();
  // Ahead of the release logger: an offline relay is one transition plus a
  // bounded summary instead of one ERROR per attempt.
  dio.interceptors.add(HermesRelayRequestLogGate());
  ApiLoggingInterceptor.attachTo(dio);
  ref.onDispose(dio.close);
  final auth = SupabaseHermesRelayAuthSession(
    syncAuth: ref.watch(syncAuthProvider),
    supabase: ref.watch(supabaseClientProvider),
    identityGuard: ref.watch(syncIdentityGuardProvider),
  );
  final connector = HermesRelayConnector(origin: baseUri);
  ref.onDispose(connector.dispose);
  final grants = ref.watch(cloudGrantSessionProvider);
  return HermesRelayClient(
    baseUri: baseUri,
    dio: dio,
    auth: auth,
    connector: connector,
    chatNamingEnabled: () async {
      await ref.read(helperModelSettingsProvider.notifier).waitForLoad();
      return ref.read(helperModelSettingsProvider).chatNamingEnabled;
    },
    serviceGrant: () => grants.headers()['X-Unbound-Service-Grant'],
    requireLegacy: ref.watch(hermesE2eGatewayStoreProvider).requireLegacy,
  );
});

/// Management projection of the concrete relay client when available.
final hermesRelayManagementTransportProvider =
    Provider<HermesRelayManagementTransport?>((ref) {
      final relay = ref.watch(hermesRelayClientProvider);
      return relay is HermesRelayManagementTransport
          ? relay as HermesRelayManagementTransport
          : null;
    });

/// Current fail-closed setup access state.
final hermesManagementAccessProvider = Provider<HermesManagementAccess>((ref) {
  ref.watch(_hermesManagementGenerationProvider);
  final baseUri = ref.watch(hermesRelayBaseUriProvider);
  if (baseUri == null) return HermesManagementAccess.unconfigured;
  if (!ref.watch(supabaseReadyProvider)) {
    return HermesManagementAccess.backendUnavailable;
  }
  final currentUserId = ref.watch(
    currentUserProvider.select((user) => user?.id),
  );
  final identity = ref.watch(localDataIdentityProvider);
  if (currentUserId == null || !identity.isAuthenticated) {
    return HermesManagementAccess.signedOut;
  }
  final partition = ref.watch(localDataPartitionControllerProvider);
  final partitionAccess = ref.watch(localDataPartitionAccessProvider);
  if (partition.errorCode == AppErrorCode.remoteAccountDeletionPending) {
    return HermesManagementAccess.accountDeleting;
  }
  if (partition.status == LocalDataPartitionStatus.switching ||
      partitionAccess == LocalDataPartitionAccess.switching) {
    return HermesManagementAccess.partitionPreparing;
  }
  if (!partition.isReady ||
      partitionAccess == LocalDataPartitionAccess.error ||
      partition.activeIdentity != identity ||
      identity.userId != currentUserId) {
    return HermesManagementAccess.partitionBlocked;
  }
  final management = ref.watch(_hermesRelayAccountStateProvider).management;
  if (management.accountDeleting) {
    return HermesManagementAccess.accountDeleting;
  }
  if (management.isFenced) {
    return HermesManagementAccess.departureFenced;
  }
  if (ref.watch(networkStatusProvider) == NetworkStatus.offline) {
    return HermesManagementAccess.offline;
  }
  if (ref.watch(hermesRelayManagementTransportProvider) == null) {
    return HermesManagementAccess.backendUnavailable;
  }
  return HermesManagementAccess.ready;
});

/// Account-owned discovery; a session pass rewrites only the flags it named.
/// Never persist recipient readiness or infer it from a management observation.
final hermesDiscoveredGatewaysProvider =
    StateProvider<List<HermesRelayManagementGateway>>((ref) {
      ref.watch(currentUserProvider.select((user) => user?.id));
      ref.watch(localDataIdentityProvider);
      ref.watch(localDataPartitionAccessProvider);
      ref.watch(hermesRelayClientProvider);
      return const [];
    });

/// The agents each source's latest full relay list named in this partition:
/// a Settings refresh, or an applied session topology pass. A source is null
/// until it applied a full list. In memory only, never stored.
typedef HermesRelayNamedAgents = ({
  Set<String>? management,
  Set<String>? topology,
});

final hermesRelayObservationProvider =
    NotifierProvider<HermesRelayObservation, HermesRelayNamedAgents>(
      HermesRelayObservation.new,
    );

/// Records the agents each relay source's latest applied full list named.
final class HermesRelayObservation extends Notifier<HermesRelayNamedAgents> {
  // Every applied session pass publishes a new immutable set, including when
  // it names the same IDs again.
  Set<String>? _topologyAtManagementList;

  @override
  HermesRelayNamedAgents build() {
    // The same reset keys as discovery: a new partition starts unlisted.
    ref.watch(currentUserProvider.select((user) => user?.id));
    ref.watch(localDataIdentityProvider);
    ref.watch(localDataPartitionAccessProvider);
    ref.watch(hermesRelayClientProvider);
    _topologyAtManagementList = null;
    return (management: null, topology: null);
  }

  /// Names usable by device lists after accounting for a complete Settings list.
  HermesRelayNamedAgents deviceNames(HermesRelayNamedAgents observation) {
    final (:management, :topology) = observation;
    if (management != null &&
        topology != null &&
        identical(topology, _topologyAtManagementList)) {
      return (
        management: management,
        topology: topology.intersection(management),
      );
    }
    return observation;
  }

  /// A full Settings list named [ids], unreadable agents included.
  void markManagementListed(Set<String> ids) {
    final topology = state.topology;
    _topologyAtManagementList = topology;
    state = (management: Set.unmodifiable(ids), topology: topology);
  }

  /// The session applied a topology snapshot whose relay list named [ids].
  void markTopologyApplied(Set<String> ids) =>
      state = (management: state.management, topology: Set.unmodifiable(ids));
}

/// Confirmed removals outlive a screen and any later failed observation.
final hermesManagementAbsentGatewayIdsProvider = StateProvider<Set<String>>((
  ref,
) {
  ref.watch(currentUserProvider.select((user) => user?.id));
  ref.watch(localDataIdentityProvider);
  ref.watch(localDataPartitionAccessProvider);
  ref.watch(hermesRelayClientProvider);
  return const {};
});

/// Account-scoped management facade. Null means the relay client is absent.
final hermesManagementRemoteRepositoryProvider =
    Provider<HermesManagementRemoteRepository?>((ref) {
      final db = ref.watch(databaseProvider);
      final transport = ref.watch(hermesRelayManagementTransportProvider);
      if (transport == null) return null;
      final account = ref.watch(currentUserProvider.select((user) => user?.id));
      final identity = ref.watch(localDataIdentityProvider);
      final access = ref.watch(localDataPartitionAccessProvider);
      final client = ref.watch(hermesRelayClientProvider);
      final guard = ref.watch(syncIdentityGuardProvider);
      var active = true;
      ref.onDispose(() => active = false);
      bool isCurrentForDataWrites() =>
          active &&
          ref.mounted &&
          guard.permitsSync &&
          ref.read(currentUserProvider)?.id == account &&
          ref.read(localDataIdentityProvider) == identity &&
          ref.read(localDataPartitionAccessProvider) == access &&
          access == LocalDataPartitionAccess.ready &&
          identical(ref.read(hermesRelayClientProvider), client) &&
          identical(ref.read(databaseProvider), db);
      final accountState = ref.watch(_hermesRelayAccountStateProvider);
      final isCurrentForAuthorityFacts = ref.watch(
        _hermesRelayAuthorityFactsCurrentProvider,
      );
      final reobserve = ref.watch(_hermesRelayAuthorityReobservationProvider);
      return _HermesRelayManagementRepository(
        transport: transport,
        isCurrentForDataWrites: isCurrentForDataWrites,
        isCurrentForAuthorityFacts: isCurrentForAuthorityFacts,
        reobserveAuthority: reobserve,
        recoveryRepository: ref.watch(hermesRecoveryRepositoryProvider),
        identityGuard: ref.watch(syncIdentityGuardProvider),
        binding: ref.watch(_hermesRelayDepartureBindingProvider.future),
        accountState: accountState,
        onGatewayAbsent: (gatewayId) {
          if (!isCurrentForDataWrites()) return;
          final absent = ref.read(
            hermesManagementAbsentGatewayIdsProvider.notifier,
          );
          absent.state = Set.unmodifiable({...absent.state, gatewayId});
          final discovered = ref.read(
            hermesDiscoveredGatewaysProvider.notifier,
          );
          discovered.state = List.unmodifiable(
            discovered.state.where((gateway) => gateway.gatewayId != gatewayId),
          );
        },
        onDiscovery: (gateways, named) {
          if (isCurrentForDataWrites()) {
            final absent = ref.read(hermesManagementAbsentGatewayIdsProvider);
            ref
                .read(hermesDiscoveredGatewaysProvider.notifier)
                .state = List.unmodifiable(
              gateways.where((gateway) => !absent.contains(gateway.gatewayId)),
            );
            if (named != null) {
              ref
                  .read(hermesRelayObservationProvider.notifier)
                  .markManagementListed(named);
            }
            // An agent removed from this device is back once it connects.
            // The store's queue writes the clear, once, for this partition.
            final connected = [
              for (final gateway in gateways)
                if (gateway.connected) gateway.gatewayId,
            ];
            if (connected.isNotEmpty) {
              unawaited(
                ref
                    .read(hermesRemovedAgentsStoreProvider)
                    .clearReconnected(connected),
              );
            }
          }
        },
        onRuntimeSync: (status) {
          if (!ref.mounted) return;
          ref.read(hermesRuntimeSyncStatusProvider.notifier).record(status);
        },
        currentSession: () {
          if (!ref.exists(hermesRelaySessionProvider)) return null;
          return ref.read(hermesRelaySessionProvider).asData?.value;
        },
      );
    });

final _hermesRelayDepartureBindingProvider =
    FutureProvider<_HermesRelayDepartureBinding?>((ref) async {
      final relay = ref.watch(hermesRelayClientProvider);
      if (relay == null) return null;
      final currentUserId = ref.watch(
        currentUserProvider.select((user) => user?.id),
      );
      final identity = ref.watch(localDataIdentityProvider);
      final partition = ref.watch(localDataPartitionControllerProvider);
      final partitionAccess = ref.watch(localDataPartitionAccessProvider);
      if (currentUserId == null ||
          !identity.isAuthenticated ||
          identity.userId != currentUserId ||
          !partition.isReady ||
          partition.activeIdentity != identity ||
          partitionAccess != LocalDataPartitionAccess.ready) {
        return null;
      }
      final identityGuard = ref.watch(syncIdentityGuardProvider);
      final departureCoordinator = ref.watch(authDepartureCoordinatorProvider);
      final accountState = ref.watch(_hermesRelayAccountStateProvider);
      final binding = _HermesRelayDepartureBinding(
        relay: relay,
        identityGuard: identityGuard,
        localDeviceId: ref.watch(hermesRelayLocalDeviceIdProvider.future),
        departureCoordinator: departureCoordinator,
        accountState: accountState,
        previews: ref.watch(hermesPreviewRegistrationProvider),
        retainsIdentity: () =>
            ref.mounted &&
            ref.read(supabaseClientProvider).auth.currentUser?.id ==
                currentUserId &&
            ref.read(localDataIdentityProvider) == identity &&
            identical(
              ref.read(localDataPartitionControllerProvider),
              partition,
            ) &&
            ref.read(localDataPartitionAccessProvider) ==
                LocalDataPartitionAccess.ready,
        restartSession: (cause) {
          if (!ref.mounted) return;
          ref.read(hermesRelaySessionRestartProvider)(cause);
        },
      );
      ref.onDispose(binding.dispose);
      if (!await binding.waitUntilReadyForSession() || !ref.mounted) {
        return null;
      }
      return binding;
    });

/// Explicit user intent permits a transport attempt despite an advisory offline
/// snapshot. Reset with account ownership; passive offline departure stays local.
final hermesRelaySendRequestedProvider = StateProvider<bool>((ref) {
  ref.watch(localDataIdentityProvider);
  return false;
});

/// Started live relay session, or null while configuration/auth is unavailable.
final hermesRelaySessionProvider = FutureProvider.autoDispose<HermesRelaySession?>((
  ref,
) async {
  final previews = ref.watch(hermesPreviewRegistrationProvider);
  if (ref.watch(hermesRelayClientProvider) == null) return null;
  final encrypted = await ref.watch(hermesE2eGatewaysProvider.future);
  if (!ref.mounted) return null;
  final localRepository = ref.read(hermesMessengerConversationsProvider);
  if (localRepository != null) {
    localRepository.setE2eGateways(encrypted.keys.toSet());
  }
  HermesRelaySession? ownedSession;
  _listenForRelayPushVisibility(ref, () => ownedSession);
  // The owner also disposes on ordinary provider teardown.
  var retireCause = HermesSocketRetireCause.lifecycle;
  ref.listen(_hermesRelaySessionGenerationProvider, (_, next) {
    if (next != null) retireCause = next.cause;
  });
  ref.watch(
    _hermesRelaySessionGenerationProvider.select((g) => g?.reloadRevision ?? 0),
  );
  final mediaEnabled = ref.watch(hermesMediaEnabledProvider);
  final mediaVault = mediaEnabled ? ref.watch(hermesMediaVaultProvider) : null;
  final bindingFuture = ref.watch(_hermesRelayDepartureBindingProvider.future);
  // Expiring traffic evidence can leave a working route temporarily unknown.
  ref.listen(isOnlineProvider, (previous, next) {
    if (previous != next) retireCause = HermesSocketRetireCause.networkChange;
  });
  final isOnline = ref.watch(isOnlineProvider);
  final sendRequested =
      !isOnline && ref.watch(hermesRelaySendRequestedProvider);
  final repository = ref.watch(hermesMessengerRepositoryProvider);
  final pushTokenSource = ref.watch(hermesPushTokenSourceProvider);
  final retryDelays = ref.watch(hermesRelayStartupRetryDelaysProvider);
  final retryWait = ref.watch(hermesRelayStartupRetryWaitProvider);
  final transientStatusStore = ref.watch(hermesTransientStatusStoreProvider);
  final binding = await bindingFuture;
  if (!ref.mounted || binding == null) return null;

  if (retryDelays.isEmpty || retryDelays.any((delay) => delay.isNegative)) {
    throw StateError('invalid Hermes relay startup retry policy');
  }
  const startupFailure = HermesSocketRetireCause.error;
  final lifetime = _HermesRelayStartupLifetime();
  final startupRetry = binding.startupRetry;
  final sessionOwner = binding.enqueueSessionOwner();
  final lifecycle = listenToHermesRelaySessionLifecycle(
    currentSession: () => ownedSession,
    onResumed: () {
      // A full agent stays full however often this provider rebuilds; only
      // returning to the app or an account change checks it again.
      if (startupRetry.releaseQuotaHold() && ref.mounted) {
        ref.invalidateSelf();
      }
    },
  );
  ref.onDispose(lifecycle.dispose);
  ref.onDispose(() {
    lifetime.dispose();
    unawaited(sessionOwner.dispose(cause: retireCause));
  });

  bool canStart() {
    if (!ref.mounted || lifetime.isDisposed || binding.departure.isFenced) {
      return false;
    }
    try {
      binding.identityGuard.requireOwnedAuthenticatedPartition();
      return true;
      // log-hygiene: ignore partition loss is the expected disabled-session state returned to Riverpod
    } on SyncOwnershipException {
      return false;
    }
  }

  if (!await sessionOwner.acquire(canStart)) return null;
  if (!canStart()) {
    await sessionOwner.dispose(cause: retireCause);
    return null;
  }
  if (!isOnline && !sendRequested) {
    try {
      await repository.recoverInterruptedOutbox();
      if (!canStart()) return null;
    } finally {
      await sessionOwner.dispose(cause: retireCause);
    }
    return null;
  }

  final quotaHold = startupRetry.quotaHold;
  if (quotaHold != null) {
    await sessionOwner.dispose(cause: startupFailure);
    throw quotaHold;
  }
  final throttleRemaining = startupRetry.throttleRemaining;
  if (throttleRemaining > Duration.zero &&
      (!await lifetime.wait(throttleRemaining, retryWait) ||
          binding.departure.isFenced)) {
    await sessionOwner.dispose(cause: retireCause);
    return null;
  }
  while (ref.mounted && !lifetime.isDisposed && !binding.departure.isFenced) {
    try {
      binding.identityGuard.requireOwnedAuthenticatedPartition();
      // log-hygiene: ignore partition loss is the expected disabled-session state returned to Riverpod
    } on SyncOwnershipException {
      await sessionOwner.dispose(cause: startupFailure);
      return null;
    }
    final session = HermesRelaySession(
      repository: repository,
      relay: binding.relay,
      identityGuard: binding.identityGuard,
      accountAuthority: binding.accountAuthority,
      mediaVault: mediaVault,
      acceptedCapabilities: {
        ...hermesRelaySupportedCapabilities,
        if (mediaEnabled && mediaVault != null)
          HermesRelayProtocolCapability.privateMedia,
      },
      onAuthorizationRejected: binding.fenceAuthorizationFailure,
      onAccountDeleting: binding.observeAccountDeleting,
      transientStatusSink: transientStatusStore,
      onRegistrationChanged: previews?.registrationCallback(),
      signals: _sessionSignals(ref, binding),
    );
    session.setLiveSuspended(
      hermesLiveSuspendedFor(WidgetsBinding.instance.lifecycleState),
      lifecycleState: WidgetsBinding.instance.lifecycleState?.name,
    );
    ownedSession = session;
    if (!binding.ownSession(sessionOwner, session)) {
      ownedSession = null;
      await session.dispose(cause: retireCause);
      await sessionOwner.dispose(cause: retireCause);
      return null;
    }
    try {
      await session.start(
        localDeviceId: binding.localDeviceId,
        pushTokenSource: pushTokenSource,
      );
      // log-hygiene: ignore partition loss is handled by cleanup and the provider's null disabled state
    } on SyncOwnershipException {
      await sessionOwner.disposeSession(session, cause: startupFailure);
      if (identical(ownedSession, session)) ownedSession = null;
      await sessionOwner.dispose(cause: retireCause);
      return null;
    } on Object catch (error) {
      await sessionOwner.disposeSession(session, cause: startupFailure);
      if (identical(ownedSession, session)) ownedSession = null;
      if (!_isRetryableRelayStartupError(error)) {
        if (error is HermesRelayTransportException && error.isCountQuota) {
          startupRetry.holdQuota(error);
        }
        await sessionOwner.dispose(cause: retireCause);
        rethrow;
      }
      if (!ref.mounted || lifetime.isDisposed || binding.departure.isFenced) {
        await sessionOwner.dispose(cause: retireCause);
        return null;
      }
      final delay = startupRetry.scheduleRetry(error, retryDelays);
      if (!await lifetime.wait(delay, retryWait)) {
        await sessionOwner.dispose(cause: retireCause);
        return null;
      }
      if (binding.departure.isFenced) {
        await sessionOwner.dispose(cause: retireCause);
        return null;
      }
      continue;
    }
    if (!ref.mounted || lifetime.isDisposed || binding.departure.isFenced) {
      await sessionOwner.dispose(cause: retireCause);
      if (identical(ownedSession, session)) ownedSession = null;
      return null;
    }
    startupRetry.recordStarted();
    return session;
  }
  await sessionOwner.dispose(cause: retireCause);
  return null;
}, retry: (retryCount, error) => null);

HermesRelaySessionSignals _sessionSignals(
  Ref ref,
  _HermesRelayDepartureBinding binding,
) => (
  topologyApplied: (named, connected) =>
      _recordSessionSignal(ref, binding, (named: named, connected: connected)),
  synchronized: () => _recordSessionSignal(ref, binding),
);

/// An applied topology [pass] refreshes the agent list and the connection
/// flags of the agents it named. A finished session sync (start, home shell,
/// push, background send or Settings; [pass] null) clears a pending-sync
/// banner. A retired owner's session records nothing.
void _recordSessionSignal(
  Ref ref,
  _HermesRelayDepartureBinding binding, [
  ({Set<String> named, Set<String> connected})? pass,
]) {
  if (!ref.mounted || binding.departure.isFenced) return;
  try {
    binding.identityGuard.requireOwnedAuthenticatedPartition();
    // log-hygiene: ignore a sync from a retired owner has nothing to report
  } on SyncOwnershipException {
    return;
  }
  if (pass case (:final named, :final connected)) {
    ref
        .read(hermesRelayObservationProvider.notifier)
        .markTopologyApplied(named);
    // The latest list decides, Settings or session.
    final discovered = ref.read(hermesDiscoveredGatewaysProvider.notifier);
    final flagged = hermesGatewaysWithSessionFlags(
      discovered.state,
      named,
      connected,
    );
    if (flagged != null) discovered.state = flagged;
    final removed = ref.read(hermesRemovedAgentsStoreProvider);
    if (connected.isNotEmpty) unawaited(removed.clearReconnected(connected));
    return;
  }
  ref
      .read(hermesRuntimeSyncStatusProvider.notifier)
      .record(HermesRuntimeSyncStatus.synchronized);
}

void _listenForRelayPushVisibility(
  Ref ref,
  HermesRelaySession? Function() currentSession,
) {
  // Push may be registered while start() still awaits catch-up/outbox work,
  // before this FutureProvider has a published value.
  ref.listen(notificationContentVisibilityProvider, (previous, choice) {
    if (previous == NotificationContentVisibility.showContent &&
        choice == NotificationContentVisibility.anonymous) {
      currentSession()?.refreshPushRegistration();
    }
  });
}

/// User actions backed only by a relay session that has already become ready.
final hermesRelayInteractionsProvider = Provider<HermesInteractiveMessenger>((
  ref,
) {
  return HermesRelayInteractions(
    currentSession: () {
      if (!ref.exists(hermesRelaySessionProvider)) return null;
      return ref.read(hermesRelaySessionProvider).asData?.value;
    },
  );
});

final class _HermesRelayAccountState {
  _HermesRelayAccountState({
    required this.authority,
    required void Function() onManagementStateChanged,
  }) : management = _HermesManagementOperationRegistry(
         onStateChanged: onManagementStateChanged,
       );

  final HermesAccountAuthority authority;
  final departure = HermesPushRegistrationDepartureState();
  final sessions = HermesRelaySessionOwnership();
  final startupRetry = _HermesRelayStartupRetry();
  final _HermesManagementOperationRegistry management;
  Future<void>? _terminalSessionDrain;

  void fence() {
    departure.fence();
    management.fence();
  }

  Future<void> markAccountDeleting() {
    authority.observeTerminalAccount();
    if (!management.accountDeleting) {
      departure.fence();
      management.markAccountDeleting();
      _terminalSessionDrain = sessions.stopAndDrain(
        cause: HermesSocketRetireCause.other,
      );
    }
    return _terminalSessionDrain ?? Future<void>.value();
  }

  void fenceAuthorizationFailure() {
    authority.observeRemoteAuthorizationRejection();
    fence();
  }

  Future<void> stopAndDrainSessions() async {
    await Future.wait([
      ?_terminalSessionDrain,
      sessions.stopAndDrain(cause: HermesSocketRetireCause.lifecycle),
    ]);
  }
}

final class _HermesRelayDepartureBinding {
  _HermesRelayDepartureBinding({
    required this.relay,
    required this.identityGuard,
    required Future<String?> localDeviceId,
    required AuthDepartureCoordinator departureCoordinator,
    required _HermesRelayAccountState accountState,
    required this.previews,
    required bool Function() retainsIdentity,
    required void Function(HermesSocketRetireCause) restartSession,
  }) : _departureCoordinator = departureCoordinator,
       _accountState = accountState,
       _restartSession = restartSession {
    _initialization = _initialize(localDeviceId);
    final bindingReady = departureCoordinator.bind(
      owner: _departureOwner,
      preparationScope: _departureState,
      prepare: prepare,
      resume: resume,
      fence: _departureState.fence,
      captureLocalRelease: () => _captureLocalRelease(retainsIdentity),
    );
    _ready = Future.wait([_initialization, bindingReady]);
  }

  final HermesRelayTransport relay;
  final HermesPreviewRegistration? previews;
  final SyncIdentityGuard identityGuard;
  final AuthDepartureCoordinator _departureCoordinator;
  final _HermesRelayAccountState _accountState;
  final void Function(HermesSocketRetireCause) _restartSession;
  final Object _departureOwner = Object();
  late final Future<void> _initialization;
  late final Future<void> _ready;
  late final String localDeviceId;
  late final HermesPushRegistrationDeparture departure;

  _HermesRelayAccountState get _departureState => _accountState;
  HermesAccountAuthority get accountAuthority => _accountState.authority;
  _HermesRelayStartupRetry get startupRetry => _accountState.startupRetry;

  AuthDepartureLocalRelease? _captureLocalRelease(
    bool Function() retainsIdentity,
  ) {
    if (_accountState.departure.isFenced || _accountState.management.isFenced) {
      return null;
    }
    return () {
      if (!retainsIdentity()) {
        return AuthDepartureLocalReleaseDecision.retainedIdentityChanged;
      }
      if (accountAuthority.terminal ||
          _accountState.management.accountDeleting) {
        return AuthDepartureLocalReleaseDecision.terminalAccount;
      }
      if (accountAuthority.authorizationRejected) {
        return AuthDepartureLocalReleaseDecision.authorizationRejected;
      }
      _accountState.management.rearm();
      _accountState.departure.releaseFailedDeparture();
      return AuthDepartureLocalReleaseDecision.releasedRelayOnly;
    };
  }

  Future<void> _initialize(Future<String?> localDeviceIdFuture) async {
    final deviceId = await localDeviceIdFuture;
    if (deviceId == null) {
      throw StateError('Hermes installation identity is unavailable');
    }
    identityGuard.requireOwnedAuthenticatedPartition();
    localDeviceId = deviceId;
    departure = HermesPushRegistrationDeparture(
      stopAndDrainLiveSession: _stopAndDrainLiveSessions,
      state: _departureState.departure,
    );
  }

  Future<bool> waitUntilReadyForSession() async {
    try {
      await _ready;
      return true;
      // log-hygiene: ignore binding initialization failure becomes the fail-closed null session state
    } on Object {
      return false;
    }
  }

  Future<void> prepare() {
    _departureState.fence();
    return _prepare();
  }

  Future<void> _prepare() async {
    await _initialization;
    await _stopAndDrainLiveSessions();
    if (_accountState.management.accountDeleting) {
      await disconnectHermesPlatformPush();
      return;
    }
    await departure.prepare();
    await disconnectHermesPlatformPush();
  }

  Future<void> resume() async {
    await _initialization;
    if (_accountState.management.accountDeleting) {
      throw StateError('Hermes account deletion cannot be rearmed');
    }
    departure.rearm(
      notifyResumed: () {
        try {
          _accountState.management.rearm();
          _restartSession(HermesSocketRetireCause.lifecycle);
        } on Object {
          _accountState.management.fence();
          rethrow;
        }
      },
    );
  }

  void fenceAuthorizationFailure() {
    _departureState.fenceAuthorizationFailure();
    try {
      identityGuard.requireOwnedAuthenticatedPartition();
      // log-hygiene: ignore a stale binding records only its captured account fact
    } on SyncOwnershipException {
      return;
    }
    _restartSession(HermesSocketRetireCause.error);
  }

  void observeAccountDeleting() {
    unawaited(_accountState.markAccountDeleting());
  }

  HermesRelaySessionOwner enqueueSessionOwner() =>
      _accountState.sessions.enqueue();

  bool ownSession(HermesRelaySessionOwner owner, HermesRelaySession session) =>
      owner.attach(session);

  Future<void> _stopAndDrainLiveSessions() => Future.wait([
    _accountState.stopAndDrainSessions(),
    _accountState.management.drain(),
  ]);

  void dispose() {
    _departureCoordinator.unbind(_departureOwner);
  }
}

final class _HermesManagementOperationRegistry {
  _HermesManagementOperationRegistry({required this.onStateChanged});

  final void Function() onStateChanged;
  final Set<_HermesManagementOperationRegistration> _operations = {};
  bool _isFenced = false;
  bool _accountDeleting = false;
  Completer<void>? _idle;

  bool get isFenced => _isFenced;
  bool get accountDeleting => _accountDeleting;

  _HermesManagementOperationRegistration begin() {
    verifyAdmission();
    late final _HermesManagementOperationRegistration registration;
    registration = _HermesManagementOperationRegistration(
      onReleased: () => _release(registration),
    );
    _operations.add(registration);
    return registration;
  }

  void verifyAdmission() {
    verifyNotTerminal();
    if (_isFenced) {
      throw const HermesManagementRepositoryException(
        HermesManagementRepositoryFailure.departureFenced,
      );
    }
  }

  void verifyNotTerminal() {
    if (_accountDeleting) {
      throw const HermesManagementRepositoryException(
        HermesManagementRepositoryFailure.accountDeleting,
      );
    }
  }

  void fence() {
    if (_isFenced) return;
    _isFenced = true;
    onStateChanged();
  }

  void markAccountDeleting() {
    if (_accountDeleting) return;
    _accountDeleting = true;
    _isFenced = true;
    onStateChanged();
  }

  Future<void> drain() {
    if (_operations.isEmpty) return Future<void>.value();
    return (_idle ??= Completer<void>()).future;
  }

  void rearm() {
    if (_operations.isNotEmpty) {
      throw StateError('Hermes management work has not drained');
    }
    if (_accountDeleting) {
      throw StateError('Hermes account deletion cannot be rearmed');
    }
    _isFenced = false;
    onStateChanged();
  }

  void _release(_HermesManagementOperationRegistration registration) {
    if (!_operations.remove(registration)) return;
    if (_operations.isNotEmpty) return;
    _idle?.complete();
    _idle = null;
  }
}

final class _HermesManagementOperationRegistration {
  _HermesManagementOperationRegistration({required this.onReleased});

  final void Function() onReleased;
  bool _released = false;

  void release() {
    if (_released) return;
    _released = true;
    onReleased();
  }
}

HermesRemoteManagementChannel _remoteChannel(
  HermesRelayManagementChannel channel,
) => HermesRemoteManagementChannel(
  gatewayId: channel.gatewayId,
  channelId: channel.channelId,
  displayName: channel.displayName,
  archived: channel.archived,
  home: channel.home,
  createdAt: channel.createdAt,
);

Object? _remoteManagementResponse(Object? response) => switch (response) {
  HermesRelayManagementChannel channel => _remoteChannel(channel),
  HermesRelayEnrollmentCode code => HermesRemoteEnrollmentCode(
    code: code.code,
    expiresAt: code.expiresAt,
  ),
  _ => response,
};
