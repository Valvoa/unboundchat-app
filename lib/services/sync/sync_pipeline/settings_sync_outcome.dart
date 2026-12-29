// SPDX-License-Identifier: MIT
import '../../../core/errors/exceptions.dart';
import '../../logging/log_fields.dart';
import '../api_key_sync_service.dart';
import '../settings_sync_service.dart';

/// Carries the existing settings result across the void post-sync callback.
/// Settings run on every cycle, so retaining this batch in partial completion
/// leaves its original reconciliation and timestamp obligations available.
final class SettingsSyncIncomplete with LoggableError implements Exception {
  const SettingsSyncIncomplete(this.result);

  final SettingsSyncResult result;

  bool get outcomeUnknown => result.apiKeyResult == ApiKeyPushResult.unknown;

  /// Device sync is switched off here, so the keys were deliberately left
  /// alone and nothing else in the batch fell short: there is no failed item.
  bool get blockedOnlyByDisabledDeviceSync =>
      result.apiKeyResult == ApiKeyPushResult.blocked &&
      result.apiKeyBlockedReason == 'device_sync_disabled' &&
      result.error == null &&
      result.pushConflict == null;

  @override
  String get errorCode => outcomeUnknown
      ? AppErrorCode.remoteOperationOutcomeUnknownUnclassified
      : AppErrorCode.syncSettingsUploadUnconfirmed;

  @override
  Map<String, LogValue> get fields => {
    'settingsPushed': LogValue.count(result.settingsPushed),
    'settingsPulled': LogValue.count(result.settingsPulled),
    if (result.apiKeyResult case final outcome?)
      'apiKeyOutcome': LogValue.name(outcome),
    'retryState': LogValue.token(
      outcomeUnknown ? 'outcome_unknown' : 'on_resume',
    ),
  };

  @override
  String toString() => errorCode;
}
