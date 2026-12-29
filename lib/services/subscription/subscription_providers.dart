// SPDX-License-Identifier: MIT
import '../../core/network/http_client_factory.dart';
import '../../core/config/backend_build_profile.dart';
import '../../core/errors/exceptions.dart';

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/config/agent_test_config.dart';
import '../../core/config/app_config.dart';
import '../../core/config/platform_ui.dart';
import '../../core/config/supabase_providers.dart';
import '../../core/database/database_provider.dart';
import '../local_data/legacy_guest_workspace_service.dart';
import '../logging/app_logger.dart';
import '../logging/failure_diagnostics.dart';
import '../sync/sync_providers.dart' show syncAuthProvider;
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../cloud/cloud_grant_providers.dart';
import 'debug_pro_service.dart';
import 'desktop_subscription_service.dart';
import 'device_management_service.dart';
import 'downgrade_handler.dart';
import 'entitlement_clock.dart';
import 'premium_features.dart';
import 'revenuecat_service.dart';
import 'subscription_status.dart';
import 'subscription_sync_service.dart';
import 'upgrade_nudge_service.dart';

/// Provider for desktop subscription service (Windows/Linux).
/// Uses RevenueCat REST API + Stripe Web Billing instead of SDK.
///
/// Defense-in-depth: throws if invoked on an Apple platform. Stripe Web
/// Billing is a non-IAP payment path and must never run on iOS or in the
/// macOS App Store build (App Store guideline 3.1.1).
final desktopSubscriptionServiceProvider = Provider<DesktopSubscriptionService>(
  (ref) {
    if (AppConfig.kIsApplePureByok) {
      throw StateError(
        'Desktop subscription service unreachable on Apple platforms '
        '(pure BYOK build)',
      );
    }
    final service = DesktopSubscriptionService(
      httpClientFactory: ref.watch(httpClientFactoryProvider),
    );
    ref.onDispose(() => service.dispose());
    return service;
  },
);

/// Provider for RevenueCat service
/// Initializes on first access and maintains connection throughout app lifecycle
final revenueCatServiceProvider = Provider<RevenueCatService>((ref) {
  final supabase = ref.watch(supabaseClientProvider);
  final service = RevenueCatService(
    supabase,
    onPurchaseOrRestore: () async {
      if (ref.mounted) {
        await ref.read(cloudGrantSessionProvider).refreshAfterStoreChange();
      }
    },
  );

  // Initialize RevenueCat asynchronously
  if (AppConfig.kRevenueCatEnabled) {
    Future.microtask(() async {
      await service.initialize();
    });
  }

  ref.onDispose(() => service.dispose());
  return service;
});

/// Provider for subscription sync service
final subscriptionSyncServiceProvider = Provider<SubscriptionSyncService>((
  ref,
) {
  final supabase = ref.watch(supabaseClientProvider);
  final db = ref.watch(databaseProvider);
  final entitlementClock = ref.watch(monotonicEntitlementClockProvider);
  final service = SubscriptionSyncService(
    supabase,
    db,
    entitlementClock: entitlementClock,
    accountDeletionPending: () =>
        ref.mounted &&
        ref.exists(syncAuthProvider) &&
        ref.read(syncAuthProvider).isAccountDeletionPending,
  );

  // Subscribe to realtime updates
  Future.microtask(() async {
    await service.subscribeToRealtimeUpdates();
  });

  ref.onDispose(() => service.dispose());
  return service;
});

enum _SubscriptionSource { server, store }

class _SubscriptionSourceUpdate {
  final _SubscriptionSource source;
  final SubscriptionStatus? status;

  const _SubscriptionSourceUpdate.status(this.source, this.status);
  const _SubscriptionSourceUpdate.failure(this.source) : status = null;

  bool get failed => status == null;
}

class _SubscriptionSourceState {
  final String? expectedUserId;
  SubscriptionStatus? cachedStatus;
  SubscriptionStatus? serverStatus;
  SubscriptionStatus? storeStatus;

  _SubscriptionSourceState({required this.expectedUserId});

  void acceptCached(SubscriptionStatus status) {
    cachedStatus = status;
  }

  void acceptServer(SubscriptionStatus status) {
    serverStatus =
        (status.verification == EntitlementVerification.server ||
                status.verification == EntitlementVerification.serverBilling) &&
            expectedUserId != null &&
            status.userId == expectedUserId
        ? status
        : null;
  }

  bool acceptStore(SubscriptionStatus status) {
    final identityMatches = expectedUserId == null
        ? status.userId == null
        : status.userId == expectedUserId;
    storeStatus =
        status.verification == EntitlementVerification.store && identityMatches
        ? status
        : null;
    return storeStatus != null;
  }

  void clear(_SubscriptionSource source) {
    switch (source) {
      case _SubscriptionSource.server:
        serverStatus = null;
      case _SubscriptionSource.store:
        storeStatus = null;
    }
  }

