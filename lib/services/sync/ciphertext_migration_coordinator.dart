// SPDX-License-Identifier: MIT
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/errors/exceptions.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'attachment_sync_service.dart';
import 'bounded_postgrest.dart';
import 'runtime_v2_sync_service.dart';
import 'sync_auth_service.dart';
import 'sync_encryption_service.dart';
import 'sync_identity_guard.dart';
import 'sync_remote_pager.dart';
import 'sync_types.dart';

/// Owns one-time ciphertext transitions and their ordinary-work fences.
class CiphertextMigrationCoordinator {
  CiphertextMigrationCoordinator({
    required SyncEncryptionService encryption,
    required SyncAuthService auth,
    required SupabaseClient supabase,
    required SyncIdentityGuard ownershipGuard,
    required SyncTimeouts timeouts,
    AttachmentSyncService? attachmentSyncService,
    Future<int> Function(Future<int> Function())? runAttachmentMaintenance,
    RuntimeV2SyncService? runtimeV2Sync,
  }) : _encryption = encryption,
       _auth = auth,
       _supabase = supabase,
       _ownershipGuard = ownershipGuard,
       _timeouts = timeouts,
       _attachmentSyncService = attachmentSyncService,
       _runAttachmentMaintenance =
           runAttachmentMaintenance ?? _directAttachmentMaintenance,
       _runtimeV2Sync = runtimeV2Sync;

  final SyncEncryptionService _encryption;
  final SyncAuthService _auth;
  final SupabaseClient _supabase;
  final SyncIdentityGuard _ownershipGuard;
  final SyncTimeouts _timeouts;
  final AttachmentSyncService? _attachmentSyncService;
  final Future<int> Function(Future<int> Function()) _runAttachmentMaintenance;
  final RuntimeV2SyncService? _runtimeV2Sync;
  Future<bool>? _ciphertextTransition;
  Future<bool>? _pendingCiphertextRewrite;
  bool _ciphertextWritesQuiescing = false;
  bool _ciphertextAllWorkQuiescing = false;

  bool get writesQuiescing => _ciphertextWritesQuiescing;
  bool get allWorkQuiescing => _ciphertextAllWorkQuiescing;

  static Future<int> _directAttachmentMaintenance(
    Future<int> Function() work,
  ) => work();

  Future<bool> refreshArgon2idWriteGate() async {
    final active = _ciphertextTransition;
    if (active != null) return active;

    final transition = _coordinateArgon2idCiphertextTransition();
    _ciphertextTransition = transition;
    try {
      return await transition;
    } finally {
      if (identical(_ciphertextTransition, transition)) {
        _ciphertextTransition = null;
      }
    }
  }

  Future<bool> _coordinateArgon2idCiphertextTransition() async {
    // A caller deadline cannot cancel a server mutation. Join its actual
    // settlement before reading a new migration epoch or retiring any key.
    await _settleCiphertextRewrite();
    final disposition = await _auth.beginArgon2idSyncCiphertextMigration();
    switch (disposition) {
      case SyncCiphertextMigrationDisposition.disabled:
        _ciphertextWritesQuiescing = false;
        _ciphertextAllWorkQuiescing = false;
        _encryption.setArgon2idWritesEnabled(false);
        _encryption.setAadWritesEnabled(false);
        return false;
      case SyncCiphertextMigrationDisposition.quiescing:
        _ciphertextWritesQuiescing = true;
        _ciphertextAllWorkQuiescing = false;
        _encryption.setArgon2idWritesEnabled(true);
        _encryption.setAadWritesEnabled(false);
        return true;
      case SyncCiphertextMigrationDisposition.ready:
        _ciphertextWritesQuiescing = false;
        _ciphertextAllWorkQuiescing = false;
        _encryption.setArgon2idWritesEnabled(true);
        await _coordinateAadCiphertextTransition();
        if (_ciphertextAllWorkQuiescing) return true;
        await _sweepLegacyAttachmentBlobs();
        await _encryption.retireLegacyKey();
        return true;
      case SyncCiphertextMigrationDisposition.migrate:
        _ciphertextWritesQuiescing = false;
        _ciphertextAllWorkQuiescing = false;
        _encryption.setArgon2idWritesEnabled(true);
        await _migrateRemoteCiphertextToArgon2id();
        await _coordinateAadCiphertextTransition();
        if (_ciphertextAllWorkQuiescing) return true;
        await _sweepLegacyAttachmentBlobs();
        await _encryption.retireLegacyKey();
        return true;
      case SyncCiphertextMigrationDisposition.wait:
        _ciphertextWritesQuiescing = false;
        _ciphertextAllWorkQuiescing = false;
        _encryption.setArgon2idWritesEnabled(false);
        _encryption.setAadWritesEnabled(false);
        throw const SyncReasonException(
          SyncStatusReason.encryptionUpgradeBlocked,
        );
      case SyncCiphertextMigrationDisposition.denied:
        _ciphertextWritesQuiescing = false;
        _ciphertextAllWorkQuiescing = false;
        _encryption.setArgon2idWritesEnabled(false);
        _encryption.setAadWritesEnabled(false);
        throw const SyncReasonException(
          SyncStatusReason.encryptionUpgradeBlocked,
        );
    }
  }

