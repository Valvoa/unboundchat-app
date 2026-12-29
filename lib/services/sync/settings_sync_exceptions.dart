// SPDX-License-Identifier: MIT
import '../../core/errors/exceptions.dart';
import '../logging/log_fields.dart';

/// A cloud settings value existed but could not be safely decoded.
///
/// This is distinct from a missing cloud value: callers must stop the current
/// type's reconciliation rather than treating the pull as empty and pushing a
/// potentially stale local value over it.
class SettingsPullException with LoggableError implements Exception {
  final String settingsType;
  final Object cause;

  const SettingsPullException(this.settingsType, this.cause);

  @override
  String get errorCode => switch (settingsType) {
    'model_settings' => AppErrorCode.settingsModelDecodeFailed,
    'web_search_settings' => AppErrorCode.settingsWebSearchDecodeFailed,
    'title_gen_settings' => AppErrorCode.settingsTitleGenerationDecodeFailed,
    'system_prompts' => AppErrorCode.settingsSystemPromptsDecodeFailed,
    'chat_retention_settings' => AppErrorCode.settingsChatRetentionDecodeFailed,
    _ => AppErrorCode.settingsDecodeFailedUnclassified,
  };

  @override
  Map<String, LogValue> get fields => {
    'settingsType': LogValue.token(settingsType),
  };

  @override
  String toString() => 'SettingsPullException: Failed to decode $settingsType';
}

/// A cloud settings read did not establish whether a value exists.
///
/// The remote value may exist and may be newer than local state, so callers
/// must skip this type for the current cycle instead of treating it as absent.
class SettingsPullUnknownException with LoggableError implements Exception {
  final String settingsType;
  final Object cause;

  const SettingsPullUnknownException(this.settingsType, this.cause);

  @override
  String get errorCode => switch (settingsType) {
    'model_settings' => AppErrorCode.settingsModelPullOutcomeUnknown,
    'web_search_settings' => AppErrorCode.settingsWebSearchPullOutcomeUnknown,
    'title_gen_settings' =>
      AppErrorCode.settingsTitleGenerationPullOutcomeUnknown,
    'system_prompts' => AppErrorCode.settingsSystemPromptsPullOutcomeUnknown,
    'chat_retention_settings' =>
      AppErrorCode.settingsChatRetentionPullOutcomeUnknown,
    _ => AppErrorCode.settingsPullOutcomeUnknownUnclassified,
  };

  @override
  Map<String, LogValue> get fields => {
    'settingsType': LogValue.token(settingsType),
  };

  @override
  String toString() =>
      'SettingsPullUnknownException: Pull outcome unknown for $settingsType';
}

/// The cloud persona changed after it was read for a merge.
class SettingsPushConflictException implements Exception {
  const SettingsPushConflictException();

  @override
  String toString() => 'SettingsPushConflictException: system_prompts';
}

/// A boolean upload refusal carries no proof of a confirmed remote failure.
/// Keep it visible and retryable without inventing its underlying cause.
class SettingsUploadUnconfirmed with LoggableError implements Exception {
  const SettingsUploadUnconfirmed(this.settingsType);

  final String settingsType;

  @override
  String get errorCode => AppErrorCode.syncSettingsUploadUnconfirmed;

  @override
  Map<String, LogValue> get fields => {
    'settingsType': LogValue.token(settingsType),
  };

  @override
  String toString() => '$settingsType upload failed';
}
