// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart' show immutable;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../storage/secure_storage_provider.dart';
import '../../core/local_data/local_data_identity.dart';
import '../subscription/subscription_providers.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../../shared/providers/connectivity_provider.dart';
import 'auth/cloud_account_state_service.dart';
import 'sync_auth_service.dart';
import 'sync_types.dart';
import 'sync_encryption_service.dart';
import 'sync_providers.dart';

enum SyncUnlockStatus {
  resolving,
  unverified,
  notApplicable,
  setupRequired,
  unlockRequired,
  ready,
}

enum SyncUnlockReason {
  keyMaterialAbsent,
  keyMaterialUnusable,
  pendingEncryptionIdentity,
  remoteGenerationReauthenticationRequired,
  ownedResetPending,
}

enum SyncUnlockNotApplicableReason {
  notAuthenticated,
  syncDisabled,
  syncAccessDenied,
}

/// Whether the account sync flag was explicitly chosen on this device.
enum SyncUnlockEnablement { enabled, disabled, unset }

/// Canonical presentation state for the authenticated/E2E-unlocked boundary.
@immutable
final class SyncUnlockState {
  const SyncUnlockState._({
    required this.status,
    this.reason,
    this.notApplicableReason,
  });

  const SyncUnlockState.resolving()
    : this._(status: SyncUnlockStatus.resolving);

  const SyncUnlockState.unverified()
    : this._(status: SyncUnlockStatus.unverified);

  const SyncUnlockState.notApplicable(SyncUnlockNotApplicableReason reason)
    : this._(
        status: SyncUnlockStatus.notApplicable,
        notApplicableReason: reason,
      );

  const SyncUnlockState.setupRequired()
    : this._(status: SyncUnlockStatus.setupRequired);

  const SyncUnlockState.unlockRequired(SyncUnlockReason reason)
    : this._(status: SyncUnlockStatus.unlockRequired, reason: reason);

  const SyncUnlockState.ready() : this._(status: SyncUnlockStatus.ready);

  final SyncUnlockStatus status;
  final SyncUnlockReason? reason;
  final SyncUnlockNotApplicableReason? notApplicableReason;

  bool get isUnlockRequired => status == SyncUnlockStatus.unlockRequired;
  bool get isSetupRequired => status == SyncUnlockStatus.setupRequired;
  bool get isReady => status == SyncUnlockStatus.ready;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SyncUnlockState &&
          status == other.status &&
          reason == other.reason &&
          notApplicableReason == other.notApplicableReason;

  @override
  int get hashCode => Object.hash(status, reason, notApplicableReason);
}

/// Last completed local key restoration attempt; null is still resolving.
final syncKeyRestoreOutcomeProvider = Provider<SyncKeyRestoreOutcome?>((ref) {
  return ref.watch(
    syncEncryptionProvider.select((state) => state.restoreOutcome),
  );
});

/// Preserves the difference between an explicit opt-out and a fresh device.
///
/// [syncEnabledProvider] intentionally returns false for both. Unlock prompting
/// must not treat a missing per-device flag after first login as user intent.
final syncUnlockEnablementProvider = FutureProvider<SyncUnlockEnablement>((
  ref,
) async {
  ref.watch(syncAuthStateProvider);
  // Preserve storage-driven invalidation without watching another dependency.
  ref.watch(secureStorageProvider);
  final raw = await ref.read(syncAuthProvider).readSyncEnabledRaw();
  return switch (raw) {
    'true' => SyncUnlockEnablement.enabled,
    'false' => SyncUnlockEnablement.disabled,
    null => SyncUnlockEnablement.unset,
    _ => throw StateError('Invalid sync enabled state'),
  };
});

/// Current remote account generation without adopting a replacement identity.
final syncCloudAccountStateProvider = FutureProvider<SyncCloudAccountState>(
  (ref) async {
    var retired = false;
    ref.onDispose(() => retired = true);
    final auth = ref.watch(syncAuthProvider);
    ref.watch(localDataIdentityProvider);
    ref.watch(
      syncAuthStateProvider.select(
        (state) =>
            state.value ??
            (auth.isAuthenticated
                ? SyncAuthState.authenticated
                : SyncAuthState.unauthenticated),
      ),
    );
    final access = ref.watch(syncAccessDecisionProvider);
    if (!auth.isAuthenticated) return SyncCloudAccountState.unauthenticated;
    if (ref.watch(networkStatusProvider) == NetworkStatus.offline) {
      return Completer<SyncCloudAccountState>().future;
    }
    try {
      return await runCloudAccountProbe(
        () => auth.getCloudAccountState(),
        () => retired,
      );
    } catch (error) {
      if (retired) rethrow;
      // The auth boundary reports the original cause. A confirmed account
      // denial can stop retries, but a bootstrap false alone cannot.
      if (access == EntitlementDecision.denied) {
        throw SyncReasonException(
          SyncStatusReason.subscriptionRequired,
          cause: error,
        );
      }
      rethrow;
    }
  },
  // Keep temporary read failures recoverable without Riverpod's fast retry
  // burst. The UI retains the unknown state while the next proof is pending.
  retry: syncProbeRetry,
);

