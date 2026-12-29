// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../logging/log_fields.dart';
import '../storage/secure_storage_provider.dart';
import '../storage/secure_storage_service.dart';

enum SyncOwnershipFailure {
  partitionNotReady,
  guestPartition,
  noAuthenticatedSession,
  identityMismatch,
  explicitConfirmationRequired,
}

/// A fail-closed sync boundary violation. The public text is deliberately
/// content-free and never includes either compared user id.
final class SyncOwnershipException with LoggableError implements Exception {
  const SyncOwnershipException(this.failure);

  final SyncOwnershipFailure failure;

  @override
  String get errorCode => switch (failure) {
    SyncOwnershipFailure.partitionNotReady =>
      AppErrorCode.syncPartitionNotReady,
    SyncOwnershipFailure.guestPartition =>
      AppErrorCode.syncGuestPartitionBlocked,
    SyncOwnershipFailure.noAuthenticatedSession =>
      AppErrorCode.syncAuthenticatedSessionMissing,
    SyncOwnershipFailure.identityMismatch => AppErrorCode.syncIdentityMismatch,
    SyncOwnershipFailure.explicitConfirmationRequired =>
      AppErrorCode.syncConfirmationRequired,
  };

  @override
  Map<String, LogValue> get fields => {
    'ownershipFailure': LogValue.name(failure),
  };

  @override
  String toString() => 'SyncOwnershipException(${failure.name})';
}

/// Central ownership invariant shared by every cloud-sync entry point.
final class SyncIdentityGuard {
  const SyncIdentityGuard({
    required this.identity,
    required String? Function() currentSupabaseUserId,
    LocalDataPartitionStatus Function()? partitionStatus,
    Object? Function()? partitionEpoch,
    this.syncConfirmationRequired = false,
  }) : _currentSupabaseUserId = currentSupabaseUserId,
       _partitionStatus = partitionStatus,
       _partitionEpoch = partitionEpoch;

  /// Binds the active partition and checks its admission generation on demand.
  factory SyncIdentityGuard.forPartition(
    Ref ref, {
    required String? Function() currentSupabaseUserId,
  }) {
    final identity = ref.watch(localDataIdentityProvider);
    final confirmation = ref.watch(localDataSyncConfirmationProvider);
    return SyncIdentityGuard(
      identity: identity,
      currentSupabaseUserId: currentSupabaseUserId,
      partitionStatus: () =>
          ref.read(localDataPartitionControllerProvider).status,
      partitionEpoch: () {
        final barrier = ref.read(localDataWorkAdmissionBarrierProvider);
        final generation = barrier.graphGeneration;
        return barrier.isCurrentGeneration(identity, generation)
            ? (barrier, generation)
            : null;
      },
      syncConfirmationRequired:
          confirmation.identity != identity || confirmation.isRequired,
    );
  }

  factory SyncIdentityGuard.fromCurrentSession({
    required String? Function() currentSupabaseUserId,
  }) {
    final userId = currentSupabaseUserId();
    return SyncIdentityGuard(
      identity: userId == null
          ? const LocalDataIdentity.guest()
          : LocalDataIdentity.authenticated(userId),
      currentSupabaseUserId: currentSupabaseUserId,
    );
  }

  final LocalDataIdentity identity;
  final String? Function() _currentSupabaseUserId;
  final LocalDataPartitionStatus Function()? _partitionStatus;
  final Object? Function()? _partitionEpoch;
  final bool syncConfirmationRequired;

  Object? get partitionEpoch {
    final readEpoch = _partitionEpoch;
    if (readEpoch == null) return null;
    return readEpoch() ?? (throw const LocalDataWorkAdmissionException());
  }

  bool matchesPartitionEpoch(Object? epoch) {
    final readEpoch = _partitionEpoch;
    if (readEpoch == null) return epoch == null;
    final current = readEpoch();
    return current != null && current == epoch;
  }

  /// Returns the verified owner id, or throws before any local row can be
  /// selected for upload or any account-scoped remote operation can start.
  String requireOwnedAuthenticatedPartition() {
    final currentUserId = requirePartitionOwner();
    if (syncConfirmationRequired) {
      throw const SyncOwnershipException(
        SyncOwnershipFailure.explicitConfirmationRequired,
      );
    }
    return currentUserId;
  }

  /// Verify account ownership for a local data-layer action that is allowed to
  /// manage the explicit sync gate itself.
  String requirePartitionOwner() =>
      _requirePartitionOwner(allowSameIdentityTransition: false);

  /// Verifies immutable account ownership for a read-only check executed
  /// inside the quiesced prepare phase of a same-identity database replacement.
  ///
  /// Normal sync and every mutation must continue to use
  /// [requireOwnedAuthenticatedPartition]. This narrow path permits
  /// `switching` only while the captured partition owner still exactly matches
  /// the authenticated session; error states and account switches fail closed.
  String requirePartitionOwnerDuringSameIdentityTransition() =>
      _requirePartitionOwner(allowSameIdentityTransition: true);

  String _requirePartitionOwner({required bool allowSameIdentityTransition}) {
    final (:owner, :failure) = _partitionOwner(
      allowSameIdentityTransition: allowSameIdentityTransition,
    );
    if (failure != null) throw SyncOwnershipException(failure);
    return owner!;
  }

  ({String? owner, SyncOwnershipFailure? failure}) _partitionOwner({
    required bool allowSameIdentityTransition,
  }) {
    final status = _partitionStatus?.call();
    final transitionAllowed =
        allowSameIdentityTransition &&
        status == LocalDataPartitionStatus.switching;
    if (status != null &&
        status != LocalDataPartitionStatus.ready &&
        !transitionAllowed) {
      return (owner: null, failure: SyncOwnershipFailure.partitionNotReady);
    }
    if (identity.isGuest) {
      return (owner: null, failure: SyncOwnershipFailure.guestPartition);
    }
    final currentUserId = _currentSupabaseUserId();
    if (currentUserId == null) {
      return (
        owner: null,
        failure: SyncOwnershipFailure.noAuthenticatedSession,
      );
    }
    if (identity.userId != currentUserId) {
      return (owner: null, failure: SyncOwnershipFailure.identityMismatch);
    }
    return (owner: currentUserId, failure: null);
  }

  bool get permitsSync {
    final owner = _partitionOwner(allowSameIdentityTransition: false).owner;
    return owner != null && !syncConfirmationRequired;
  }
}

/// Captures the ready partition generation and exact Settings storage binding.
({SecureStorageService storage, bool Function() isCurrent})
captureSettingsSyncPartition(Ref ref, String account) {
  final identity = LocalDataIdentity.authenticated(account);
  final barrier = ref.read(localDataWorkAdmissionBarrierProvider);
  final generation = barrier.captureGeneration(identity);
  final storage = ref.read(secureStorageProvider);
  if (storage.localDataIdentity != identity) {
    throw const SyncOwnershipException(SyncOwnershipFailure.identityMismatch);
  }
  bool isCurrent() {
    if (!ref.mounted ||
        !identical(ref.read(localDataWorkAdmissionBarrierProvider), barrier) ||
        !barrier.isCurrentGeneration(identity, generation) ||
        !identical(ref.read(secureStorageProvider), storage)) {
      return false;
    }
    final partition = ref.read(localDataPartitionControllerProvider);
    return partition.isReady && partition.activeIdentity == identity;
  }

  return (storage: storage, isCurrent: isCurrent);
}