  Future<void> _coordinateAadCiphertextTransition() async {
    final disposition = await _auth.beginAadSyncCiphertextMigration();
    switch (disposition) {
      case SyncCiphertextMigrationDisposition.disabled:
        _ciphertextWritesQuiescing = false;
        _ciphertextAllWorkQuiescing = false;
        _encryption.setAadWritesEnabled(false);
        return;
      case SyncCiphertextMigrationDisposition.quiescing:
        _ciphertextWritesQuiescing = true;
        _ciphertextAllWorkQuiescing = true;
        _encryption.setAadWritesEnabled(false);
        return;
      case SyncCiphertextMigrationDisposition.ready:
        _ciphertextWritesQuiescing = false;
        _ciphertextAllWorkQuiescing = false;
        _encryption.setAadWritesEnabled(true);
        return;
      case SyncCiphertextMigrationDisposition.migrate:
        _ciphertextWritesQuiescing = true;
        _ciphertextAllWorkQuiescing = true;
        _encryption.setAadWritesEnabled(true);
        await _migrateRemoteCiphertextToAad();
        _ciphertextWritesQuiescing = false;
        _ciphertextAllWorkQuiescing = false;
        return;
      case SyncCiphertextMigrationDisposition.wait:
        _ciphertextWritesQuiescing = true;
        _ciphertextAllWorkQuiescing = true;
        _encryption.setAadWritesEnabled(false);
        throw const SyncReasonException(SyncStatusReason.aadUpgradeBlocked);
      case SyncCiphertextMigrationDisposition.denied:
        _ciphertextWritesQuiescing = true;
        _ciphertextAllWorkQuiescing = true;
        _encryption.setAadWritesEnabled(false);
        throw const SyncReasonException(SyncStatusReason.aadUpgradeBlocked);
    }
  }

  Future<void> _sweepLegacyAttachmentBlobs() async {
    final attachmentSyncService = _attachmentSyncService;
    if (attachmentSyncService == null) return;
    final remaining = await _runAttachmentMaintenance(
      attachmentSyncService.sweepLegacyCiphertextBlobs,
    );
    if (remaining != 0) {
      throw SyncStateError(
        AppErrorCode.syncMigrationAttachmentCleanupIncomplete,
        'Legacy attachment cleanup is incomplete',
      );
    }
  }

  Future<void> _migrateRemoteCiphertextToArgon2id() async {
    final userId = _ownershipGuard.requireOwnedAuthenticatedPartition();

    final profile = await boundedRemoteCall(
      () => _supabase
          .from('user_sync_profiles')
          .select(
            'encrypted_api_keys,api_keys_nonce,'
            'encrypted_model_settings,model_settings_nonce,'
            'encrypted_web_search_settings,web_search_settings_nonce,'
            'encrypted_title_gen_settings,title_gen_settings_nonce,'
            'encrypted_system_prompts,system_prompts_nonce,'
            'encrypted_chat_retention_settings,'
            'chat_retention_settings_nonce,'
            'api_keys_revision,model_settings_revision,'
            'web_search_settings_revision,title_gen_settings_revision,'
            'system_prompts_revision,chat_retention_settings_revision,updated_at',
          )
          .eq('id', userId)
          .maybeSingle(),
      event: LogEvents.syncPullTimedOut,
      within: _timeouts.read,
      fields: {'phase': LogValue.token('ciphertext_profile')},
    );
    if (profile == null) {
      throw SyncStateError(
        AppErrorCode.syncMigrationProfileMissing,
        'Sync encryption profile is missing',
      );
    }

    for (final table in const [
      'sync_folders',
      'sync_conversations',
      'sync_messages',
      'sync_tool_data',
      'sync_agent_memories',
      'sync_agent_runs',
      'sync_agent_skills',
      'sync_conversation_preferences',
      'sync_agent_skill_files',
      'sync_tasks',
    ]) {
      await _migrateRemoteJsonTable(table, userId);
    }
    await _migrateWorkspaceCiphertext(userId);

    final profileCiphertexts = await _migrateProfileCiphertexts(
      profile,
      userId,
    );
    final verifier = await _encryption.encryptVerifier(
      context: profileContext(userId, 'verifier_ciphertext'),
    );
    final legacyBlobCount = _attachmentSyncService == null
        ? await _countRemoteAttachments(userId)
        : await _runAttachmentMaintenance(
            _attachmentSyncService.migrateRemoteCiphertextToArgon2id,
          );
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    await _auth.completeArgon2idSyncCiphertextMigration(
      verifierCiphertext: verifier.encryptedContent,
      verifierNonce: verifier.nonce,
      profileCiphertexts: profileCiphertexts,
      profileUpdatedAt: profile['updated_at'] as String,
      legacyBlobCount: legacyBlobCount,
    );
  }

