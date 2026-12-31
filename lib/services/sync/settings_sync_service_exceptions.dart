// SPDX-License-Identifier: MIT
part of 'settings_sync_service.dart';

/// Result of a settings sync operation
class SettingsSyncResult with LoggableError {
  final bool success;
  final int settingsPushed;
  final int settingsPulled;
  final Set<String> pulledTypes;
  final String? error;

  /// Present when persona writes lost the same race three times.
  final SettingsPushConflictException? pushConflict;

  /// Preserves an unknown or blocked key operation even if other settings land.
  final ApiKeyPushResult? apiKeyResult;

  /// Content-free refusal evidence from the same API-key invocation.
  final String? apiKeyBlockedReason;

  const SettingsSyncResult({
    required this.success,
    this.settingsPushed = 0,
    this.settingsPulled = 0,
    this.pulledTypes = const {},
    this.error,
    this.pushConflict,
    this.apiKeyResult,
    this.apiKeyBlockedReason,
  });

  @override
  String get errorCode => switch (apiKeyResult) {
    ApiKeyPushResult.blocked => AppErrorCode.syncSettingsStateInvalid,
    ApiKeyPushResult.unknown =>
      AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
    _ => AppErrorCode.syncSettingsUploadUnconfirmed,
  };

  @override
  Map<String, LogValue> get fields => {
    'settingsPushed': LogValue.count(settingsPushed),
    'settingsPulled': LogValue.count(settingsPulled),
    if (apiKeyResult case final outcome?)
      'apiKeyOutcome': LogValue.name(outcome),
    if (apiKeyBlockedReason case final reason?)
      'apiKeyBlockedReason': LogValue.token(reason),
    'retryState': LogValue.token(
      apiKeyResult == ApiKeyPushResult.unknown
          ? 'outcome_unknown'
          : 'on_resume',
    ),
  };

  factory SettingsSyncResult.success({
    int pushed = 0,
    int pulled = 0,
    Set<String> pulledTypes = const {},
  }) => SettingsSyncResult(
    success: true,
    settingsPushed: pushed,
    settingsPulled: pulled,
    pulledTypes: pulledTypes,
  );

  factory SettingsSyncResult.withApiKeys({
    required ApiKeyPushResult? outcome,
    String? blockedReason,
    int pushed = 0,
    int pulled = 0,
    Set<String> pulledTypes = const {},
  }) => SettingsSyncResult(
    success:
        outcome == null ||
        outcome == ApiKeyPushResult.pushed ||
        outcome == ApiKeyPushResult.pulled ||
        outcome == ApiKeyPushResult.unchanged,
    error: outcome == ApiKeyPushResult.failed ? 'API-key upload failed' : null,
    apiKeyResult: outcome,
    apiKeyBlockedReason: blockedReason,
    settingsPushed: pushed,
    settingsPulled: pulled,
    pulledTypes: pulledTypes,
  );

  factory SettingsSyncResult.failure(
    String error, {
    ApiKeyPushResult? apiKeyResult,
    String? apiKeyBlockedReason,
    SettingsPushConflictException? pushConflict,
    int pushed = 0,
    int pulled = 0,
    Set<String> pulledTypes = const {},
  }) => SettingsSyncResult(
    success: false,
    error: error,
    apiKeyResult: apiKeyResult,
    apiKeyBlockedReason: apiKeyBlockedReason,
    pushConflict: pushConflict,
    settingsPushed: pushed,
    settingsPulled: pulled,
    pulledTypes: pulledTypes,
  );
}

class _SettingsPushOutcome {
  const _SettingsPushOutcome.pushed(this.contentHash);
  const _SettingsPushOutcome._skipped() : contentHash = null;

  static const skipped = _SettingsPushOutcome._skipped();
  final String? contentHash;
  bool get pushed => contentHash != null;
}

/// Outcome of one debounced settings push.
///
/// [skipped] means there was nothing to send — an empty export, or a type
/// this build does not know. It is deliberately distinct from [failed]:
/// re-queueing a type that can never succeed would leave the pending set
/// permanently non-empty and retry it on every later drain.
enum _DebouncedPushOutcome { pushed, skipped, failed, timedOut }

extension _SettingsBatchOutcome on SettingsSyncOrchestrator {
  /// "Off" skips this type quietly; an unreadable switch leaves it incomplete.
  Future<bool> _syncIsOff(String settingsType) async {
    final storage = _ref.read(secureStorageProvider);
    final consent = await readDeviceSyncConsent(
      () => storage.read('sync_enabled'),
      'settings_sync',
      diagnosticScope: storage,
    );
    if (!consent.readable) throw SettingsUploadUnconfirmed(settingsType);
    return consent.value == 'false';
  }

  Future<ApiKeyPushResult> _pushApiKeys({required int attempt}) async {
    final result = await _apiKeySyncService.pushApiKeysWithResult();
    if (result == ApiKeyPushResult.failed) {
      AppLogger.instance.event(
        LogEvents.syncPushDegraded,
        fields: {
          ..._logFields(
            'api_keys',
            reason: 'upload_failed',
            state: attempt < 2 ? 'retry_after_settings' : 'deferred_next_cycle',
          ),
          'attempt': LogValue.count(attempt),
        },
      );
    }
    return result;
  }

  void _reportApiKeyIncompleteCycle(SettingsSyncResult result) {
    AppLogger.instance.event(
      result.apiKeyResult == ApiKeyPushResult.unknown
          ? LogEvents.syncCycleTimedOut
          : LogEvents.syncCycleDegraded,
      fields: {
        ..._logFields(
          null,
          pushedCount: result.settingsPushed,
          pulledCount: result.settingsPulled,
        ),
        'errorCode': LogValue.errorCode(result.errorCode),
        ...result.fields,
      },
    );
  }

  void _reportIncompleteCycle(
    Object error, {
    required int pushed,
    required int pulled,
  }) {
    AppLogger.instance.event(
      error is SettingsPullUnknownException ||
              error is SettingsUploadUnconfirmed
          ? LogEvents.syncCycleDegraded
          : error is BoundedRemoteTimeout
          ? LogEvents.syncCycleTimedOut
          : LogEvents.syncCycleFailed,
      fields: {
        ..._logFields(null, pushedCount: pushed, pulledCount: pulled),
        ...syncCycleFailureFields(
          error,
          stateCode: AppErrorCode.syncSettingsStateInvalid,
        ),
      },
      error: error,
    );
  }

  SettingsSyncResult _incompleteSettingsResult(
    List<Object> errors, {
    ApiKeyPushResult? apiKeyResult,
    String? apiKeyBlockedReason,
    int pushed = 0,
    int pulled = 0,
    Set<String> pulledTypes = const {},
  }) => SettingsSyncResult.failure(
    errors.first.toString(),
    apiKeyResult: apiKeyResult,
    apiKeyBlockedReason: apiKeyBlockedReason,
    pushConflict: errors.whereType<SettingsPushConflictException>().firstOrNull,
    pushed: pushed,
    pulled: pulled,
    pulledTypes: pulledTypes,
  );
}
