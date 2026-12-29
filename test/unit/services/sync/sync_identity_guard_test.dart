// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

void main() {
  test('Guest is rejected even when Supabase has an authenticated user', () {
    final guard = SyncIdentityGuard(
      identity: const LocalDataIdentity.guest(),
      currentSupabaseUserId: () => 'authenticated-user',
    );

    expect(
      guard.requireOwnedAuthenticatedPartition,
      throwsA(
        isA<SyncOwnershipException>().having(
          (error) => error.failure,
          'failure',
          SyncOwnershipFailure.guestPartition,
        ),
      ),
    );
    expect(guard.permitsSync, isFalse);
  });

  test('a mismatched authenticated partition is rejected', () {
    final guard = SyncIdentityGuard(
      identity: LocalDataIdentity.authenticated('partition-owner'),
      currentSupabaseUserId: () => 'different-session-user',
    );

    expect(
      guard.requireOwnedAuthenticatedPartition,
      throwsA(
        isA<SyncOwnershipException>().having(
          (error) => error.failure,
          'failure',
          SyncOwnershipFailure.identityMismatch,
        ),
      ),
    );
  });

  test('switching and error states reject an otherwise matching owner', () {
    var status = LocalDataPartitionStatus.switching;
    final guard = SyncIdentityGuard(
      identity: LocalDataIdentity.authenticated('matching-user'),
      currentSupabaseUserId: () => 'matching-user',
      partitionStatus: () => status,
    );

    expect(
      guard.requireOwnedAuthenticatedPartition,
      throwsA(
        isA<SyncOwnershipException>().having(
          (error) => error.failure,
          'failure',
          SyncOwnershipFailure.partitionNotReady,
        ),
      ),
    );
    status = LocalDataPartitionStatus.error;
    expect(guard.permitsSync, isFalse);
    status = LocalDataPartitionStatus.ready;
    expect(guard.requireOwnedAuthenticatedPartition(), 'matching-user');
  });

  test(
    'same-identity transition permits only the explicit read-only owner check',
    () {
      final guard = SyncIdentityGuard(
        identity: LocalDataIdentity.authenticated('matching-user'),
        currentSupabaseUserId: () => 'matching-user',
        partitionStatus: () => LocalDataPartitionStatus.switching,
      );

      expect(
        guard.requirePartitionOwnerDuringSameIdentityTransition(),
        'matching-user',
      );
      expect(
        guard.requireOwnedAuthenticatedPartition,
        throwsA(
          isA<SyncOwnershipException>().having(
            (error) => error.failure,
            'failure',
            SyncOwnershipFailure.partitionNotReady,
          ),
        ),
      );
    },
  );

  test('transition owner check rejects mismatches and error states', () {
    var status = LocalDataPartitionStatus.switching;
    final mismatched = SyncIdentityGuard(
      identity: LocalDataIdentity.authenticated('partition-owner'),
      currentSupabaseUserId: () => 'different-session-user',
      partitionStatus: () => status,
    );
    expect(
      mismatched.requirePartitionOwnerDuringSameIdentityTransition,
      throwsA(
        isA<SyncOwnershipException>().having(
          (error) => error.failure,
          'failure',
          SyncOwnershipFailure.identityMismatch,
        ),
      ),
    );

    status = LocalDataPartitionStatus.error;
    expect(
      mismatched.requirePartitionOwnerDuringSameIdentityTransition,
      throwsA(
        isA<SyncOwnershipException>().having(
          (error) => error.failure,
          'failure',
          SyncOwnershipFailure.partitionNotReady,
        ),
      ),
    );
  });

  test('an imported workspace stays blocked until explicit confirmation', () {
    final identity = LocalDataIdentity.authenticated('matching-user');
    final blocked = SyncIdentityGuard(
      identity: identity,
      currentSupabaseUserId: () => 'matching-user',
      syncConfirmationRequired: true,
    );

    expect(blocked.requirePartitionOwner(), 'matching-user');
    expect(
      blocked.requireOwnedAuthenticatedPartition,
      throwsA(
        isA<SyncOwnershipException>().having(
          (error) => error.failure,
          'failure',
          SyncOwnershipFailure.explicitConfirmationRequired,
        ),
      ),
    );
    expect(blocked.permitsSync, isFalse);
  });
}