  Future<void> _migrateRemoteCiphertextToAad() async {
    final userId = _ownershipGuard.requireOwnedAuthenticatedPartition();

    final profile = await boundedRemoteCall(
      () => _supabase
          .from('user_sync_profiles')
          .select(
            'encrypted_api_keys,api_keys_nonce,'
            'encrypted_model_settings,model_settings_nonce,'
            'encrypted_web_search_settings,web_search_settings_nonce,'
            'encrypted_title_gen_settings,title_gen_settings_nonce,'
            'encrypted_system_prompts,system_prompts_nonce,'
            'encrypted_chat_retention_settings,'
            'chat_retention_settings_nonce,'
            'api_keys_revision,model_settings_revision,'
            'web_search_settings_revision,title_gen_settings_revision,'
            'system_prompts_revision,chat_retention_settings_revision,updated_at',
          )
          .eq('id', userId)
          .maybeSingle(),
      event: LogEvents.syncPullTimedOut,
      within: _timeouts.read,
      fields: {'phase': LogValue.token('ciphertext_profile')},
    );
    if (profile == null) {
      throw SyncStateError(
        AppErrorCode.syncMigrationProfileMissing,
        'Sync encryption profile is missing',
      );
    }

    for (final table in const [
      'sync_folders',
      'sync_conversations',
      'sync_messages',
      'sync_tool_data',
      'sync_agent_memories',
      'sync_agent_runs',
      'sync_agent_skills',
      'sync_conversation_preferences',
      'sync_agent_skill_files',
      'sync_tasks',
    ]) {
      await _migrateRemoteJsonTable(table, userId);
    }
    await _migrateWorkspaceCiphertext(userId);

    final profileCiphertexts = await _migrateProfileCiphertexts(
      profile,
      userId,
    );
    final verifier = await _encryption.encryptVerifier(
      context: profileContext(userId, 'verifier_ciphertext'),
    );
    final legacyBlobCount = _attachmentSyncService == null
        ? await _countRemoteAttachments(userId)
        : await _runAttachmentMaintenance(
            _attachmentSyncService.migrateRemoteCiphertextToAad,
          );
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    await _auth.completeAadSyncCiphertextMigration(
      verifierCiphertext: verifier.encryptedContent,
      verifierNonce: verifier.nonce,
      profileCiphertexts: profileCiphertexts,
      profileUpdatedAt: profile['updated_at'] as String,
      legacyBlobCount: legacyBlobCount,
    );
  }

  Future<void> _migrateRemoteJsonTable(String table, String userId) async {
    await for (final rows in SyncRemotePager.pages(
      boundPage: (operation) => boundedRemote(
        operation,
        event: LogEvents.syncPullTimedOut,
        within: _timeouts.read,
        fields: {
          'phase': LogValue.token('ciphertext_page'),
          'table': LogValue.token(table),
        },
      ),
      buildQuery: () => _supabase
          .from(table)
          .select('sync_id,encrypted_data,nonce,revision,updated_at')
          .eq('user_id', userId),
    )) {
      for (final row in rows) {
        final encrypted = EncryptedSyncData(
          encryptedContent: row['encrypted_data'] as String,
          nonce: row['nonce'] as String,
        );
        if (_encryption.isCurrentCiphertext(encrypted)) continue;

        final revision = row['revision'] as int;
        final context = SyncCiphertextContext(
          ownerUserId: userId,
          recordType: table,
          recordId: row['sync_id'] as String,
          revision: revision,
        );
        final current = await _encryption.encryptJson(
          await _encryption.decryptJson(encrypted, context: context),
          context: context,
        );
        _ownershipGuard.requireOwnedAuthenticatedPartition();
        // Materialize the lazy PostgREST builder once. Awaiting a retained
        // builder again can issue the RPC again instead of joining settlement.
        _pendingCiphertextRewrite = _supabase
            .rpc<bool>(
              _encryption.authorizedWriteFormat == 3
                  ? 'rewrite_sync_ciphertext_v3'
                  : 'rewrite_sync_ciphertext',
              params: {
                'p_table_name': table,
                'p_sync_id': row['sync_id'] as String,
                'p_expected_revision': revision,
                'p_ciphertext': current.encryptedContent,
                'p_nonce': current.nonce,
                'p_storage_path': null,
              },
            )
            .then((updated) => updated);
        await _settleCiphertextRewrite();
      }
    }
  }