  SubscriptionStatus resolve(DateTime now) {
    return SubscriptionEntitlementReconciler.reconcileAt(
      serverStatus: serverStatus,
      storeStatus: storeStatus,
      cachedStatus: cachedStatus,
      expectedUserId: expectedUserId,
      now: now,
    );
  }
}

void _reportSubscriptionSourceError(_SubscriptionSource source, Object error) {
  AppLogger.instance.event(
    LogEvents.subscriptionSourceDegraded,
    fields: {'source': LogValue.name(source)},
    error: error,
  );
}

/// Stream provider for the one reconciled subscription status used by all
/// entitlement consumers. Cached or single-source negatives remain unverified;
/// destructive downgrade work waits for fresh server + store agreement.
final subscriptionStatusProvider = StreamProvider<SubscriptionStatus>((ref) {
  if ((!AppConfig.kRevenueCatEnabled && !AppConfig.kIsFoss) ||
      (AppConfig.kIsFoss && !BackendBuildProfile.selected.isConfigured)) {
    return Stream.value(SubscriptionStatus.free());
  }
  final syncService = ref.watch(subscriptionSyncServiceProvider);
  final now = ref.watch(entitlementNowProvider);
  final expectedUserId = ref.watch(currentUserProvider)?.id;

  // Apple pure BYOK builds (iOS + macOS) never touch the Stripe/REST desktop
  // path — macOS uses the RevenueCat SDK branch below for the Tip Jar.
  if (PlatformUI.isDesktop &&
      !AppConfig.kIsApplePureByok &&
      !AppConfig.kIsFoss) {
    final desktopService = ref.watch(desktopSubscriptionServiceProvider);

    Stream<SubscriptionStatus> desktopStatusStream() async* {
      final sources = _SubscriptionSourceState(expectedUserId: expectedUserId);
      final updates = StreamController<_SubscriptionSourceUpdate>();
      final serverSubscription = syncService.statusStream.listen(
        (status) => updates.add(
          _SubscriptionSourceUpdate.status(_SubscriptionSource.server, status),
        ),
        onError: (Object error, StackTrace stackTrace) {
          _reportSubscriptionSourceError(_SubscriptionSource.server, error);
          updates.add(
            const _SubscriptionSourceUpdate.failure(_SubscriptionSource.server),
          );
        },
      );

      Future<bool> refreshStoreStatus() async {
        if (expectedUserId == null || !desktopService.isConfigured) {
          sources.clear(_SubscriptionSource.store);
          return false;
        }
        final refreshed = await desktopService.checkEntitlement(expectedUserId);
        return sources.acceptStore(refreshed);
      }

      try {
        sources.acceptCached(await syncService.getCachedStatus());
        yield sources.resolve(now());

        sources.acceptServer(await syncService.syncStatus());
        final hadFreshStore = await refreshStoreStatus();
        final startupStatus = sources.resolve(now());
        yield startupStatus;
        if (hadFreshStore) {
          await syncService.writeStatus(startupStatus);
        }

        await for (final update in updates.stream) {
          if (update.failed) {
            sources.clear(update.source);
          } else {
            sources.acceptServer(update.status!);
          }
          if (expectedUserId != null && desktopService.isConfigured) {
            await refreshStoreStatus();
          }
          yield sources.resolve(now());
        }
      } finally {
        await serverSubscription.cancel();
        await updates.close();
      }
    }

    return desktopStatusStream();
  }

  // Unsupported billing is no evidence about the signed-in hosted account.
  final revenueCat = AppConfig.kIsFoss
      ? null
      : ref.watch(revenueCatServiceProvider);

  Stream<SubscriptionStatus> mobileStatusStream() async* {
    final sources = _SubscriptionSourceState(expectedUserId: expectedUserId);
    final updates = StreamController<_SubscriptionSourceUpdate>();
    final serverSubscription = syncService.statusStream.listen(
      (status) => updates.add(
        _SubscriptionSourceUpdate.status(_SubscriptionSource.server, status),
      ),
      onError: (Object error, StackTrace stackTrace) {
        _reportSubscriptionSourceError(_SubscriptionSource.server, error);
        updates.add(
          const _SubscriptionSourceUpdate.failure(_SubscriptionSource.server),
        );
      },
    );
    final storeSubscription = revenueCat?.statusStream.listen(
      (status) => updates.add(
        _SubscriptionSourceUpdate.status(_SubscriptionSource.store, status),
      ),
      onError: (Object error, StackTrace stackTrace) {
        _reportSubscriptionSourceError(_SubscriptionSource.store, error);
        updates.add(
          const _SubscriptionSourceUpdate.failure(_SubscriptionSource.store),
        );
      },
    );

    try {
      sources.acceptCached(await syncService.getCachedStatus());
      yield sources.resolve(now());

      sources.acceptServer(await syncService.syncStatus());
      if (revenueCat != null) sources.acceptStore(revenueCat.currentStatus);
      yield sources.resolve(now());

      await for (final update in updates.stream) {
        if (update.failed) {
          sources.clear(update.source);
        } else if (update.source == _SubscriptionSource.store) {
          sources.acceptStore(update.status!);
        } else {
          sources.acceptServer(update.status!);
        }
        final resolved = sources.resolve(now());
        yield resolved;
        if (!update.failed &&
            update.source == _SubscriptionSource.store &&
            sources.storeStatus != null) {
          unawaited(
            syncService.writeStatus(resolved).catchError((
              Object error,
              StackTrace stackTrace,
            ) {
              AppLogger.instance.event(
                diagnosedFailureIsTimedOut(error)
                    ? LogEvents.subscriptionServerRefreshTimedOut
                    : diagnosedFailureIsCancelled(error)
                    ? LogEvents.subscriptionServerRefreshCancelled
                    : LogEvents.subscriptionServerRefreshFailed,
                fields: {
                  ...failureReasonFields(
                    error,
                    fallbackCode: AppErrorCode.subscriptionServerRefreshFailed,
                  ),
                  'phase': LogValue.token('store_reconciliation_write'),
                },
                error: error,
                stackTrace: stackTrace,
              );
            }),
          );
        }
      }
    } finally {
      await serverSubscription.cancel();
      await storeSubscription?.cancel();
      await updates.close();
    }
  }

  return mobileStatusStream();
});

