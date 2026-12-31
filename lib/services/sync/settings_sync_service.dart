// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../core/async/bounded.dart';
import '../../core/config/supabase_providers.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';

import '../../features/chat/data/providers/web_search_settings_provider.dart';
import '../../features/models/data/providers/model_settings_provider.dart';
import '../../features/settings/data/repositories/system_prompt_repository.dart';
import '../helpers/helper_model_notifier.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../retention/chat_retention_provider.dart';
import '../storage/secure_storage_provider.dart';
import '../subscription/subscription_providers.dart';
import 'api_key_sync_service.dart';
import 'bounded_postgrest.dart';
import 'settings_sync_exceptions.dart';
import 'sync_auth_service.dart';
import 'sync_encryption_service.dart';
import 'sync_identity_guard.dart';
import 'sync_log.dart';
import 'sync_providers.dart';
import 'sync_scheduler_consent.dart';
import 'settings_batch_recovery.dart';

export 'settings_sync_exceptions.dart'
    show
        SettingsPullException,
        SettingsPullUnknownException,
        SettingsPushConflictException,
        SettingsUploadUnconfirmed;

part 'settings_sync_service_debounced_push.dart';
part 'settings_sync_service_persona_push.dart';
part 'settings_sync_service_exceptions.dart';

Map<String, LogValue> _logFields(
  String? settingsType, {
  String entityType = 'settings',
  String? stage,
  String? reason,
  String? state,
  String? mode,
  int? itemCount,
  int? pushedCount,
  int? pulledCount,
}) => {
  'entityType': LogValue.token(entityType),
  if (settingsType != null) 'settingsType': LogValue.token(settingsType),
  if (stage != null) 'stage': LogValue.token(stage),
  if (reason != null) 'reason': LogValue.token(reason),
  if (state != null) 'state': LogValue.token(state),
  if (mode != null) 'mode': LogValue.token(mode),
  if (itemCount != null) 'itemCount': LogValue.count(itemCount),
  if (pushedCount != null) 'pushedCount': LogValue.count(pushedCount),
  if (pulledCount != null) 'pulledCount': LogValue.count(pulledCount),
};

/// Service for syncing app settings between devices
///
/// Settings are stored in the user_sync_profiles table in encrypted columns.
/// This approach:
/// 1. Keeps all settings with the user profile (no extra tables)
/// 2. Uses the same E2E encryption as other sync data
/// 3. Syncs automatically when sync is triggered
///
/// Synced settings:
/// - Model settings (temperature, top_p, etc. per model)
/// - Web search settings (max results, context size, etc.)
/// - Helper model settings (chat naming, transcription, playback)
/// - System prompts (custom user-created prompts)
/// - Chat retention settings (auto-delete period, exclude bookmarked)
class SettingsSyncService {
  final SyncEncryptionService _encryption;
  final SyncAuthService _auth;
  final SupabaseClient _supabase;
  final bool Function() _canWrite;
  final SyncTimeouts _timeouts;
  final Uuid _uuid = const Uuid();
  late final SyncIdentityGuard _ownershipGuard;

  SettingsSyncService({
    required SyncEncryptionService encryption,
    required SyncAuthService auth,
    SupabaseClient? supabase,
    bool Function()? canWrite,
    SyncIdentityGuard? ownershipGuard,
    SyncTimeouts timeouts = const SyncTimeouts(),
  }) : _encryption = encryption,
       _auth = auth,
       _supabase = supabase ?? backendClient(),
       _canWrite = canWrite ?? (() => true),
       _timeouts = timeouts {
    _ownershipGuard =
        ownershipGuard ??
        SyncIdentityGuard.fromCurrentSession(
          currentSupabaseUserId: () => _supabase.auth.currentUser?.id,
        );
  }

  Future<T> _boundedSettingsRead<T>(
    Future<T> operation, {
    required String operationName,
    String? settingsType,
  }) {
    return boundedRemote(
      operation,
      event: LogEvents.syncPullTimedOut,
      within: _timeouts.read,
      fields: {
        'entityType': LogValue.token('settings'),
        'operation': LogValue.token(operationName),
        if (settingsType != null) 'settingsType': LogValue.token(settingsType),
        'budget': LogValue.elapsed(_timeouts.read),
      },
    );
  }

  Future<T> _boundedSettingsWrite<T>(
    Future<T> operation, {
    required String operationName,
    String? settingsType,
  }) {
    return boundedRemote(
      operation,
      event: LogEvents.syncPushTimedOut,
      within: _timeouts.write,
      fields: {
        'entityType': LogValue.token('settings'),
        'operation': LogValue.token(operationName),
        if (settingsType != null) 'settingsType': LogValue.token(settingsType),
        'budget': LogValue.elapsed(_timeouts.write),
      },
    );
  }

  // ============================================================
  // SYNC VERSION INCREMENT - Triggers realtime on other devices
  // ============================================================

