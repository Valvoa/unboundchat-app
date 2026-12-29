// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/supabase_providers.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../services/hermes/hermes_relay_providers.dart'
    show hermesRelayClientProvider;

/// Outcome of the last chat sync with the relay in this partition.
enum HermesRuntimeSyncStatus {
  synchronized,
  noSession,
  signingOut,
  failed,
  ownerChanged,
}

/// Last sync outcome from any path: Settings, home shell, push or send.
/// Null until the first sync in this partition reports.
final hermesRuntimeSyncStatusProvider =
    NotifierProvider<HermesRuntimeSyncStatusNotifier, HermesRuntimeSyncStatus?>(
      HermesRuntimeSyncStatusNotifier.new,
    );

final class HermesRuntimeSyncStatusNotifier
    extends Notifier<HermesRuntimeSyncStatus?> {
  @override
  HermesRuntimeSyncStatus? build() {
    ref.watch(currentUserProvider.select((user) => user?.id));
    ref.watch(localDataIdentityProvider);
    ref.watch(localDataPartitionAccessProvider);
    ref.watch(hermesRelayClientProvider);
    return null;
  }

  void record(HermesRuntimeSyncStatus status) => state = status;
}