Future<void> _handleSubscriptionAuthChange(
  AuthState authState,
  Future<void> revenueCatTransition,
  SubscriptionSyncService syncService, {
  required DeviceManagementService deviceManagementService,
}) async {
  if (authState.event == AuthChangeEvent.signedOut) {
    await syncService.unsubscribeFromRealtimeUpdates();
    // Persisted cache erasure belongs to the outgoing partition's quiescent
    // close boundary. This SDK notification may arrive after that owner closes.
    await revenueCatTransition;
  } else {
    await revenueCatTransition;
    if (authState.session != null) {
      await syncService.subscribeToRealtimeUpdates();
      try {
        // Reporting is intentionally best-effort: a failed registration must
        // never block the signed-in subscription setup.
        await deviceManagementService.registerDevice();
      } catch (error) {
        final diagnostic = FailureDiagnostic.subscription(
          error,
          fallbackCode: AppErrorCode.subscriptionDeviceRegistrationFailed,
        );
        AppLogger.instance.event(
          diagnostic.deviceRegistrationEvent,
          fields: diagnostic.fields,
          error: error,
        );
      }
    }
  }
}

/// Keeps RevenueCat identity, subscription realtime, and provider state aligned
/// with explicit Supabase auth transitions.
final subscriptionAuthLifecycleProvider = Provider<void>((ref) {
  if (!AppConfig.kRevenueCatEnabled && !AppConfig.kIsFoss) return;
  if (!ref.watch(supabaseReadyProvider)) return;

  final revenueCat = AppConfig.kIsFoss
      ? null
      : ref.watch(revenueCatServiceProvider);
  final syncService = ref.watch(subscriptionSyncServiceProvider);
  final deviceManagementService = ref.watch(deviceManagementServiceProvider);
  var hasHandledAuthState = false;
  String? activeUserId;
  Future<void> lifecycleTransition = Future<void>.value();

  ref.listen<AsyncValue<AuthState>>(supabaseAuthStateProvider, (
    previous,
    current,
  ) {
    current.whenData((authState) {
      final nextUserId = authState.session?.user.id;
      final identityChanged =
          !hasHandledAuthState ||
          nextUserId != activeUserId ||
          authState.event == AuthChangeEvent.signedOut;
      hasHandledAuthState = true;
      activeUserId = nextUserId;
      if (!identityChanged) return;

      revenueCat?.prepareForAuthStateChange(authState);
      final revenueCatTransition =
          revenueCat?.onAuthStateChange(authState) ?? Future<void>.value();
      ref.invalidate(subscriptionStatusProvider);
      ref.invalidate(cachedSubscriptionProvider);
      final previousTransition = lifecycleTransition;
      lifecycleTransition = () async {
        try {
          await previousTransition;
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.subscriptionAuthWorkDegraded,
            fields: {'phase': LogValue.token('previous')},
            error: error,
          );
        }
        try {
          await _handleSubscriptionAuthChange(
            authState,
            revenueCatTransition,
            syncService,
            deviceManagementService: deviceManagementService,
          );
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.subscriptionAuthWorkDegraded,
            fields: {'phase': LogValue.token('current')},
            error: error,
          );
        }
      }();
    });
  }, fireImmediately: true);
});

/// Simple boolean provider for Pro status (optimized for frequent checks)
/// NOTE: This checks raw subscription status. For feature gating, use
/// [effectiveProProvider] which also considers grace periods and debug
/// overrides.
final isProProvider = Provider<bool>((ref) {
  final statusAsync = ref.watch(subscriptionStatusProvider);

  return statusAsync.whenOrNull(data: (status) => status.isPro) ?? false;
});

// ============ Debug Pro Override Providers ============

