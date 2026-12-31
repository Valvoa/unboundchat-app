// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../database/database_encryption.dart';
import '../errors/exceptions.dart';
import 'local_data_identity.dart';

enum LocalDataPartitionStatus { ready, switching, error }

/// Content-free stages exposed to database-replacement diagnostics.
enum LocalDataDatabaseReplacementStage {
  waitingForWorkAdmission,
  cancellingChatStreaming,
  cancellingAgentRuns,
  quiescingBackups,
  waitingForExports,
  quiescingSync,
  preparingReplacement,
  closingDatabase,
  installingDatabase,
  rebuildingProviders,
  finalizingRestore,
  recoveringPreviousDatabase,
}

typedef LocalDataDatabaseReplacementStageReporter =
    FutureOr<void> Function(LocalDataDatabaseReplacementStage stage);

/// Public, content-free state for the local account partition boundary.
@immutable
final class LocalDataPartitionState {
  const LocalDataPartitionState._({
    required this.status,
    required this.activeIdentity,
    this.targetIdentity,
    this.errorCode,
    this.accountFailure,
  });

  factory LocalDataPartitionState.ready(LocalDataIdentity identity) {
    return LocalDataPartitionState._(
      status: LocalDataPartitionStatus.ready,
      activeIdentity: identity,
    );
  }

  factory LocalDataPartitionState.switching({
    required LocalDataIdentity activeIdentity,
    required LocalDataIdentity targetIdentity,
  }) {
    return LocalDataPartitionState._(
      status: LocalDataPartitionStatus.switching,
      activeIdentity: activeIdentity,
      targetIdentity: targetIdentity,
    );
  }

  factory LocalDataPartitionState.accountDeletionPending(
    LocalDataIdentity identity,
  ) => LocalDataPartitionState._(
    status: LocalDataPartitionStatus.switching,
    activeIdentity: identity,
    targetIdentity: const LocalDataIdentity.guest(),
    errorCode: AppErrorCode.remoteAccountDeletionPending,
  );

  bool get isAccountDeletionPending =>
      status == LocalDataPartitionStatus.switching &&
      errorCode == AppErrorCode.remoteAccountDeletionPending;

  factory LocalDataPartitionState.error({
    required LocalDataIdentity activeIdentity,
    required LocalDataIdentity targetIdentity,
    required String errorCode,
    DatabaseEncryptionException? accountFailure,
  }) {
    return LocalDataPartitionState._(
      status: LocalDataPartitionStatus.error,
      activeIdentity: activeIdentity,
      targetIdentity: targetIdentity,
      errorCode: errorCode,
      accountFailure: accountFailure,
    );
  }

  final LocalDataPartitionStatus status;
  final LocalDataIdentity activeIdentity;
  final LocalDataIdentity? targetIdentity;

  /// Stable error category when available; otherwise a sanitized exception
  /// type. Never contains an id, path, key, or provider-supplied error message.
  final String? errorCode;

  /// Only the reason and owning identity survive the failed rebuild.
  final DatabaseEncryptionException? accountFailure;
  bool get canStartFresh =>
      accountFailure?.reason == DatabaseEncryptionReason.missingKey;

  bool get isReady => status == LocalDataPartitionStatus.ready;
}

@immutable
final class LocalDataPartitionOperationResult {
  const LocalDataPartitionOperationResult._({
    required this.success,
    required this.recoveredPreviousDatabase,
    this.errorCode,
  });

  const LocalDataPartitionOperationResult.success()
    : this._(success: true, recoveredPreviousDatabase: false);

  const LocalDataPartitionOperationResult.failed({
    required bool recoveredPreviousDatabase,
    required String errorCode,
  }) : this._(
         success: false,
         recoveredPreviousDatabase: recoveredPreviousDatabase,
         errorCode: errorCode,
       );

  final bool success;
  final bool recoveredPreviousDatabase;
  final String? errorCode;
}