  Future<void> _settleCiphertextRewrite() async {
    final pending = _pendingCiphertextRewrite;
    if (pending == null) return;
    var settled = false;
    try {
      final updated = await boundedRemote(
        pending,
        event: LogEvents.syncPushTimedOut,
        within: _timeouts.write,
        fields: {'phase': LogValue.token('ciphertext_rewrite')},
      );
      settled = true;
      if (!updated) {
        throw SyncStateError(
          AppErrorCode.syncMigrationRowChanged,
          'Remote row changed during ciphertext migration',
        );
      }
    } on BoundedRemoteTimeout {
      // boundedRemote owns the timeout diagnostic. Keep the actual operation
      // for reconciliation; no local migration acknowledgment follows a timeout.
      rethrow;
    } catch (error) {
      // The sync cycle / passphrase caller reports the original failure.
      settled = true;
      rethrow;
    } finally {
      if (settled && identical(_pendingCiphertextRewrite, pending)) {
        _pendingCiphertextRewrite = null;
      }
    }
  }

  Future<void> _migrateWorkspaceCiphertext(String userId) async {
    final runtimeV2Sync = _runtimeV2Sync;
    if (runtimeV2Sync != null) {
      await runtimeV2Sync.migrateWorkspaceCiphertext();
      return;
    }
    final rows = await boundedRemoteCall(
      () => _supabase
          .from('sync_workspace_files')
          .select('sync_id')
          .eq('user_id', userId)
          .limit(1),
      event: LogEvents.syncPullTimedOut,
      within: _timeouts.read,
      fields: {'phase': LogValue.token('ciphertext_probe')},
    );
    if ((rows as List).isNotEmpty) {
      throw SyncStateError(
        AppErrorCode.syncMigrationRuntimeUnavailable,
        'Workspace ciphertext migration requires runtime v2 sync',
      );
    }
  }

  Future<Map<String, dynamic>> _migrateProfileCiphertexts(
    Map<String, dynamic> profile,
    String userId,
  ) async {
    final migrated = <String, dynamic>{};
    for (final fields in const [
      ('encrypted_api_keys', 'api_keys_nonce', 'api_keys_revision'),
      (
        'encrypted_model_settings',
        'model_settings_nonce',
        'model_settings_revision',
      ),
      (
        'encrypted_web_search_settings',
        'web_search_settings_nonce',
        'web_search_settings_revision',
      ),
      (
        'encrypted_title_gen_settings',
        'title_gen_settings_nonce',
        'title_gen_settings_revision',
      ),
      (
        'encrypted_system_prompts',
        'system_prompts_nonce',
        'system_prompts_revision',
      ),
      (
        'encrypted_chat_retention_settings',
        'chat_retention_settings_nonce',
        'chat_retention_settings_revision',
      ),
    ]) {
      final ciphertext = profile[fields.$1] as String?;
      final nonce = profile[fields.$2] as String?;
      final revision = (profile[fields.$3] as num?)?.toInt() ?? 0;
      if (ciphertext == null && nonce == null) {
        migrated[fields.$1] = null;
        migrated[fields.$2] = null;
        continue;
      }
      if (ciphertext == null || nonce == null) {
        throw SyncStateError(
          AppErrorCode.syncMigrationProfilePairIncomplete,
          'Sync profile ciphertext pair is incomplete',
        );
      }

      final encrypted = EncryptedSyncData(
        encryptedContent: ciphertext,
        nonce: nonce,
      );
      _ownershipGuard.requireOwnedAuthenticatedPartition();
      final context = profileContext(userId, fields.$1, revision);
      final current = _encryption.isCurrentCiphertext(encrypted)
          ? encrypted
          : await _encryption.encryptJson(
              await _encryption.decryptJson(encrypted, context: context),
              context: context,
            );
      migrated[fields.$1] = current.encryptedContent;
      migrated[fields.$2] = current.nonce;
    }
    return migrated;
  }

  Future<int> _countRemoteAttachments(String userId) async {
    final rows = await boundedRemoteCall(
      () => _supabase
          .from('sync_attachments')
          .select('sync_id')
          .eq('user_id', userId)
          .limit(1),
      event: LogEvents.syncPullTimedOut,
      within: _timeouts.read,
      fields: {'phase': LogValue.token('ciphertext_probe')},
    );
    return (rows as List).length;
  }

  SyncCiphertextContext profileContext(
    String userId,
    String column, [
    int revision = 0,
  ]) {
    return SyncCiphertextContext(
      ownerUserId: userId,
      recordType: 'user_sync_profiles.$column',
      recordId: userId,
      revision: revision,
    );
  }
}