/// Provider for debug Pro service (5 taps on version = 7-day Pro)
final debugProServiceProvider = Provider<DebugProService>((ref) {
  return DebugProService(enabled: ref.watch(isDebugBuildProvider));
});

/// Provider that checks if debug Pro override is active.
/// This is a FutureProvider that can be refreshed to re-check status.
final debugProActiveProvider = FutureProvider<bool>((ref) async {
  final service = ref.watch(debugProServiceProvider);
  return service.hasDebugPro();
});

/// Provider for debug Pro expiration date
final debugProExpirationProvider = FutureProvider<DateTime?>((ref) async {
  final service = ref.watch(debugProServiceProvider);
  return service.getDebugProExpiration();
});

/// Whether this is a debug build. A seam so the release-build gating path
/// (where [kDebugMode] is false) can be exercised in tests.
final isDebugBuildProvider = Provider<bool>((_) => kDebugMode);

/// Whether the local debug Pro override may affect effective entitlements.
/// Release/profile builds must never honor locally stored grants.
final debugProHonoredProvider = Provider<bool>((ref) {
  return kDebugMode && ref.watch(isDebugBuildProvider);
});

// ============ Entitlement Clock Providers ============

/// Injectable wall clock for entitlement calculations.
final entitlementNowProvider = Provider<DateTime Function()>((ref) {
  return DateTime.now;
});

final monotonicEntitlementClockProvider = Provider<MonotonicEntitlementClock>((
  ref,
) {
  return MonotonicEntitlementClock(
    wallNow: ref.watch(entitlementNowProvider),
    preferences: ref.watch(legacyGuestWorkspacePreferencesProvider),
  );
});

final _entitlementClockTickProvider =
    NotifierProvider<_EntitlementClockTickNotifier, int>(
      _EntitlementClockTickNotifier.new,
    );

/// Mutable state with the existing identity-based notification contract.
class _EntitlementClockTickNotifier extends Notifier<int> {
  @override
  int build() => 0;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  int get state => super.state;

  @override
  set state(int value) => super.state = value;

  @override
  bool updateShouldNotify(int previous, int next) => !identical(previous, next);
}

/// Current entitlement time plus a timer for the next known expiry boundary.
///
/// Providers that depend on wall-clock entitlement state watch this provider so
/// promo, trial, subscription, and grace expiry does not require app restart.
final entitlementClockProvider = Provider<DateTime>((ref) {
  ref.watch(_entitlementClockTickProvider);

  final status = ref
      .watch(subscriptionStatusProvider)
      .whenOrNull(data: (status) => status);
  final serverAnchor = status?.verification.hasFreshServer == true
      ? status?.verifiedAt
      : null;
  final now = ref
      .watch(monotonicEntitlementClockProvider)
      .now(serverAnchor: serverAnchor);
  final honorDebugPro = ref.watch(debugProHonoredProvider);
  final debugExpiry = honorDebugPro
      ? ref
            .watch(debugProExpirationProvider)
            .whenOrNull(data: (expiresAt) => expiresAt)
      : null;
  final nextBoundary = EntitlementBoundaryCalculator.nextBoundary(
    now: now,
    status: status,
    debugProExpiresAt: debugExpiry,
  );

  if (nextBoundary != null) {
    final rawDelay = nextBoundary.difference(now);
    final delay = rawDelay.isNegative
        ? const Duration(milliseconds: 1)
        : rawDelay + const Duration(milliseconds: 10);
    final timer = Timer(delay, () {
      ref.read(_entitlementClockTickProvider.notifier).state++;
      if (honorDebugPro) {
        ref.invalidate(debugProActiveProvider);
        ref.invalidate(debugProExpirationProvider);
      }
    });
    ref.onDispose(timer.cancel);
  }

  return now;
});

// ============ Combined Pro Access Providers ============

/// Combined effective Pro status provider.
/// Returns true if user has Pro access from ANY source:
/// - Active paid subscription (RevenueCat)
/// - Supabase promo access
/// - Within grace period after expiration
/// - Debug override (5 taps on version)
///
/// This is the PRIMARY provider to use for feature gating.
/// Agent-test override — when set (only meaningful under
/// [AgentTestConfig.isActive]), forces [effectiveProProvider] to that value.
/// Default null means "no override; fall through to real logic".
final agentTestProOverrideProvider =
    NotifierProvider<AgentTestProOverrideNotifier, bool?>(
      AgentTestProOverrideNotifier.new,
    );

/// Mutable state with the existing identity-based notification contract.
class AgentTestProOverrideNotifier extends Notifier<bool?> {
  @override
  bool? build() => null;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  bool? get state => super.state;

  @override
  set state(bool? value) => super.state = value;

  @override
  bool updateShouldNotify(bool? previous, bool? next) =>
      !identical(previous, next);
}

/// Tri-state access result: unknown locks features without triggering downgrade.
enum EntitlementDecision { granted, denied, unknown }

/// General Pro and cloud-sync decisions derived from one reconciled status.
class EntitlementAccessState {
  final EntitlementDecision pro;
  final EntitlementDecision sync;

