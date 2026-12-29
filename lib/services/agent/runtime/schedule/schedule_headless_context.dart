// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;

import '../../../../core/config/supabase_providers.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../features/chat/data/repositories/conversation_repository_impl.dart';
import '../../../../features/chat/presentation/providers/chat_providers.dart';
import '../../../../features/ssh/data/ssh_authority_service.dart';
import '../../../subscription/subscription_providers.dart';
import '../../../subscription/subscription_status.dart';
import '../../../subscription/subscription_sync_service.dart';
import '../../../sync/sync_providers.dart';
import '../../../sync/sync_types.dart';

/// A worker must never restore the foreground owner's rotating auth session.
final scheduleHeadlessLocalOnlyProvider = Provider<bool>((ref) => false);

/// Owns a separate graph, with the persisted local identity restored by startup.
/// Local mutations retain their normal sync queue for the foreground to drain.
ProviderContainer createAgentScheduleHeadlessContainer({
  List<Override> overrides = const [],
}) => ProviderContainer(
  overrides: [
    scheduleHeadlessLocalOnlyProvider.overrideWithValue(true),
    conversationRepositoryProvider.overrideWith((ref) {
      return ConversationRepositoryImpl(
        ref.watch(databaseProvider),
        ref.watch(syncQueueManagerProvider),
      );
    }),
    // Privacy/Pro checks use the account's existing offline rules, without
    // starting subscription realtime, RevenueCat or a stale-cache refresh.
    subscriptionStatusProvider.overrideWith((ref) {
      final identity = ref.watch(localDataIdentityProvider);
      final unavailable = SubscriptionStatus.free(
        userId: identity.userId,
        verification: EntitlementVerification.unknown,
      );
      if (identity.isGuest) return Stream.value(unavailable);
      final db = ref.watch(databaseProvider);
      return () async {
        if (!await SubscriptionSyncService.admitPersistedCache(db)) {
          return unavailable;
        }
        final cached =
            await (db.select(db.subscriptionCache)
                  ..where((row) => row.userId.equals(identity.userId!)))
                .getSingleOrNull();
        return cached == null
            ? unavailable
            : SubscriptionStatus.fromCache(cached);
      }().asStream();
    }),
    // These describe cloud availability, never the physical local partition.
    supabaseReadyProvider.overrideWithValue(false),
    currentUserProvider.overrideWithValue(null),
    // Refuse deferred cloud consumers too, even if another client happens to
    // exist in a test process. No auth observer or refresh timer is installed.
    supabaseClientProvider.overrideWith((ref) => _cloudUnavailable()),
    syncAuthProvider.overrideWith((ref) => _cloudUnavailable()),
    syncServiceProvider.overrideWith((ref) => _cloudUnavailable()),
    // Signed-in SSH requires fresh server authority; local data cannot grant it.
    sshAuthorityServiceProvider.overrideWith((ref) {
      throw const SshAuthorizationUnavailable(syncNotReady: true);
    }),
    ...overrides,
  ],
);

Never _cloudUnavailable() =>
    throw const SyncReasonException(SyncStatusReason.pendingDependencies);