/// The single state UI consumes to distinguish disabled, locked, and ready.
final syncUnlockStateProvider = Provider<SyncUnlockState>((ref) {
  final authenticated = ref.watch(isSyncAuthenticatedProvider);
  if (!authenticated) {
    return const SyncUnlockState.notApplicable(
      SyncUnlockNotApplicableReason.notAuthenticated,
    );
  }

  // Only a confirmed denial withholds recovery. Unknown (including a failed
  // entitlement read) retains the existing key/cloud classification.
  final access = ref.watch(syncAccessDecisionProvider);
  if (access == EntitlementDecision.denied) {
    AppLogger.instance.event(
      LogEvents.syncUnlockEntitlementObserved,
      fields: {'decision': LogValue.name(access)},
    );
    return const SyncUnlockState.notApplicable(
      SyncUnlockNotApplicableReason.syncAccessDenied,
    );
  }

  final enabled = ref.watch(syncEnabledProvider);
  final enablement = ref.watch(syncUnlockEnablementProvider);
  if (enabled.isLoading || enablement.isLoading) {
    return const SyncUnlockState.resolving();
  }
  if (enabled.hasError || enablement.hasError) {
    return const SyncUnlockState.unverified();
  }
  if (!enabled.hasValue || !enablement.hasValue) {
    return const SyncUnlockState.resolving();
  }
  switch (enablement.value!) {
    case SyncUnlockEnablement.disabled:
      return const SyncUnlockState.notApplicable(
        SyncUnlockNotApplicableReason.syncDisabled,
      );
    case SyncUnlockEnablement.enabled:
      if (enabled.value != true) return const SyncUnlockState.unverified();
      break;
    case SyncUnlockEnablement.unset:
      break;
  }

  // Start local restoration independently of the remote generation probe.
  final encryptionReady = ref.watch(isSyncEncryptionReadyProvider);
  final restoreOutcome = ref.watch(syncKeyRestoreOutcomeProvider);
  final pendingIdentity = ref.watch(hasPendingSyncEncryptionIdentityProvider);
  final cloudAccount = ref.watch(syncCloudAccountStateProvider);
  if (cloudAccount.hasError) return const SyncUnlockState.unverified();
  if (cloudAccount.isLoading) return const SyncUnlockState.resolving();
  if (!cloudAccount.hasValue) return const SyncUnlockState.resolving();

  switch (cloudAccount.value!) {
    case SyncCloudAccountState.reauthenticationRequired:
      return const SyncUnlockState.unlockRequired(
        SyncUnlockReason.remoteGenerationReauthenticationRequired,
      );
    case SyncCloudAccountState.unauthenticated:
      return const SyncUnlockState.notApplicable(
        SyncUnlockNotApplicableReason.notAuthenticated,
      );
    case SyncCloudAccountState.accountWiped:
      return const SyncUnlockState.unverified();
    case SyncCloudAccountState.ownedResetPending:
      // The initiator retains authority to create the replacement identity.
      // A loaded key belongs to the retired generation and is not readiness.
      return const SyncUnlockState.unlockRequired(
        SyncUnlockReason.ownedResetPending,
      );
    case SyncCloudAccountState.current:
      break;
    case SyncCloudAccountState.setupRequired:
      if (pendingIdentity.isLoading) {
        return const SyncUnlockState.resolving();
      }
      if (pendingIdentity.hasError) {
        return const SyncUnlockState.unverified();
      }
      if (!pendingIdentity.hasValue) {
        return const SyncUnlockState.resolving();
      }
      if (pendingIdentity.value == true) {
        return const SyncUnlockState.unlockRequired(
          SyncUnlockReason.pendingEncryptionIdentity,
        );
      }
      if (encryptionReady) return const SyncUnlockState.unverified();
      return switch (restoreOutcome) {
        SyncKeyRestoreOutcome.materialAbsent =>
          const SyncUnlockState.setupRequired(),
        SyncKeyRestoreOutcome.materialUnusable ||
        SyncKeyRestoreOutcome.alreadyLoaded ||
        SyncKeyRestoreOutcome.restored ||
        SyncKeyRestoreOutcome.disposed ||
        SyncKeyRestoreOutcome.failed => const SyncUnlockState.unverified(),
        null => const SyncUnlockState.resolving(),
      };
  }

  if (pendingIdentity.isLoading) return const SyncUnlockState.resolving();
  if (pendingIdentity.hasError) return const SyncUnlockState.unverified();
  if (!pendingIdentity.hasValue) return const SyncUnlockState.resolving();
  if (pendingIdentity.value == true) {
    return const SyncUnlockState.unlockRequired(
      SyncUnlockReason.pendingEncryptionIdentity,
    );
  }
  return _classifyRestoredKey(
    encryptionReady: encryptionReady,
    restoreOutcome: restoreOutcome,
  );
});

SyncUnlockState _classifyRestoredKey({
  required bool encryptionReady,
  required SyncKeyRestoreOutcome? restoreOutcome,
}) {
  if (encryptionReady) return const SyncUnlockState.ready();
  return switch (restoreOutcome) {
    SyncKeyRestoreOutcome.materialAbsent =>
      const SyncUnlockState.unlockRequired(SyncUnlockReason.keyMaterialAbsent),
    SyncKeyRestoreOutcome.materialUnusable =>
      const SyncUnlockState.unlockRequired(
        SyncUnlockReason.keyMaterialUnusable,
      ),
    SyncKeyRestoreOutcome.alreadyLoaded ||
    SyncKeyRestoreOutcome.restored => const SyncUnlockState.unverified(),
    SyncKeyRestoreOutcome.disposed ||
    SyncKeyRestoreOutcome.failed => const SyncUnlockState.unverified(),
    null => const SyncUnlockState.resolving(),
  };
}