  const EntitlementAccessState({required this.pro, required this.sync});

  @override
  bool operator ==(Object other) {
    return other is EntitlementAccessState &&
        other.pro == pro &&
        other.sync == sync;
  }

  @override
  int get hashCode => Object.hash(pro, sync);
}

/// One access decision derived from the reconciled status for both general Pro
/// and sync. Unknown remains fail-closed for feature use but is not a downgrade.
final entitlementAccessProvider = Provider<EntitlementAccessState>((ref) {
  if (!BackendBuildProfile.selected.isConfigured) {
    return const EntitlementAccessState(
      pro: EntitlementDecision.granted,
      sync: EntitlementDecision.denied,
    );
  }
  if (AgentTestConfig.isActive) {
    final override = ref.watch(agentTestProOverrideProvider);
    if (override != null) {
      final decision = override
          ? EntitlementDecision.granted
          : EntitlementDecision.denied;
      return EntitlementAccessState(pro: decision, sync: decision);
    }
  }

  if (AppConfig.kIsApplePureByok && !AppConfig.kIsFoss) {
    // Apple has no paywall, but hosted sync still needs an existing grant.
    final statusAsync = ref.watch(subscriptionStatusProvider);
    final status = statusAsync.value;
    final now = ref.watch(entitlementClockProvider);
    if (statusAsync.hasError) {
      AppLogger.instance.event(
        statusAsync.error is TimeoutException
            ? LogEvents.subscriptionEntitlementReadTimedOut
            : LogEvents.subscriptionStatusDegraded,
        fields: asyncReadFailureFields(statusAsync.error!),
        error: statusAsync.error,
      );
    }
    return EntitlementAccessState(
      pro: EntitlementDecision.granted,
      sync: status?.canUseSyncAt(now) == true
          ? EntitlementDecision.granted
          : status?.canConfirmEntitlementDenialAt(now) == true
          ? EntitlementDecision.denied
          : EntitlementDecision.unknown,
    );
  }

  final now = ref.watch(entitlementClockProvider);
  final statusAsync = ref.watch(subscriptionStatusProvider);
  // AsyncValue retains its previous value during provider reloads. Read that
  // value directly so a known cached Pro grant does not collapse to `false`
  // while the refreshed entitlement stream is loading. A first-ever loading
  // state has no value and therefore remains unknown/fail-closed.
  final status = statusAsync.value;
  if (statusAsync.hasError) {
    AppLogger.instance.event(
      LogEvents.subscriptionStatusDegraded,
      error: statusAsync.error,
    );
  }

  var debugGranted = false;
  var debugUnknown = false;
  if (ref.watch(debugProHonoredProvider)) {
    ref
        .watch(debugProActiveProvider)
        .when(
          data: (active) => debugGranted = active,
          error: (error, stackTrace) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.subscriptionEntitlementReadTimedOut
                  : LogEvents.subscriptionEntitlementReadDegraded,
              fields: asyncFailureFields(
                error,
                source: 'subscription_providers',
                operation: 'observe',
                category: 'subscription',
              ),
            );
            return debugUnknown = true;
          },
          loading: () => debugUnknown = true,
        );
  }

  final proGranted =
      AppConfig.kLocalFeaturesIncluded ||
      status?.effectivelyProAt(now) == true ||
      debugGranted;
  final syncGranted = status?.canUseSyncAt(now) == true || debugGranted;
  final canConfirmDenial =
      status?.canConfirmEntitlementDenialAt(now) == true && !debugUnknown;

  return EntitlementAccessState(
    pro: proGranted
        ? EntitlementDecision.granted
        : canConfirmDenial
        ? EntitlementDecision.denied
        : EntitlementDecision.unknown,
    sync: syncGranted
        ? EntitlementDecision.granted
        : canConfirmDenial
        ? EntitlementDecision.denied
        : EntitlementDecision.unknown,
  );
});

/// Presentation-facing subscription state.
///
/// [access] is the canonical, boundary-aware entitlement decision. [status]
/// carries plan, renewal, expiry, and management metadata only; its raw
/// `isPro` snapshot must not be used to select an access-dependent UI branch.
@immutable
class SubscriptionPresentationState {
  final EntitlementDecision access;
  final SubscriptionStatus status;

  const SubscriptionPresentationState({
    required this.access,
    required this.status,
  });

  @override
  bool operator ==(Object other) {
    return other is SubscriptionPresentationState &&
        other.access == access &&
        other.status == status;
  }

  @override
  int get hashCode => Object.hash(access, status);
}

/// Combines boundary-aware access with the latest subscription metadata.
///
/// An unknown access decision remains unknown even when metadata is available,
/// so presentation consumers cannot accidentally turn an unverified state into
/// a confirmed free/upsell state.
final subscriptionPresentationProvider =
    Provider<AsyncValue<SubscriptionPresentationState>>((ref) {
      final access = ref.watch(
        entitlementAccessProvider.select((state) => state.pro),
      );
      final statusAsync = ref.watch(subscriptionStatusProvider);

      return statusAsync.whenData(
        (status) =>
            SubscriptionPresentationState(access: access, status: status),
      );
    });