  /// Increment sync_version to notify other devices of settings changes.
  /// This triggers the realtime subscription on other devices.
  Future<void> incrementSyncVersionForSettings() async {
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    if (!_canWrite()) {
      return;
    }

    final userId = _auth.userId;
    if (userId == null) {
      AppLogger.instance.event(
        LogEvents.syncVersionTrace,
        fields: {'reason': LogValue.token('not_authenticated')},
      );
      return;
    }
    if (!await _auth.ensureCurrentResetGeneration()) {
      return;
    }
    final requestId = _uuid.v4();

    try {
      // Use RPC for atomic increment if available
      try {
        await _boundedSettingsWrite(
          _supabase.rpc(
            'increment_sync_version',
            params: {'p_user_id': userId, 'p_request_id': requestId},
          ),
          operationName: 'version_increment_rpc',
        );
        AppLogger.instance.event(LogEvents.syncVersionObserved);
        return;
        // log-hygiene: ignore boundedRemote emitted the one line for this outcome
      } on BoundedRemoteTimeout {
        // The non-idempotent increment may already have landed. A manual
        // fallback could increment a second time, so defer to the next cycle.
        return;
      } catch (rpcError) {
        // RPC not available, fall back to manual increment
        AppLogger.instance.event(LogEvents.syncVersionTrace, error: rpcError);
      }

      // Fallback: manual read-then-increment
      final profile = await _boundedSettingsRead(
        _supabase
            .from('user_sync_profiles')
            .select('sync_version')
            .eq('id', userId)
            .maybeSingle(),
        operationName: 'version_fallback_read',
      );

      final currentVersion = (profile?['sync_version'] as int?) ?? 0;
      await _boundedSettingsWrite(
        _supabase
            .from('user_sync_profiles')
            .update({'sync_version': currentVersion + 1})
            .eq('id', userId),
        operationName: 'version_fallback_write',
      );

      AppLogger.instance.event(LogEvents.syncVersionObserved);
      // log-hygiene: ignore boundedRemote emitted the one line for this outcome
    } on BoundedRemoteTimeout {
      // The fallback read or write is unknown; the next cycle will recover.
      return;
    } catch (e, stackTrace) {
      // Don't fail the entire operation if version increment fails
      // Worst case: 15-minute periodic sync will catch changes
      AppLogger.instance.event(
        LogEvents.syncVersionFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }

  // ============================================================
  // MODEL SETTINGS
  // ============================================================

  /// Push model settings to cloud
  Future<bool> pushModelSettings(Map<String, dynamic> settings) async {
    return _pushSettings(
      settingsType: 'model_settings',
      data: settings,
      encryptedColumn: 'encrypted_model_settings',
      nonceColumn: 'model_settings_nonce',
      revisionColumn: 'model_settings_revision',
    );
  }

  /// Pull model settings from cloud
  Future<Map<String, dynamic>?> pullModelSettings() async {
    return _pullSettings(
      settingsType: 'model_settings',
      encryptedColumn: 'encrypted_model_settings',
      nonceColumn: 'model_settings_nonce',
      revisionColumn: 'model_settings_revision',
    );
  }

  // ============================================================
  // WEB SEARCH SETTINGS
  // ============================================================

  /// Push web search settings to cloud
  Future<bool> pushWebSearchSettings(Map<String, dynamic> settings) async {
    return _pushSettings(
      settingsType: 'web_search_settings',
      data: settings,
      encryptedColumn: 'encrypted_web_search_settings',
      nonceColumn: 'web_search_settings_nonce',
      revisionColumn: 'web_search_settings_revision',
    );
  }

  /// Pull web search settings from cloud
  Future<Map<String, dynamic>?> pullWebSearchSettings() async {
    return _pullSettings(
      settingsType: 'web_search_settings',
      encryptedColumn: 'encrypted_web_search_settings',
      nonceColumn: 'web_search_settings_nonce',
      revisionColumn: 'web_search_settings_revision',
    );
  }

  // ============================================================
  // HELPER MODEL SETTINGS (reuses title_gen columns to avoid migration)
  // ============================================================

  /// Push helper model settings to cloud
  Future<bool> pushHelperModelSettings(Map<String, dynamic> settings) async {
    return _pushSettings(
      settingsType: 'title_gen_settings',
      data: settings,
      encryptedColumn: 'encrypted_title_gen_settings',
      nonceColumn: 'title_gen_settings_nonce',
      revisionColumn: 'title_gen_settings_revision',
    );
  }

  /// Pull helper model settings from cloud
  Future<Map<String, dynamic>?> pullHelperModelSettings() async {
    return _pullSettings(
      settingsType: 'title_gen_settings',
      encryptedColumn: 'encrypted_title_gen_settings',
      nonceColumn: 'title_gen_settings_nonce',
      revisionColumn: 'title_gen_settings_revision',
    );
  }

  // ============================================================
  // SYSTEM PROMPTS
  // ============================================================

  /// Push system prompts to cloud
  Future<bool> pushSystemPrompts(Map<String, dynamic> document) async {
    return _pushSettings(
      settingsType: 'system_prompts',
      data: {
        ...document,
        'synced_at': DateTime.now().toUtc().toIso8601String(),
      },
      encryptedColumn: 'encrypted_system_prompts',
      nonceColumn: 'system_prompts_nonce',
      revisionColumn: 'system_prompts_revision',
    );
  }

  /// Writes personas only if the cloud still has the revision that was merged.
  Future<bool> pushSystemPromptsIfRevision(
    Map<String, dynamic> document,
    int expectedRevision,
  ) => _pushSettings(
    settingsType: 'system_prompts',
    data: document,
    encryptedColumn: 'encrypted_system_prompts',
    nonceColumn: 'system_prompts_nonce',
    revisionColumn: 'system_prompts_revision',
    expectedRevision: expectedRevision,
  );

  /// Reads the persona document and its revision in one cloud request.
  Future<({Map<String, dynamic>? document, int revision})?>
  pullSystemPromptsSnapshot() async {
    int? revision;
    final document = await _pullSettings(
      settingsType: 'system_prompts',
      encryptedColumn: 'encrypted_system_prompts',
      nonceColumn: 'system_prompts_nonce',
      revisionColumn: 'system_prompts_revision',
      failOnReadError: true,
      onRevision: (value) => revision = value,
    );
    final observedRevision = revision;
    return observedRevision == null
        ? null
        : (document: document, revision: observedRevision);
  }

  /// Pull system prompts from cloud
  /// Returns the full wrapper map (including synced_at) so that
  /// _syncWithTimestamp can extract the cloud timestamp for comparison.
  Future<Map<String, dynamic>?> pullSystemPrompts() async {
    return _pullSettings(
      settingsType: 'system_prompts',
      encryptedColumn: 'encrypted_system_prompts',
      nonceColumn: 'system_prompts_nonce',
      revisionColumn: 'system_prompts_revision',
      failOnReadError: true,
    );
  }

  // ============================================================
  // CHAT RETENTION SETTINGS
  // ============================================================

  /// Push chat retention settings to cloud
  Future<bool> pushChatRetentionSettings(Map<String, dynamic> settings) async {
    return _pushSettings(
      settingsType: 'chat_retention_settings',
      data: settings,
      encryptedColumn: 'encrypted_chat_retention_settings',
      nonceColumn: 'chat_retention_settings_nonce',
      revisionColumn: 'chat_retention_settings_revision',
    );
  }

  /// Pull chat retention settings from cloud
  Future<Map<String, dynamic>?> pullChatRetentionSettings() async {
    return _pullSettings(
      settingsType: 'chat_retention_settings',
      encryptedColumn: 'encrypted_chat_retention_settings',
      nonceColumn: 'chat_retention_settings_nonce',
      revisionColumn: 'chat_retention_settings_revision',
    );
  }

  // ============================================================
  // GENERIC HELPERS
  // ============================================================

  /// Generic push settings method
  Future<bool> _pushSettings({
    required String settingsType,
    required Map<String, dynamic> data,
    required String encryptedColumn,
    required String nonceColumn,
    required String revisionColumn,
    int? expectedRevision,
  }) async {
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    if (!_canWrite()) {
      AppLogger.instance.event(
        LogEvents.syncPushTrace,
        fields: _logFields(settingsType, reason: 'no_write_access'),
      );
      return false;
    }

    if (!_encryption.isInitialized) {
      AppLogger.instance.event(
        LogEvents.syncPushTrace,
        fields: _logFields(settingsType, reason: 'encryption_not_ready'),
      );
      return false;
    }

    final userId = _auth.userId;
    if (userId == null) {
      AppLogger.instance.event(
        LogEvents.syncPushTrace,
        fields: _logFields(settingsType, reason: 'not_authenticated'),
      );
      return false;
    }
    if (!await _auth.ensureCurrentResetGeneration()) {
      return false;
    }

    try {
      final profile = expectedRevision == null
          ? await _boundedSettingsRead(
              _supabase
                  .from('user_sync_profiles')
                  .select(revisionColumn)
                  .eq('id', userId)
                  .maybeSingle(),
              operationName: 'push_revision_read',
              settingsType: settingsType,
            )
          : null;
      if (expectedRevision == null && profile == null) {
        AppLogger.instance.event(
          LogEvents.syncPushTrace,
          fields: _logFields(settingsType, reason: 'profile_missing'),
        );
        return false;
      }
      final currentRevision =
          expectedRevision ?? (profile![revisionColumn] as num?)?.toInt() ?? 0;
      final nextRevision = currentRevision + 1;

      // Add sync timestamp (always UTC so cross-device comparisons are
      // unambiguous — see settings_sync_service `_syncWithTimestamp`)
      final dataWithTimestamp = {
        ...data,
        'synced_at': DateTime.now().toUtc().toIso8601String(),
      };

      // Encrypt settings
      final context = SyncCiphertextContext(
        ownerUserId: userId,
        recordType: 'user_sync_profiles.$encryptedColumn',
        recordId: userId,
        revision: nextRevision,
      );
      final encrypted = await _encryption.encryptJson(
        dataWithTimestamp,
        context: context,
      );

      final updated = await _boundedSettingsWrite(
        _supabase
            .from('user_sync_profiles')
            .update({
              encryptedColumn: encrypted.encryptedContent,
              nonceColumn: encrypted.nonce,
              revisionColumn: nextRevision,
              'updated_at': DateTime.now().toUtc().toIso8601String(),
            })
            .eq('id', userId)
            .eq(revisionColumn, currentRevision)
            .select(revisionColumn),
        operationName: 'push_profile_cas',
        settingsType: settingsType,
      );
      if (updated.isEmpty) {
        AppLogger.instance.event(
          LogEvents.syncPushObserved,
          fields: _logFields(settingsType, state: 'concurrent_change'),
        );
        if (expectedRevision != null) {
          throw const SettingsPushConflictException();
        }
        return false;
      }
      AppLogger.instance.event(
        LogEvents.syncPushOk,
        fields: _logFields(settingsType),
      );
      return true;
    } on BoundedRemoteTimeout {
      rethrow;
    } on SettingsPushConflictException {
      rethrow;
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncPushFailed,
        fields: _logFields(settingsType),
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return false;
    }
  }

  /// Generic pull settings method
  Future<Map<String, dynamic>?> _pullSettings({
    required String settingsType,
    required String encryptedColumn,
    required String nonceColumn,
    required String revisionColumn,
    bool failOnReadError = false,
    void Function(int)? onRevision,
  }) async {
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    if (!_encryption.isInitialized) {
      AppLogger.instance.event(
        LogEvents.syncPullTrace,
        fields: _logFields(settingsType, reason: 'encryption_not_ready'),
      );
      return null;
    }

    final userId = _auth.userId;
    if (userId == null) {
      AppLogger.instance.event(
        LogEvents.syncPullTrace,
        fields: _logFields(settingsType, reason: 'not_authenticated'),
      );
      return null;
    }

    try {
      // Get encrypted settings from cloud
      final response = await _boundedSettingsRead(
        _supabase
            .from('user_sync_profiles')
            .select('$encryptedColumn, $nonceColumn, $revisionColumn')
            .eq('id', userId)
            .maybeSingle(),
        operationName: 'pull_profile_read',
        settingsType: settingsType,
      );

      if (response == null) {
        AppLogger.instance.event(
          LogEvents.syncPullTrace,
          fields: _logFields(settingsType, reason: 'profile_missing'),
        );
        return null;
      }

      final encryptedContent = response[encryptedColumn] as String?;
      final nonce = response[nonceColumn] as String?;
      final revision = (response[revisionColumn] as num?)?.toInt() ?? 0;
      onRevision?.call(revision);

      if (encryptedContent == null || nonce == null) {
        AppLogger.instance.event(
          LogEvents.syncPullTrace,
          fields: _logFields(settingsType, reason: 'cloud_value_missing'),
        );
        return null;
      }

      // Decrypt settings
      final encrypted = EncryptedSyncData(
        encryptedContent: encryptedContent,
        nonce: nonce,
      );
      final Map<String, dynamic> settings;
      try {
        settings = await _encryption.decryptJson(
          encrypted,
          context: SyncCiphertextContext(
            ownerUserId: userId,
            recordType: 'user_sync_profiles.$encryptedColumn',
            recordId: userId,
            revision: revision,
          ),
        );
      } catch (e, stackTrace) {
        AppLogger.instance.event(
          LogEvents.syncPullFailed,
          fields: _logFields(settingsType, stage: 'decode'),
          error: e,
          stackTrace: stackTrace,
        );
        throw SettingsPullException(settingsType, e);
      }

      AppLogger.instance.event(
        LogEvents.syncPullOk,
        fields: _logFields(settingsType),
      );
      return settings;
    } on SettingsPullException {
      rethrow;
    } on BoundedRemoteTimeout catch (error) {
      throw SettingsPullUnknownException(settingsType, error);
    } catch (e, stackTrace) {
      if (SyncLog.isNetworkError(e)) {
        // Offline / DNS failure — expected and self-healing on reconnect.
        // Log a quiet, stack-free breadcrumb at INFO so an offline episode
        // does not spew ERROR + stack traces (and does not reach the
        // analytics remote sink, which only receives warnings/errors).
        AppLogger.instance.event(
          LogEvents.syncPullObserved,
          fields: _logFields(settingsType, state: 'offline'),
          error: e,
        );
      } else {
        AppLogger.instance.event(
          LogEvents.syncPullFailed,
          fields: _logFields(settingsType),
          error: e,
          stackTrace: stackTrace,
        );
      }
      // Absence is only established by a successful read. A failed read must
      // never authorize writing over a value that could not be reconciled.
      if (failOnReadError) rethrow;
      throw SettingsPullUnknownException(settingsType, e);
    }
  }

  /// Check if cloud has any settings data
  Future<bool> hasCloudSettings() async {
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    final userId = _auth.userId;
    if (userId == null) return false;

    try {
      final response = await _boundedSettingsRead(
        _supabase
            .from('user_sync_profiles')
            .select('''
              encrypted_model_settings,
              encrypted_web_search_settings,
              encrypted_title_gen_settings,
              encrypted_system_prompts,
              encrypted_chat_retention_settings
            ''')
            .eq('id', userId)
            .maybeSingle(),
        operationName: 'cloud_settings_presence_read',
      );

      if (response == null) return false;

      return response['encrypted_model_settings'] != null ||
          response['encrypted_web_search_settings'] != null ||
          response['encrypted_title_gen_settings'] != null ||
          response['encrypted_system_prompts'] != null ||
          response['encrypted_chat_retention_settings'] != null;
    } on BoundedRemoteTimeout {
      rethrow;
    } catch (e) {
      return false;
    }
  }
}

/// Provider for settings sync service
final settingsSyncServiceProvider = Provider<SettingsSyncService>((ref) {
  ref.watch(syncEncryptionProvider);
  final encryption = ref.read(syncEncryptionProvider.notifier);
  final auth = ref.watch(syncAuthProvider);

  return SettingsSyncService(
    encryption: encryption,
    auth: auth,
    ownershipGuard: ref.watch(syncIdentityGuardProvider),
    canWrite: () => ref.read(syncAccessProvider),
  );
});

// ============================================================
// SETTINGS SYNC ORCHESTRATOR
// ============================================================

/// Orchestrates syncing all settings between local storage and cloud.
///
/// This class coordinates between:
/// - SettingsSyncService (cloud I/O)
/// - Various settings providers (local data)
/// - ApiKeySyncService (API key sync)
///
/// Use this to sync all settings at once (e.g., after main sync completes).
class SettingsSyncOrchestrator {
  final Ref _ref;

  SettingsSyncOrchestrator(this._ref);

  SettingsSyncService get _syncService =>
      _ref.read(settingsSyncServiceProvider);

  ApiKeySyncService get _apiKeySyncService =>
      _ref.read(apiKeySyncServiceProvider);

  /// Push all local settings to cloud
  ///
  /// [skipTypes] - Set of setting types to skip (e.g., settings that were just
  /// pulled from cloud and don't need to be pushed back).
  Future<SettingsSyncResult> pushAllSettings({
    Set<String> skipTypes = const {},
  }) async {
    if (!_ref.read(syncAccessProvider)) {
      AppLogger.instance.event(
        LogEvents.syncPushObserved,
        fields: _logFields(
          null,
          entityType: 'settings_batch',
          state: 'no_write_access',
        ),
      );
      return SettingsSyncResult.success();
    }

    int pushed = 0;
    int pulled = 0;
    ApiKeyPushResult? apiKeyResult;
    String? apiKeyBlockedReason;
    final errors = <Object>[];

    Future<void> push(String type, Future<bool> Function() action) async {
      try {
        if (!await action()) throw SettingsUploadUnconfirmed(type);
        pushed++;
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          error is SettingsPullUnknownException ||
                  error is SettingsUploadUnconfirmed
              ? LogEvents.syncCycleDegraded
              : error is BoundedRemoteTimeout
              ? LogEvents.syncCycleTimedOut
              : LogEvents.syncCycleFailed,
          fields: {
            ..._logFields(type),
            ...syncCycleFailureFields(
              error,
              stateCode: AppErrorCode.syncSettingsStateInvalid,
            ),
          },
          error: error,
          stackTrace: stackTrace,
        );
        errors.add(error);
      }
    }

    try {
      AppLogger.instance.event(
        LogEvents.syncPushBatchStarted,
        fields: _logFields(null),
      );

      // 1. Push API keys. A failure is retried after the other types.
      if (!skipTypes.contains('api_keys')) {
        final keyOutcome = await captureApiKeySyncOutcome(
          () => _pushApiKeys(attempt: 1),
        );
        apiKeyResult = keyOutcome.outcome;
        apiKeyBlockedReason = keyOutcome.blockedReason;
        if (apiKeyResult == ApiKeyPushResult.pushed) pushed++;
        if (apiKeyResult == ApiKeyPushResult.pulled) pulled++;
      }

      // 2. Push model settings
      if (!skipTypes.contains('model_settings')) {
        final modelSettings = _ref
            .read(modelSettingsProvider.notifier)
            .exportAllSettings();
        if (modelSettings.isNotEmpty) {
          await push(
            'model_settings',
            () => _syncService.pushModelSettings(modelSettings),
          );
        }
      }

      // 3. Push web search settings
      if (!skipTypes.contains('web_search_settings')) {
        final webSearchSettings = _ref
            .read(webSearchSettingsProvider.notifier)
            .exportToJson();
        await push(
          'web_search_settings',
          () => _syncService.pushWebSearchSettings(webSearchSettings),
        );
      }

      // 4. Push helper model settings
      if (!skipTypes.contains('title_gen_settings')) {
        final helperSettings = _ref
            .read(helperModelSettingsProvider.notifier)
            .toJson();
        await push(
          'title_gen_settings',
          () => _syncService.pushHelperModelSettings(helperSettings),
        );
      }

      // 5. Push system prompts
      if (!skipTypes.contains('system_prompts')) {
        await push('system_prompts', _pushReconciledSystemPrompts);
      }

      // 6. Push chat retention settings
      if (!skipTypes.contains('chat_retention_settings')) {
        final notifier = _ref.read(chatRetentionSettingsProvider.notifier);
        final policy = await notifier.waitForLoad();
        policy.requireCurrent();
        final retentionSettings = notifier.toJson();
        policy.requireCurrent();
        await push(
          'chat_retention_settings',
          () => _syncService.pushChatRetentionSettings(retentionSettings),
        );
      }

      if (apiKeyResult == ApiKeyPushResult.failed) {
        final keyOutcome = await captureApiKeySyncOutcome(
          () => _pushApiKeys(attempt: 2),
        );
        apiKeyResult = keyOutcome.outcome;
        apiKeyBlockedReason = keyOutcome.blockedReason;
        if (apiKeyResult == ApiKeyPushResult.pushed) pushed++;
        if (apiKeyResult == ApiKeyPushResult.pulled) pulled++;
      }

      if (errors.isNotEmpty) {
        AppLogger.instance.event(
          LogEvents.syncPushBatchDegraded,
          fields: _logFields(null, pushedCount: pushed),
        );
        return _incompleteSettingsResult(
          errors,
          apiKeyResult: apiKeyResult,
          apiKeyBlockedReason: apiKeyBlockedReason,
          pushed: pushed,
          pulled: pulled,
          pulledTypes: pulled > 0 ? {'api_keys'} : const {},
        );
      }
      final result = SettingsSyncResult.withApiKeys(
        outcome: apiKeyResult,
        blockedReason: apiKeyBlockedReason,
        pushed: pushed,
        pulled: pulled,
        pulledTypes: pulled > 0 ? {'api_keys'} : const {},
      );
      if (!result.success) {
        _reportApiKeyIncompleteCycle(result);
        return result;
      }
      AppLogger.instance.event(
        LogEvents.syncPushBatchOk,
        fields: _logFields(null, pushedCount: pushed),
      );
      return result;
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncPushFailed,
        fields: _logFields(null, entityType: 'settings_batch'),
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return SettingsSyncResult.failure(
        e.toString(),
        apiKeyResult: apiKeyResult,
        apiKeyBlockedReason: apiKeyBlockedReason,
        pushConflict: e is SettingsPushConflictException ? e : null,
      );
    }
  }

  /// Pull all settings from cloud to local
  ///
  /// Returns a [SettingsSyncResult] with [pulledTypes] containing the types
  /// of settings that were successfully pulled from cloud.
  Future<SettingsSyncResult> pullAllSettings() async {
    int pulled = 0;
    final pulledTypes = <String>{};
    ApiKeyPushResult? apiKeyResult;
    String? apiKeyBlockedReason;
    final errors = <Object>[];

    Future<void> pull(
      String type,
      Future<Map<String, dynamic>?> Function() read,
      Future<void> Function(Map<String, dynamic>) import,
    ) async {
      try {
        final data = await read();
        if (data == null) return;
        if (type == 'system_prompts' && !isSupportedPromptsDocument(data)) {
          AppLogger.instance.event(
            LogEvents.syncPullDegraded,
            fields: _logFields(type, reason: 'unsupported_document'),
          );
          return;
        }
        await import(data);
        pulled++;
        pulledTypes.add(type);
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          error is SettingsPullUnknownException ||
                  error is SettingsUploadUnconfirmed
              ? LogEvents.syncCycleDegraded
              : error is BoundedRemoteTimeout
              ? LogEvents.syncCycleTimedOut
              : LogEvents.syncCycleFailed,
          fields: {
            ..._logFields(type),
            ...syncCycleFailureFields(
              error,
              stateCode: AppErrorCode.syncSettingsStateInvalid,
            ),
          },
          error: error,
          stackTrace: stackTrace,
        );
        errors.add(error);
      }
    }

    try {
      AppLogger.instance.event(
        LogEvents.syncPullStarted,
        fields: _logFields(null, entityType: 'settings_batch'),
      );

      // 1. Pull API keys
      final keyOutcome = await captureApiKeySyncOutcome(
        () => _apiKeySyncService.reconcile(pullOnly: true),
      );
      apiKeyResult = keyOutcome.outcome;
      apiKeyBlockedReason = keyOutcome.blockedReason;
      if (apiKeyResult == ApiKeyPushResult.pulled) {
        pulled++;
        pulledTypes.add('api_keys');
      }

      await pull(
        'model_settings',
        _syncService.pullModelSettings,
        (data) =>
            _ref.read(modelSettingsProvider.notifier).importAllSettings(data),
      );
      await pull(
        'web_search_settings',
        _syncService.pullWebSearchSettings,
        (data) =>
            _ref.read(webSearchSettingsProvider.notifier).importFromJson(data),
      );
      await pull(
        'title_gen_settings',
        _syncService.pullHelperModelSettings,
        (data) =>
            _ref.read(helperModelSettingsProvider.notifier).fromJson(data),
      );
      await pull(
        'system_prompts',
        _syncService.pullSystemPrompts,
        (data) => _ref
            .read(systemPromptRepositoryProvider)
            .importPromptsDocument(data),
      );
      await pull(
        'chat_retention_settings',
        _syncService.pullChatRetentionSettings,
        (data) =>
            _ref.read(chatRetentionSettingsProvider.notifier).fromJson(data),
      );
      if (errors.isNotEmpty) {
        _reportIncompleteCycle(errors.first, pushed: 0, pulled: pulled);
        return _incompleteSettingsResult(
          errors,
          apiKeyResult: apiKeyResult,
          apiKeyBlockedReason: apiKeyBlockedReason,
          pulled: pulled,
          pulledTypes: pulledTypes,
        );
      }

      final result = SettingsSyncResult.withApiKeys(
        outcome: apiKeyResult,
        blockedReason: apiKeyBlockedReason,
        pulled: pulled,
        pulledTypes: pulledTypes,
      );
      if (!result.success) {
        _reportApiKeyIncompleteCycle(result);
        return result;
      }
      AppLogger.instance.event(
        LogEvents.syncPullOk,
        fields: _logFields(
          null,
          entityType: 'settings_batch',
          pulledCount: pulled,
        ),
      );
      return result;
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncPullFailed,
        fields: _logFields(null, entityType: 'settings_batch'),
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return SettingsSyncResult.failure(
        e.toString(),
        apiKeyResult: apiKeyResult,
        apiKeyBlockedReason: apiKeyBlockedReason,
      );
    }
  }

