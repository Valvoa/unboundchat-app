// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'local_data_identity.dart';

/// Production graph support for finishing confirmed, closed-account moves.
abstract interface class LocalDataAccountRecovery {
  Future<void> recoverClosedAccount(
    LocalDataIdentity target, {
    required bool confirmed,
    required void Function() checkAuthority,
  });
}

/// Account-bound lifecycle operations implemented by the production provider
/// graph and replaced by deterministic fakes in unit tests.
abstract interface class LocalDataPartitionHooks {
  Future<void> cancelChatStreamingIfActive();

  Future<void> cancelAgentRunsIfActive();

  Future<void> quiesceBackupsIfActive();

  Future<void> quiesceSyncIfActive();

  Future<void> closeDatabaseIfActive();

  /// Erases account-bound state that requires the outgoing database graph.
  ///
  /// This runs after background work is quiesced and before the database is
  /// closed. Any failure must escape so the partition remains blocked.
  Future<void> eraseActiveAccountData(LocalDataIdentity identity);

  /// Deletes the closed account database and its SQLite sidecars.
  ///
  /// This runs before Guest is persisted or published.
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity);

  Future<void> invalidateAndRebuild(LocalDataIdentity targetIdentity);
}

/// Optional durable recovery supported by the production graph. A fresh
/// explicit Retry may resume this recorded commit after its original caller
/// disappeared; ordinary maintenance retains its original progress callback.
abstract interface class LocalDataCommittedMaintenanceRecovery {
  Future<bool> hasPendingCommittedMaintenance(LocalDataIdentity identity);
}

final class UnconfiguredLocalDataPartitionHooks
    implements LocalDataPartitionHooks {
  const UnconfiguredLocalDataPartitionHooks();

  Never _fail() {
    throw StateError('Local data partition hooks are not configured');
  }

  @override
  Future<void> cancelAgentRunsIfActive() async => _fail();

  @override
  Future<void> cancelChatStreamingIfActive() async => _fail();

  @override
  Future<void> quiesceBackupsIfActive() async => _fail();

  @override
  Future<void> closeDatabaseIfActive() async => _fail();

  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async {
    _fail();
  }

  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async {
    _fail();
  }

  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity targetIdentity) async {
    _fail();
  }

  @override
  Future<void> quiesceSyncIfActive() async => _fail();
}

final localDataPartitionHooksProvider = Provider<LocalDataPartitionHooks>(
  (_) => const UnconfiguredLocalDataPartitionHooks(),
);