final effectiveProProvider = Provider<bool>((ref) {
  return ref.watch(entitlementAccessProvider).pro ==
      EntitlementDecision.granted;
});

/// Tri-state sync entitlement for callers that must distinguish a confirmed
/// denial from a status that has not been verified yet.
final syncAccessDecisionProvider = Provider<EntitlementDecision>((ref) {
  return ref.watch(entitlementAccessProvider).sync;
});

/// Provider for sync-specific access (7-day grace period).
/// Cloud sync gets a longer grace period than other features.
final syncAccessProvider = Provider<bool>((ref) {
  final access = ref.watch(syncAccessDecisionProvider);
  final granted = access == EntitlementDecision.granted;

  final agentOverride = AgentTestConfig.isActive
      ? ref.watch(agentTestProOverrideProvider)
      : null;
  if (agentOverride != null) {
    AppLogger.instance.event(
      LogEvents.subscriptionSyncAccessObserved,
      fields: {
        'granted': LogValue.flag(granted),
        'decision': LogValue.name(access),
        'paidActive': LogValue.flag(false),
        'promoValid': LogValue.flag(false),
        'trialActive': LogValue.flag(false),
        'syncGrace': LogValue.flag(false),
        'statusObserved': LogValue.flag(false),
        'statusHasValue': LogValue.flag(false),
        'statusHasError': LogValue.flag(false),
        'applePureByok': LogValue.flag(AppConfig.kIsApplePureByok),
        'agentOverride': LogValue.flag(true),
        'debugHonored': LogValue.flag(false),
        'debugActive': LogValue.flag(false),
        'debugHasValue': LogValue.flag(false),
        'debugHasError': LogValue.flag(false),
      },
    );
    return granted;
  }

  final now = ref.watch(entitlementClockProvider);
  final statusAsync = ref.watch(subscriptionStatusProvider);
  final status = statusAsync.value;
  final debugHonored =
      !AppConfig.kIsApplePureByok && ref.watch(debugProHonoredProvider);
  final debugAsync = debugHonored ? ref.watch(debugProActiveProvider) : null;
  AppLogger.instance.event(
    LogEvents.subscriptionSyncAccessObserved,
    fields: {
      'granted': LogValue.flag(granted),
      'decision': LogValue.name(access),
      'paidActive': LogValue.flag(status?.isActivePaidAt(now) == true),
      'promoValid': LogValue.flag(status?.hasValidPromoAccessAt(now) == true),
      'trialActive': LogValue.flag(status?.isInTrialAt(now) == true),
      'syncGrace': LogValue.flag(status?.isInSyncGracePeriodAt(now) == true),
      'statusObserved': LogValue.flag(true),
      'statusHasValue': LogValue.flag(statusAsync.hasValue),
      'statusHasError': LogValue.flag(statusAsync.hasError),
      if (status != null) 'status': LogValue.name(status.status),
      if (status != null) 'verification': LogValue.name(status.verification),
      'applePureByok': LogValue.flag(AppConfig.kIsApplePureByok),
      'agentOverride': LogValue.flag(false),
      'debugHonored': LogValue.flag(debugHonored),
      'debugActive': LogValue.flag(debugAsync?.value == true),
      'debugHasValue': LogValue.flag(debugAsync?.hasValue == true),
      'debugHasError': LogValue.flag(debugAsync?.hasError == true),
    },
  );
  return granted;
});

// ============ Grace Period Info Providers ============

/// Days remaining in general grace period (3-day).
/// Returns null if not in grace period.
final generalGracePeriodRemainingProvider = Provider<int?>((ref) {
  final now = ref.watch(entitlementClockProvider);
  final statusAsync = ref.watch(subscriptionStatusProvider);
  final subscriptionGrace = statusAsync.whenOrNull(
    data: (status) => status.generalGracePeriodRemainingAt(now),
  );
  return subscriptionGrace;
});

/// Days remaining in sync grace period (7-day).
/// Returns null if not in sync grace period.
final syncGracePeriodRemainingProvider = Provider<int?>((ref) {
  final now = ref.watch(entitlementClockProvider);
  final statusAsync = ref.watch(subscriptionStatusProvider);
  final subscriptionGrace = statusAsync.whenOrNull(
    data: (status) => status.syncGracePeriodRemainingAt(now),
  );
  return subscriptionGrace;
});

/// Exact time remaining in sync grace period as a Duration.
/// Use for hour-level precision on the last day of grace period.
/// Returns null if not in sync grace period.
final syncGracePeriodTimeRemainingProvider = Provider<Duration?>((ref) {
  final now = ref.watch(entitlementClockProvider);
  final statusAsync = ref.watch(subscriptionStatusProvider);
  final subscriptionGrace = statusAsync.whenOrNull(
    data: (status) => status.syncGracePeriodTimeRemainingAt(now),
  );
  return subscriptionGrace;
});