  /// Sync all settings using timestamp-based conflict resolution
  ///
  /// For each setting type:
  /// - Compare local timestamp vs cloud timestamp
  /// - Pull if cloud is newer, push if local is newer or same
  ///
  /// This ensures correct last-write-wins behavior across devices.
  Future<SettingsSyncResult> syncAllSettings() async {
    AppLogger.instance.event(
      LogEvents.syncCycleStarted,
      fields: _logFields(null),
    );

    if (!_ref.read(syncAccessProvider)) {
      AppLogger.instance.event(
        LogEvents.syncCycleStarted,
        fields: _logFields(null, mode: 'pull_only'),
      );
      return pullAllSettings();
    }

    int pushed = 0;
    int pulled = 0;
    ApiKeyPushResult? apiKeyResult;
    String? apiKeyBlockedReason;
    final errors = <Object>[];

    try {
      // ============================================================
      // 1. API keys reconcile against their shared agreement. A failure is
      //    retried after the other types instead of aborting them.
      // ============================================================
      final keyOutcome = await captureApiKeySyncOutcome(
        () => _pushApiKeys(attempt: 1),
      );
      apiKeyResult = keyOutcome.outcome;
      apiKeyBlockedReason = keyOutcome.blockedReason;
      if (apiKeyResult == ApiKeyPushResult.pushed) pushed++;
      if (apiKeyResult == ApiKeyPushResult.pulled) pulled++;

      // ============================================================
      // 2. Model Settings - timestamp-based sync with hash check
      // ============================================================
      final modelResult = await _syncWithTimestamp<Map<String, dynamic>>(
        settingsType: 'model_settings',
        getLocalTimestamp: () =>
            _ref.read(modelSettingsProvider.notifier).getLastSyncedAt(),
        setLocalTimestamp: (ts) =>
            _ref.read(modelSettingsProvider.notifier).setLastSyncedAt(ts),
        pullFromCloud: () => _syncService.pullModelSettings(),
        pushToCloud: () async {
          final settings = _ref
              .read(modelSettingsProvider.notifier)
              .exportAllSettings();
          if (settings.isEmpty) return _SettingsPushOutcome.skipped;
          final sentHash = computeModelSettingsHash(settings);
          return _requireSettingsPush(
            await _syncService.pushModelSettings(settings),
            'model_settings',
            sentHash,
          );
        },
        importFromCloud: (data) async {
          await _ref
              .read(modelSettingsProvider.notifier)
              .importAllSettings(data);
        },
        getCloudContentHash: computeModelSettingsHash,
        getContentHash: () async => computeModelSettingsHash(
          _ref.read(modelSettingsProvider.notifier).exportAllSettings(),
        ),
      );
      if (modelResult.pushed) pushed++;
      if (modelResult.pulled) pulled++;
      if (modelResult.error case final error?) errors.add(error);

      // ============================================================
      // 3. Web Search Settings - timestamp-based sync with hash check
      // ============================================================
      final webResult = await _syncWithTimestamp<Map<String, dynamic>>(
        settingsType: 'web_search_settings',
        getLocalTimestamp: () =>
            _ref.read(webSearchSettingsProvider.notifier).getLastSyncedAt(),
        setLocalTimestamp: (ts) =>
            _ref.read(webSearchSettingsProvider.notifier).setLastSyncedAt(ts),
        pullFromCloud: () => _syncService.pullWebSearchSettings(),
        pushToCloud: () async {
          final settings = _ref
              .read(webSearchSettingsProvider.notifier)
              .exportToJson();
          final sentHash = computeContentHash(settings);
          return _requireSettingsPush(
            await _syncService.pushWebSearchSettings(settings),
            'web_search_settings',
            sentHash,
          );
        },
        importFromCloud: (data) async {
          await _ref
              .read(webSearchSettingsProvider.notifier)
              .importFromJson(data);
        },
        getContentHash: () async => SettingsSyncOrchestrator.computeContentHash(
          _ref.read(webSearchSettingsProvider.notifier).exportToJson(),
        ),
      );
      if (webResult.pushed) pushed++;
      if (webResult.pulled) pulled++;
      if (webResult.error case final error?) errors.add(error);

      // ============================================================
      // 4. Helper Model Settings - timestamp-based sync with hash check
      // ============================================================
      final helperResult = await _syncWithTimestamp<Map<String, dynamic>>(
        settingsType: 'title_gen_settings',
        getLocalTimestamp: () =>
            _ref.read(helperModelSettingsProvider.notifier).getLastSyncedAt(),
        setLocalTimestamp: (ts) =>
            _ref.read(helperModelSettingsProvider.notifier).setLastSyncedAt(ts),
        pullFromCloud: () => _syncService.pullHelperModelSettings(),
        pushToCloud: () async {
          final settings = _ref
              .read(helperModelSettingsProvider.notifier)
              .toJson();
          final sentHash = computeContentHash(settings);
          return _requireSettingsPush(
            await _syncService.pushHelperModelSettings(settings),
            'title_gen_settings',
            sentHash,
          );
        },
        importFromCloud: (data) async {
          await _ref.read(helperModelSettingsProvider.notifier).fromJson(data);
        },
        getContentHash: () async => SettingsSyncOrchestrator.computeContentHash(
          _ref.read(helperModelSettingsProvider.notifier).toJson(),
        ),
      );
      if (helperResult.pushed) pushed++;
      if (helperResult.pulled) pulled++;
      if (helperResult.error case final error?) errors.add(error);

      // ============================================================
      // 5. System Prompts - timestamp-based sync with hash check
      // ============================================================
      ({Map<String, dynamic>? document, int revision})? promptsSnapshot;
      final promptsResult = await _syncWithTimestamp<Map<String, dynamic>>(
        settingsType: 'system_prompts',
        getLocalTimestamp: () =>
            _ref.read(systemPromptRepositoryProvider).getLastSyncedAt(),
        setLocalTimestamp: (ts) =>
            _ref.read(systemPromptRepositoryProvider).setLastSyncedAt(ts),
        pullFromCloud: () async {
          promptsSnapshot = await _syncService.pullSystemPromptsSnapshot();
          return promptsSnapshot?.document;
        },
        isReadable: isSupportedPromptsDocument,
        preparePush: _mergeCloudPromptsBeforePush,
        pushToCloud: () async {
          String? sentHash;
          return _requireSettingsPush(
            await _pushReconciledSystemPrompts(
              initialSnapshot: promptsSnapshot,
              alreadyMerged: true,
              onPushed: (hash) => sentHash = hash,
            ),
            'system_prompts',
            sentHash,
          );
        },
        importFromCloud: (data) async {
          await _ref
              .read(systemPromptRepositoryProvider)
              .importPromptsDocument(data);
        },
        getCloudContentHash: (data) =>
            SettingsSyncOrchestrator.computeContentHash(
              canonicalizePromptsDocument(data),
            ),
        getContentHash: () async => SettingsSyncOrchestrator.computeContentHash(
          await _ref
              .read(systemPromptRepositoryProvider)
              .exportPromptsDocument(),
        ),
      );
      if (promptsResult.pushed) pushed++;
      if (promptsResult.pulled) pulled++;
      if (promptsResult.error case final error?) errors.add(error);

      // ============================================================
      // 6. Chat Retention Settings - timestamp-based sync with hash check
      // ============================================================
      final retentionResult = await _syncWithTimestamp<Map<String, dynamic>>(
        settingsType: 'chat_retention_settings',
        getLocalTimestamp: () =>
            _ref.read(chatRetentionSettingsProvider.notifier).getLastSyncedAt(),
        setLocalTimestamp: (ts) => _ref
            .read(chatRetentionSettingsProvider.notifier)
            .setLastSyncedAt(ts),
        pullFromCloud: () => _syncService.pullChatRetentionSettings(),
        pushToCloud: () async {
          final settings = _ref
              .read(chatRetentionSettingsProvider.notifier)
              .toJson();
          final sentHash = computeContentHash(settings);
          return _requireSettingsPush(
            await _syncService.pushChatRetentionSettings(settings),
            'chat_retention_settings',
            sentHash,
          );
        },
        importFromCloud: (data) async {
          await _ref
              .read(chatRetentionSettingsProvider.notifier)
              .fromJson(data);
        },
        getContentHash: () async => SettingsSyncOrchestrator.computeContentHash(
          _ref.read(chatRetentionSettingsProvider.notifier).toJson(),
        ),
      );
      if (retentionResult.pushed) pushed++;
      if (retentionResult.pulled) pulled++;
      if (retentionResult.error case final error?) errors.add(error);

      if (apiKeyResult == ApiKeyPushResult.failed) {
        final keyOutcome = await captureApiKeySyncOutcome(
          () => _pushApiKeys(attempt: 2),
        );
        apiKeyResult = keyOutcome.outcome;
        apiKeyBlockedReason = keyOutcome.blockedReason;
        if (apiKeyResult == ApiKeyPushResult.pushed) pushed++;
        if (apiKeyResult == ApiKeyPushResult.pulled) pulled++;
      }

      if (errors.isNotEmpty) {
        _reportIncompleteCycle(errors.first, pushed: pushed, pulled: pulled);
        return _incompleteSettingsResult(
          errors,
          apiKeyResult: apiKeyResult,
          apiKeyBlockedReason: apiKeyBlockedReason,
          pushed: pushed,
          pulled: pulled,
        );
      }
      final result = SettingsSyncResult.withApiKeys(
        outcome: apiKeyResult,
        blockedReason: apiKeyBlockedReason,
        pushed: pushed,
        pulled: pulled,
      );
      if (!result.success) {
        _reportApiKeyIncompleteCycle(result);
        return result;
      }
      AppLogger.instance.event(
        LogEvents.syncCycleOk,
        fields: _logFields(null, pushedCount: pushed, pulledCount: pulled),
      );
      return result;
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        e is SettingsUploadUnconfirmed
            ? LogEvents.syncCycleDegraded
            : LogEvents.syncCycleFailed,
        fields: {
          ..._logFields(null),
          ...syncCycleFailureFields(
            e,
            stateCode: AppErrorCode.syncSettingsStateInvalid,
          ),
        },
        error: e,
        stackTrace: stackTrace,
      );
      return SettingsSyncResult.failure(
        e.toString(),
        apiKeyResult: apiKeyResult,
        apiKeyBlockedReason: apiKeyBlockedReason,
        pushConflict: e is SettingsPushConflictException ? e : null,
      );
    }
  }

  /// Helper for timestamp-based sync of a settings type
  ///
  /// Compares local vs cloud timestamps and decides to push or pull.
  /// Uses content hashing to avoid pushing unchanged data.
  /// Returns a record indicating whether push or pull occurred.
  Future<({bool pushed, bool pulled, Object? error})> _syncWithTimestamp<T>({
    required String settingsType,
    required Future<DateTime?> Function() getLocalTimestamp,
    required Future<void> Function(DateTime) setLocalTimestamp,
    required Future<T?> Function() pullFromCloud,
    required Future<_SettingsPushOutcome> Function() pushToCloud,
    required Future<void> Function(T) importFromCloud,
    required Future<String> Function() getContentHash,
    String Function(T)? getCloudContentHash,
    bool Function(T)? isReadable,
    Future<bool> Function(T?)? preparePush,
  }) async {
    try {
      // Normalize to UTC. Older cloud rows may still hold naive local
      // timestamps written before the UTC fix; coercing both sides keeps the
      // comparison consistent until they self-heal on next push.
      final localTimestamp = (await getLocalTimestamp())?.toUtc();

      // Fetch cloud data to check its timestamp
      final cloudData = await pullFromCloud();
      // A newer writer's document can be neither merged nor overwritten here.
      // Skip only this type so the settings after it still sync.
      if (cloudData != null && isReadable?.call(cloudData) == false) {
        AppLogger.instance.event(
          LogEvents.syncPullDegraded,
          fields: _logFields(settingsType, reason: 'unsupported_document'),
        );
        return (pushed: false, pulled: false, error: null);
      }
      DateTime? cloudTimestamp;
      if (cloudData != null && cloudData is Map<String, dynamic>) {
        final syncedAtStr = cloudData['synced_at'] as String?;
        if (syncedAtStr != null) {
          cloudTimestamp = DateTime.tryParse(syncedAtStr)?.toUtc();
        }
      }

      // Pull if cloud is newer
      final bool shouldPull =
          cloudTimestamp != null &&
          (localTimestamp == null || cloudTimestamp.isAfter(localTimestamp));

      if (shouldPull && cloudData != null) {
        await importFromCloud(cloudData);
        await setLocalTimestamp(cloudTimestamp);
        // Merged local-only edits have not been acknowledged by the server.
        final cloudHash = getCloudContentHash?.call(cloudData);
        await _saveLastPushedHash(
          settingsType,
          cloudHash ?? await getContentHash(),
        );
        return (pushed: false, pulled: true, error: null);
      } else {
        if (await _syncIsOff(settingsType) ||
            preparePush != null && !await preparePush(cloudData)) {
          return (pushed: false, pulled: false, error: null);
        }
        // Only push if content has actually changed
        final currentHash = await getContentHash();
        final lastPushedHash = await _getLastPushedHash(settingsType);

        if (currentHash == lastPushedHash) {
          return (pushed: false, pulled: false, error: null);
        }

        final outcome = await pushToCloud();
        if (outcome.pushed) {
          if (await getContentHash() == outcome.contentHash) {
            await setLocalTimestamp(DateTime.now().toUtc());
          } else {
            AppLogger.instance.event(
              LogEvents.syncPushObserved,
              fields: _logFields(
                settingsType,
                state: 'newer_local_edit_pending',
              ),
            );
          }
          // Edits made while the request was in flight remain dirty.
          await _saveLastPushedHash(settingsType, outcome.contentHash!);
        }
        return (pushed: outcome.pushed, pulled: false, error: null);
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        error is SettingsPullUnknownException ||
                error is SettingsUploadUnconfirmed
            ? LogEvents.syncCycleDegraded
            : error is BoundedRemoteTimeout
            ? LogEvents.syncCycleTimedOut
            : LogEvents.syncCycleFailed,
        fields: {
          ..._logFields(settingsType),
          ...syncCycleFailureFields(
            error,
            stateCode: AppErrorCode.syncSettingsStateInvalid,
          ),
        },
        error: error,
        stackTrace: stackTrace,
      );
      return (pushed: false, pulled: false, error: error);
    }
  }

  /// One API-key reconciliation attempt within a settings cycle.
  ///
  /// A failed attempt (typically a network blip while re-checking the reset
  /// generation) must not abort the unrelated settings types, so it is retried
  /// once after them and otherwise deferred to the next sync cycle. It is never
  /// success: reconciliation records no agreement unless the server accepted
  /// the write, and a still-failed result keeps the cycle unsuccessful.
  _SettingsPushOutcome _requireSettingsPush(
    bool succeeded,
    String settingsType,
    String? sentHash,
  ) {
    if (!succeeded) {
      throw SettingsUploadUnconfirmed(settingsType);
    }
    return _SettingsPushOutcome.pushed(sentHash!);
  }

  // ============================================================
  // HASH TRACKING HELPERS
  // ============================================================

  static const _hashKeyPrefix = 'settings_last_pushed_hash_';

  /// Compute SHA-256 hash of content for change detection
  static String computeContentHash(dynamic content) {
    final jsonStr = jsonEncode(content);
    return sha256.convert(utf8.encode(jsonStr)).toString();
  }

  /// Model entries and agent preferences may arrive in a different key order.
  /// Normalize the remote document independently so retained edits stay dirty.
  static String computeModelSettingsHash(Map<String, dynamic> settings) {
    Object? ordered(Object? value) {
      if (value is Map<String, dynamic>) {
        final keys = value.keys.toList()..sort();
        return {for (final key in keys) key: ordered(value[key])};
      }
      if (value is List) return value.map(ordered).toList();
      return value;
    }

    final content = ModelSettingsNotifier.normalizeSyncSettings(settings);
    return computeContentHash(ordered(content));
  }

  /// Get the hash of settings from the last successful push
  Future<String?> _getLastPushedHash(String settingsType) async {
    final guard = _ref.read(syncIdentityGuardProvider);
    guard.requireOwnedAuthenticatedPartition();
    final preferences = await LocalDataPreferences.getInstance(guard.identity);
    return preferences.getString('$_hashKeyPrefix$settingsType');
  }

  /// Save the hash after a successful push
  Future<void> _saveLastPushedHash(String settingsType, String hash) async {
    final guard = _ref.read(syncIdentityGuardProvider);
    guard.requireOwnedAuthenticatedPartition();
    final preferences = await LocalDataPreferences.getInstance(guard.identity);
    await preferences.setString('$_hashKeyPrefix$settingsType', hash);
  }
}

/// Provider for settings sync orchestrator
final settingsSyncOrchestratorProvider = Provider<SettingsSyncOrchestrator>((
  ref,
) {
  return SettingsSyncOrchestrator(ref);
});
