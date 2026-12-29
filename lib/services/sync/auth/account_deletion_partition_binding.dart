// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/account_deletion.dart';
import '../../../core/local_data/local_data_partition_controller.dart';
import '../sync_auth_service.dart' show LocalAccountDeletionCutover;

/// Runs local deletion with the server-confirmed intent required for erasure.
LocalAccountDeletionCutover bindAccountDeletionPartition(Ref ref) =>
    ({
      required expectedIdentity,
      required isCurrent,
      required canRetry,
      required deleteRemoteAccount,
      required confirmedRemoteIntent,
      required clearAuthStorage,
      required finalizeDeletion,
    }) async {
      final partition = await ref
          .read(localDataPartitionControllerProvider.notifier)
          .deleteActiveAccountAndSwitchToGuest(
            expectedIdentity: expectedIdentity,
            isCurrent: isCurrent,
            canRetry: canRetry,
            requireConfirmedIntent: true,
            deleteRemoteAccount: deleteRemoteAccount,
            confirmedRemoteIntent: confirmedRemoteIntent,
            clearAuthStorage: clearAuthStorage,
            finalizeDeletion: finalizeDeletion,
          );
      if (!partition.isReady) {
        throw AccountDeletionException(
          partition.errorCode ?? AppErrorCode.localAccountDeletionCutoverFailed,
        );
      }
      return partition.activeIdentity.isGuest;
    };