/// Whether user is currently in any grace period
final isInGracePeriodProvider = Provider<bool>((ref) {
  final now = ref.watch(entitlementClockProvider);
  final statusAsync = ref.watch(subscriptionStatusProvider);
  final isInSubscriptionGrace =
      statusAsync.whenOrNull(
        data: (status) =>
            status.isInGeneralGracePeriodAt(now) ||
            status.isInSyncGracePeriodAt(now),
      ) ??
      false;

  return isInSubscriptionGrace;
});

// ============ Feature Gating Provider ============

/// Provider for checking if a specific feature is unlocked.
/// Usage: ref.watch(featureUnlockedProvider(PremiumFeature.cloudSync))
///
/// This uses [effectiveProProvider] for most features, but cloudSync
/// uses [syncAccessProvider] which has a longer grace period.
final featureUnlockedProvider = Provider.family<bool, PremiumFeature>((
  ref,
  feature,
) {
  // Free-tier features are always unlocked
  if (feature.isFree) return true;

  // Cloud sync has special handling with extended grace period
  if (feature == PremiumFeature.cloudSync) {
    return ref.watch(syncAccessProvider);
  }

  // All other premium features use the standard effective Pro check
  return ref.watch(effectiveProProvider);
});

// ============ Downgrade Detection ============

/// Flag set by [DowngradeHandler] after downgrade actions complete.
/// Watched by [ChatApp] to show a user-facing notification dialog.
/// Reset to `false` after the dialog is dismissed.
final downgradeNotificationProvider =
    NotifierProvider<DowngradeNotificationNotifier, bool>(
      DowngradeNotificationNotifier.new,
    );

/// Mutable state with the existing identity-based notification contract.
class DowngradeNotificationNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  bool get state => super.state;

  @override
  set state(bool value) => super.state = value;

  @override
  bool updateShouldNotify(bool previous, bool next) =>
      !identical(previous, next);
}

/// Watches the tri-state entitlement and triggers downgrade actions only after
/// a previously granted account becomes authoritatively denied.
///
/// Must be initialized (read) in the app root to be active.
final proDowngradeListenerProvider = Provider<void>((ref) {
  var activeUserId = ref.read(currentUserProvider)?.id;
  EntitlementDecision? lastKnownDecision = ref
      .read(entitlementAccessProvider)
      .pro;
  ref.listen<String?>(currentUserProvider.select((user) => user?.id), (
    previous,
    current,
  ) {
    if (current != activeUserId) {
      activeUserId = current;
      lastKnownDecision = null;
    }
  });
  ref.listen<EntitlementDecision>(
    entitlementAccessProvider.select((access) => access.pro),
    (previous, current) {
      if (current == EntitlementDecision.unknown) return;
      final priorKnownDecision = lastKnownDecision;
      lastKnownDecision = current;
      if (priorKnownDecision == EntitlementDecision.granted &&
          current == EntitlementDecision.denied) {
        AppLogger.instance.event(
          LogEvents.subscriptionDowngradeObserved,
          fields: {'phase': LogValue.token('access_loss')},
        );
        unawaited(
          ref.read(downgradeHandlerProvider).handleDowngrade().catchError((
            Object error,
            StackTrace stackTrace,
          ) {
            AppLogger.instance.event(
              LogEvents.subscriptionDowngradeActionFailed,
              error: error,
              stackTrace: stackTrace,
            );
          }),
        );
      }
    },
  );
});

/// Async provider for cached subscription status (for offline access)
final cachedSubscriptionProvider = FutureProvider<SubscriptionStatus>((
  ref,
) async {
  final syncService = ref.watch(subscriptionSyncServiceProvider);
  return syncService.getCachedStatus();
});

/// Provider for available subscription packages.
/// On desktop, returns empty list (desktop uses web checkout).
final subscriptionPackagesProvider = FutureProvider<List<BillingPackage>>((
  ref,
) async {
  if (!AppConfig.kSubscriptionsEnabled || PlatformUI.isDesktop) {
    // Desktop uses Web Purchase Links, not SDK packages
    return [];
  }
  final revenueCat = ref.watch(revenueCatServiceProvider);
  return revenueCat.getOfferings();
});

/// Live desktop plan prices, read from RevenueCat Web Billing.
///
/// Desktop has no `purchases_flutter` SDK, so [subscriptionPackagesProvider]
/// is empty there and the paywall would otherwise have no price at all. This
/// provider is the desktop price source; it resolves to
/// [DesktopPlanPrices.unavailable] on every failure so the UI shows
/// `l10n.priceUnavailable` instead of a hard-coded amount.
final desktopPlanPricesProvider = FutureProvider<DesktopPlanPrices>((
  ref,
) async {
  if (!PlatformUI.isDesktop ||
      AppConfig.kIsApplePureByok ||
      !AppConfig.kSubscriptionsEnabled) {
    return const DesktopPlanPrices.unavailable();
  }
  final service = ref.watch(desktopSubscriptionServiceProvider);
  return service.fetchPlanPrices(appUserId: ref.watch(currentUserProvider)?.id);
});

