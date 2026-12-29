// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/remote_blob_store.dart';
import 'package:unboundchat/services/sync/settings_sync_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

void main() {
  test(
    'BoundedRemoteTimeout maps every event and preserves uncertainty',
    () async {
      const mappings = <LogEvent, String>{
        LogEvents.syncPushTimedOut: AppErrorCode.syncPushOutcomeUnknown,
        LogEvents.syncPullTimedOut: AppErrorCode.syncPullOutcomeUnknown,
        LogEvents.subscriptionDeviceRegistrationCheckTimedOut:
            AppErrorCode.subscriptionDeviceRegistrationCheckOutcomeUnknown,
        LogEvents.subscriptionDeviceRegistrationTimedOut:
            AppErrorCode.subscriptionDeviceRegistrationOutcomeUnknown,
        LogEvents.subscriptionDeviceListTimedOut:
            AppErrorCode.subscriptionDeviceListOutcomeUnknown,
        LogEvents.subscriptionDeviceDeactivationTimedOut:
            AppErrorCode.subscriptionDeviceDeactivationOutcomeUnknown,
        LogEvents.subscriptionDeviceTouchTimedOut:
            AppErrorCode.subscriptionDeviceTouchOutcomeUnknown,
      };

      for (final entry in mappings.entries) {
        final error = await _boundedTimeoutFor(entry.key);

        expect(error, isA<LoggableError>());
        expect(error.errorCode, entry.value, reason: entry.key.id);
        expect(error.fields.keys, {'eventId', 'budget'});
        expect(
          error.fields['eventId']!.encoded,
          entry.key.id.replaceAll('.', '_'),
        );
        expect(error.fields['budget']!.encoded, '1');
      }

      const futureEvent = LogEvent(
        LogSubsystem.sync,
        'future_remote_operation',
        LogOutcome.timedOut,
        category: LogCategory.sync,
      );
      final unclassified = await _boundedTimeoutFor(futureEvent);
      expect(
        unclassified.errorCode,
        AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
      );
    },
  );

  test('RemoteBlobStoreException maps every typed subtype and safe fields', () {
    const mappings = <RemoteBlobStoreFailureSubtype, String>{
      RemoteBlobStoreFailureSubtype.unknown:
          AppErrorCode.remoteBlobFailureUnclassified,
      RemoteBlobStoreFailureSubtype.signTimeout:
          AppErrorCode.remoteBlobSignOutcomeUnknown,
      RemoteBlobStoreFailureSubtype.signHttp4xx:
          AppErrorCode.remoteBlobSignRequestRejected,
      RemoteBlobStoreFailureSubtype.signHttp5xx:
          AppErrorCode.remoteBlobSignServiceFailed,
      RemoteBlobStoreFailureSubtype.signContract:
          AppErrorCode.remoteBlobSignContractInvalid,
      RemoteBlobStoreFailureSubtype.putConnectTimeout:
          AppErrorCode.remoteBlobPutConnectOutcomeUnknown,
      RemoteBlobStoreFailureSubtype.putSendTimeout:
          AppErrorCode.remoteBlobPutSendOutcomeUnknown,
      RemoteBlobStoreFailureSubtype.putReceiveTimeout:
          AppErrorCode.remoteBlobPutResponseOutcomeUnknown,
      RemoteBlobStoreFailureSubtype.putHttp408:
          AppErrorCode.remoteBlobPutHttpTimeoutOutcomeUnknown,
      RemoteBlobStoreFailureSubtype.putHttp403:
          AppErrorCode.remoteBlobPutForbidden,
      RemoteBlobStoreFailureSubtype.putHttp429:
          AppErrorCode.remoteBlobPutRateLimited,
      RemoteBlobStoreFailureSubtype.putHttp4xx:
          AppErrorCode.remoteBlobPutRequestRejected,
      RemoteBlobStoreFailureSubtype.putHttp5xx:
          AppErrorCode.remoteBlobPutServiceOutcomeUnknown,
      RemoteBlobStoreFailureSubtype.wireSizeRejected:
          AppErrorCode.remoteBlobWireSizeRejected,
      RemoteBlobStoreFailureSubtype.network:
          AppErrorCode.remoteBlobNetworkOutcomeUnknown,
      RemoteBlobStoreFailureSubtype.getNotFound:
          AppErrorCode.attachmentDownloadUnavailable,
      RemoteBlobStoreFailureSubtype.getAuth:
          AppErrorCode.attachmentDownloadAuthRequired,
      RemoteBlobStoreFailureSubtype.getTimeout:
          AppErrorCode.attachmentDownloadOutcomeUnknown,
      RemoteBlobStoreFailureSubtype.getRateLimited:
          AppErrorCode.attachmentDownloadRateLimited,
      RemoteBlobStoreFailureSubtype.getHttp4xx:
          AppErrorCode.attachmentDownloadHttpRejected,
      RemoteBlobStoreFailureSubtype.getHttp5xx:
          AppErrorCode.attachmentDownloadServiceFailed,
    };
    expect(mappings.keys.toSet(), RemoteBlobStoreFailureSubtype.values.toSet());

    for (final entry in mappings.entries) {
      final error = RemoteBlobStoreException.typed(
        'private object path and response',
        subtype: entry.key,
        isRetriable: entry.key != RemoteBlobStoreFailureSubtype.unknown,
        cause: Exception('private response body'),
      );

      expect(error, isA<LoggableError>());
      expect(error.errorCode, entry.value, reason: entry.key.name);
      expect(error.fields.keys, {
        'errorCode',
        'blobAction',
        'syncPhase',
        'sourceFailureRef',
        'socketFault',
        'failureSubtype',
        'retriable',
      });
      expect(error.fields['errorCode']!.encoded, entry.value);
      expect(error.fields['blobAction']!.encoded, 'unknown');
      expect(error.fields['syncPhase']!.encoded, 'unknown');
      expect(error.fields['socketFault']!.encoded, 'other');
      expect(
        error.fields['sourceFailureRef']!.encoded,
        matches(r'^[a-f0-9]{10}$'),
      );
      expect(error.toString(), isNot(contains('private')));
      expect(error.fields['failureSubtype']!.encoded, _enumToken(entry.key));
      expect(
        error.fields['retriable']!.encoded,
        '${entry.key != RemoteBlobStoreFailureSubtype.unknown}',
      );
      expect(
        error.fields.values.map((value) => value.encoded),
        isNot(contains('private object path and response')),
      );
      expect(
        error.fields.values.map((value) => value.encoded),
        isNot(contains('private response body')),
      );
    }

    final legacy = RemoteBlobStoreException('private untyped failure');
    expect(legacy.errorCode, AppErrorCode.remoteBlobFailureUnclassified);
  });

  test('SettingsPullException maps every type and unclassified fallback', () {
    const mappings = <String, String>{
      'model_settings': AppErrorCode.settingsModelDecodeFailed,
      'web_search_settings': AppErrorCode.settingsWebSearchDecodeFailed,
      'title_gen_settings': AppErrorCode.settingsTitleGenerationDecodeFailed,
      'system_prompts': AppErrorCode.settingsSystemPromptsDecodeFailed,
      'chat_retention_settings': AppErrorCode.settingsChatRetentionDecodeFailed,
    };

    for (final entry in mappings.entries) {
      final error = SettingsPullException(
        entry.key,
        Exception('private ciphertext and account data'),
      );

      expect(error, isA<LoggableError>());
      expect(error.errorCode, entry.value, reason: entry.key);
      expect(error.fields.keys, {'settingsType'});
      expect(error.fields['settingsType']!.encoded, entry.key);
      expect(
        error.fields.values.map((value) => value.encoded),
        isNot(contains('private ciphertext and account data')),
      );
    }

    final unclassified = SettingsPullException(
      'future_settings_type',
      Exception('private data'),
    );
    expect(
      unclassified.errorCode,
      AppErrorCode.settingsDecodeFailedUnclassified,
    );
    expect(
      unclassified.fields['settingsType']!.encoded,
      'future_settings_type',
    );
  });

  test('SettingsPullUnknownException maps every type and stays distinct', () {
    const mappings = <String, String>{
      'model_settings': AppErrorCode.settingsModelPullOutcomeUnknown,
      'web_search_settings': AppErrorCode.settingsWebSearchPullOutcomeUnknown,
      'title_gen_settings':
          AppErrorCode.settingsTitleGenerationPullOutcomeUnknown,
      'system_prompts': AppErrorCode.settingsSystemPromptsPullOutcomeUnknown,
      'chat_retention_settings':
          AppErrorCode.settingsChatRetentionPullOutcomeUnknown,
    };
    final timeout = BoundedRemoteTimeout(
      eventId: LogEvents.syncPullTimedOut.id,
      budget: const Duration(seconds: 20),
      cause: TimeoutException('private network detail'),
    );

    for (final entry in mappings.entries) {
      final error = SettingsPullUnknownException(entry.key, timeout);

      expect(error, isA<LoggableError>());
      expect(error.errorCode, entry.value, reason: entry.key);
      expect(error.fields.keys, {'settingsType'});
      expect(error.fields['settingsType']!.encoded, entry.key);
      expect(
        error.errorCode,
        isNot(
          SettingsPullException(
            entry.key,
            Exception('confirmed decode failure'),
          ).errorCode,
        ),
        reason: '${entry.key} must preserve confirmed versus unknown',
      );
    }

    final unclassified = SettingsPullUnknownException(
      'future_settings_type',
      timeout,
    );
    expect(
      unclassified.errorCode,
      AppErrorCode.settingsPullOutcomeUnknownUnclassified,
    );
    expect(
      unclassified.errorCode,
      isNot(
        SettingsPullException(
          'future_settings_type',
          Exception('confirmed decode failure'),
        ).errorCode,
      ),
    );
  });

  test(
    'SyncEncryptionException is deliberately unclassified and fieldless',
    () {
      const error = SyncEncryptionException(
        'private passphrase or ciphertext detail',
      );

      expect(error, isA<LoggableError>());
      expect(error.errorCode, AppErrorCode.syncEncryptionFailureUnclassified);
      expect(error.fields, isEmpty);
    },
  );

  test('SyncOwnershipException maps every public guard failure safely', () {
    final actions = <SyncOwnershipFailure, void Function()>{
      SyncOwnershipFailure.partitionNotReady: () {
        SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('same-user'),
          currentSupabaseUserId: () => 'same-user',
          partitionStatus: () => LocalDataPartitionStatus.switching,
        ).requireOwnedAuthenticatedPartition();
      },
      SyncOwnershipFailure.guestPartition: () {
        SyncIdentityGuard(
          identity: const LocalDataIdentity.guest(),
          currentSupabaseUserId: () => 'session-user',
        ).requireOwnedAuthenticatedPartition();
      },
      SyncOwnershipFailure.noAuthenticatedSession: () {
        SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('partition-user'),
          currentSupabaseUserId: () => null,
        ).requireOwnedAuthenticatedPartition();
      },
      SyncOwnershipFailure.identityMismatch: () {
        SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('partition-user'),
          currentSupabaseUserId: () => 'different-session-user',
        ).requireOwnedAuthenticatedPartition();
      },
      SyncOwnershipFailure.explicitConfirmationRequired: () {
        SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('same-user'),
          currentSupabaseUserId: () => 'same-user',
          syncConfirmationRequired: true,
        ).requireOwnedAuthenticatedPartition();
      },
    };
    const mappings = <SyncOwnershipFailure, String>{
      SyncOwnershipFailure.partitionNotReady:
          AppErrorCode.syncPartitionNotReady,
      SyncOwnershipFailure.guestPartition:
          AppErrorCode.syncGuestPartitionBlocked,
      SyncOwnershipFailure.noAuthenticatedSession:
          AppErrorCode.syncAuthenticatedSessionMissing,
      SyncOwnershipFailure.identityMismatch: AppErrorCode.syncIdentityMismatch,
      SyncOwnershipFailure.explicitConfirmationRequired:
          AppErrorCode.syncConfirmationRequired,
    };

    for (final entry in actions.entries) {
      final error = _captureSyncOwnershipException(entry.value);

      expect(error, isA<LoggableError>());
      expect(error.errorCode, mappings[entry.key], reason: entry.key.name);
      expect(error.fields.keys, {'ownershipFailure'});
      expect(error.fields['ownershipFailure']!.encoded, _enumToken(entry.key));
      expect(
        error.fields.values.map((value) => value.encoded),
        isNot(contains('partition-user')),
      );
      expect(
        error.fields.values.map((value) => value.encoded),
        isNot(contains('different-session-user')),
      );
    }
  });
}

Future<BoundedRemoteTimeout> _boundedTimeoutFor(LogEvent event) async {
  try {
    await boundedRemote<void>(
      Completer<void>().future,
      event: event,
      within: const Duration(milliseconds: 1),
    );
  } on BoundedRemoteTimeout catch (error) {
    return error;
  }
  throw StateError('Expected boundedRemote to time out');
}

SyncOwnershipException _captureSyncOwnershipException(void Function() action) {
  try {
    action();
  } on SyncOwnershipException catch (error) {
    return error;
  }
  throw StateError('Expected SyncIdentityGuard to reject the operation');
}

String _enumToken(Enum value) {
  return value.name
      .replaceAllMapped(
        RegExp(r'([a-z0-9])([A-Z])'),
        (match) => '${match.group(1)}_${match.group(2)}',
      )
      .toLowerCase();
}