/// Provider for monthly package
final monthlyPackageProvider = FutureProvider<BillingPackage?>((ref) async {
  if (!AppConfig.kSubscriptionsEnabled) return null;
  final revenueCat = ref.watch(revenueCatServiceProvider);
  return revenueCat.getMonthlyPackage();
});

/// Provider for yearly package
final yearlyPackageProvider = FutureProvider<BillingPackage?>((ref) async {
  if (!AppConfig.kSubscriptionsEnabled) return null;
  final revenueCat = ref.watch(revenueCatServiceProvider);
  return revenueCat.getYearlyPackage();
});

/// Notifier for subscription actions (purchase, restore)
class SubscriptionNotifier extends AsyncNotifier<SubscriptionStatus> {
  late RevenueCatService _revenueCat;
  late SubscriptionSyncService _syncService;

  @override
  Future<SubscriptionStatus> build() {
    _revenueCat = ref.watch(revenueCatServiceProvider);
    _syncService = ref.watch(subscriptionSyncServiceProvider);
    return _syncService.getCachedStatus();
  }

  /// Purchase a subscription package
  Future<AppPurchaseResult> purchase(BillingPackage package) async {
    state = const AsyncValue.loading();

    final result = await _revenueCat.purchasePackage(package);

    switch (result) {
      case PurchaseSuccess(status: final status):
        state = AsyncValue.data(status);
        // Sync to Supabase
        await _syncService.syncStatus();
      case PurchaseFailure():
      case PurchaseCancelled():
        // Restore previous state
        final cached = await _syncService.getCachedStatus();
        state = AsyncValue.data(cached);
    }

    return result;
  }

  /// Restore previous purchases
  Future<AppPurchaseResult> restorePurchases() async {
    state = const AsyncValue.loading();

    final result = await _revenueCat.restorePurchases();

    switch (result) {
      case PurchaseSuccess(status: final status):
        state = AsyncValue.data(status);
        await _syncService.syncStatus();
      case PurchaseFailure():
      case PurchaseCancelled():
        final cached = await _syncService.getCachedStatus();
        state = AsyncValue.data(cached);
    }

    return result;
  }

  /// Refresh subscription status
  Future<void> refresh() async {
    try {
      final status = await _revenueCat.refreshCustomerInfo();
      state = AsyncValue.data(status);
      await _syncService.syncStatus();
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.subscriptionRefreshFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }
}

/// Provider for subscription notifier (for purchase/restore actions)
final subscriptionNotifierProvider =
    AsyncNotifierProvider<SubscriptionNotifier, SubscriptionStatus>(
      SubscriptionNotifier.new,
    );

/// Provider for subscription management URL
final subscriptionManagementUrlProvider = FutureProvider<String?>((ref) async {
  final revenueCat = ref.watch(revenueCatServiceProvider);
  return revenueCat.getManagementUrl();
});

/// Provider for checking if subscription is linked to an account.
/// On desktop, subscription is inherently linked via Supabase user ID
/// passed in the Stripe checkout URL.
final subscriptionLinkedProvider = Provider<bool>((ref) {
  if (PlatformUI.isDesktop) {
    // Desktop checkout and management are associated directly with the
    // authenticated Supabase identity. Access expiry does not unlink it.
    return ref.watch(currentUserProvider) != null;
  }
  final revenueCat = ref.watch(revenueCatServiceProvider);
  return revenueCat.isLinkedToAccount;
});

/// Provider for getting the current RevenueCat identity lookup outcome.
final subscriptionAppUserIdProvider = FutureProvider<RevenueCatIdentityLookup>((
  ref,
) async {
  final revenueCat = ref.watch(revenueCatServiceProvider);
  return revenueCat.getAppUserId();
});

/// Provider for checking if the subscription user is anonymous.
/// A null value means the identity lookup outcome is unknown.
final subscriptionIsAnonymousProvider = FutureProvider<bool?>((ref) async {
  final revenueCat = ref.watch(revenueCatServiceProvider);
  return revenueCat.isAnonymous;
});

// ============ Upgrade Nudge Providers ============

/// Provider for the upgrade nudge service (tracks app opens,
/// decides when to show prompts).
final upgradeNudgeServiceProvider = Provider<UpgradeNudgeService>((ref) {
  return UpgradeNudgeService();
});

/// Whether a free trial is available for the current user.
/// True when: not Pro, trial not used, subscriptions enabled.
final trialAvailableProvider = Provider<bool>((ref) {
  if (!AppConfig.kSubscriptionsEnabled) return false;

  final isPro = ref.watch(effectiveProProvider);
  if (isPro) return false;

  final statusAsync = ref.watch(subscriptionStatusProvider);
  final hasUsedTrial =
      statusAsync.whenOrNull(data: (s) => s.hasUsedTrial) ?? false;

  return !hasUsedTrial;
});
