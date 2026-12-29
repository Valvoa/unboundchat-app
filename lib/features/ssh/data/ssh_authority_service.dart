// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../../../core/config/supabase_providers.dart';
import '../../../core/database/database.dart';
import '../../../core/async/bounded.dart';
import '../../../core/config/interaction_budgets.dart';
import '../../../core/database/database_provider.dart';
import '../../../core/database/tables.dart';
import '../../../core/utils/log_ref.dart';
import '../../../services/sync/sync_queue_manager.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../shared/providers/connectivity_provider.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../services/security/app_lock_service.dart';
import '../../../services/storage/secure_storage_provider.dart';
import '../../../services/storage/secure_storage_service.dart';
import '../../../services/sync/sync_auth_service.dart';
import '../../../services/sync/sync_encryption_service.dart';
import '../../../services/sync/sync_identity_guard.dart';
import '../../../services/sync/bounded_postgrest.dart';
import '../../../services/sync/sync_providers.dart';
import '../../../services/sync/sync_types.dart';
import '../../agent/domain/agent_chat_settings.dart';
import '../../agent/domain/agent_permission.dart';
import '../domain/ssh_target_definition.dart';
import 'ssh_authority_remote.dart';

final sshAuthorityServiceProvider = Provider<SshAuthorityService>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  final service = SshAuthorityService(
    database: ref.watch(databaseProvider),
    storage: ref.watch(secureStorageProvider),
    identity: identity,
    auth: ref.watch(syncAuthProvider),
    encryption: ref.read(syncEncryptionProvider.notifier),
    isAppLocked: () => ref.read(isAppLockedProvider),
    isOffline: () => ref.read(networkStatusProvider) == NetworkStatus.offline,
    currentSupabaseUserId: () => backendClient().auth.currentUser?.id,
    remote: SupabaseSshAuthorityRemote(() => backendClient()),
    syncQueueManager: ref.watch(syncQueueManagerProvider),
  );
  ref.onDispose(service.dispose);
  return service;
});

final class SshAuthorizationUnavailable implements Exception {
  const SshAuthorizationUnavailable({this.syncNotReady = false});

  final bool syncNotReady;

  @override
  String toString() => 'SSH authorization is unavailable';
}

enum SshTargetListState { ready, signedOut, syncNotReady, offline, failed }

final class SshTargetList {
  const SshTargetList(this.targets, {this.state = SshTargetListState.ready});

  final List<SshTargetDefinition> targets;
  final SshTargetListState state;
}

/// Attach a handler immediately, including to synchronous loader failures.
/// A refresh may finish before FutureBuilder subscribes on the next frame.
Future<SshTargetList> loadSshTargetList(
  Future<SshTargetList> Function() load,
) => boundedOr(
  Future<SshTargetList>.sync(() async {
    try {
      return await load();
    } on BoundedRemoteTimeout catch (error, stackTrace) {
      // Keep an already-bounded sync read's UNKNOWN outcome a timeout.
      Error.throwWithStackTrace(error.cause, stackTrace);
    }
  }),
  fallback: const SshTargetList([], state: SshTargetListState.failed),
  within: InteractionBudgets.network,
  onFailure: LogEvents.uiActionTimedOut,
  fields: {'action': LogValue.token('ssh_targets_load')},
);

final class SshAuthorizedTarget {
  const SshAuthorizedTarget(this.target, this.credential, {this.grantId});

  final String? grantId;

  /// Private in-memory identity; never serialize or log credential material.
  bool sameIncarnation(SshAuthorizedTarget other) =>
      grantId == other.grantId &&
      credential == other.credential &&
      target.id == other.target.id &&
      target.host == other.target.host &&
      target.port == other.target.port &&
      target.username == other.target.username &&
      target.authentication == other.target.authentication &&
      target.hostKeyType == other.target.hostKeyType &&
      target.hostKeyFingerprint == other.target.hostKeyFingerprint;

  final SshTargetDefinition target;

  /// Opaque JSON credential envelope; never log or put it in a model result.
  final String credential;
}

/// Narrow authority seam for transport verification and isolated SSH tests.
abstract interface class SshActionAuthority {
  Stream<String> get revokedTargets;
  Future<SshAuthorizedTarget> authorize(int conversationId, String targetId);
}

final class _TargetRecord {
  const _TargetRecord(this.target, this.credential);

  final SshTargetDefinition target;
  final String credential;

  Map<String, Object> toJson() => {
    ...target.toJson(),
    'credential': credential,
  };

  static _TargetRecord fromJson(Object? value) {
    final target = SshTargetDefinition.fromJson(value);
    if (value is! Map ||
        value['credential'] is! String ||
        (value['credential'] as String).isEmpty ||
        (value['credential'] as String).length > 65536) {
      throw const FormatException('Invalid SSH credential');
    }
    return _TargetRecord(target, value['credential'] as String);
  }
}

final class _AuthorityDocument {
  _AuthorityDocument({
    required this.targets,
    required this.grants,
    required this.deletedTargets,
    required this.revokedGrants,
  });

  factory _AuthorityDocument.empty() => _AuthorityDocument(
    targets: {},
    grants: {},
    deletedTargets: {},
    revokedGrants: {},
  );

  final Map<String, _TargetRecord> targets;
  final Map<String, SshTargetGrant> grants;
  final Set<String> deletedTargets;
  final Set<String> revokedGrants;

  static _AuthorityDocument fromJson(Map<String, dynamic> json) {
    if (json['version'] != 1 ||
        json['targets'] is! List ||
        json['grants'] is! List ||
        json['deletedTargets'] is! List ||
        json['revokedGrants'] is! List) {
      throw const FormatException('Invalid SSH authority');
    }
    final targets = <String, _TargetRecord>{};
    for (final value in json['targets'] as List) {
      final record = _TargetRecord.fromJson(value);
      if (targets.containsKey(record.target.id)) {
        throw const FormatException('Duplicate SSH target');
      }
      targets[record.target.id] = record;
    }
    final grants = <String, SshTargetGrant>{};
    for (final value in json['grants'] as List) {
      final grant = SshTargetGrant.fromJson(value);
      if (grants.containsKey(grant.id) ||
          !targets.containsKey(grant.targetId)) {
        throw const FormatException('Invalid SSH grant');
      }
      grants[grant.id] = grant;
    }
    final deletedTargets = (json['deletedTargets'] as List)
        .cast<String>()
        .toSet();
    final revokedGrants = (json['revokedGrants'] as List)
        .cast<String>()
        .toSet();
    if (targets.keys.any(deletedTargets.contains) ||
        grants.keys.any(revokedGrants.contains)) {
      throw const FormatException('Resurrected SSH authority');
    }
    return _AuthorityDocument(
      targets: targets,
      grants: grants,
      deletedTargets: deletedTargets,
      revokedGrants: revokedGrants,
    );
  }

  Map<String, dynamic> toJson() => {
    'version': 1,
    'targets': [for (final record in targets.values) record.toJson()],
    'grants': [for (final grant in grants.values) grant.toJson()],
    'deletedTargets': deletedTargets.toList(),
    'revokedGrants': revokedGrants.toList(),
  };
}

final class _CloudState {
  const _CloudState(this.revision, this.generation, this.document);

  final int revision;
  final int generation;
  final _AuthorityDocument document;
}

/// The only module that may translate a chat grant into SSH credentials.
/// Signed-in actions read fresh encrypted authority from the server every
/// time. No model argument can turn an address into a grant.
final class SshAuthorityService implements SshActionAuthority {
  SshAuthorityService({
    required AppDatabase database,
    required SecureStorageService storage,
    required LocalDataIdentity identity,
    required SyncAuthService auth,
    required SyncEncryptionService encryption,
    bool Function()? isAppLocked,
    bool Function()? isOffline,
    required String? Function() currentSupabaseUserId,
    required SshAuthorityRemote remote,
    SyncQueueManager? syncQueueManager,
    SyncIdentityGuard? identityGuard,
  }) : _db = database,
       _storage = storage,
       _identity = identity,
       _auth = auth,
       _encryption = encryption,
       _isAppLocked = isAppLocked ?? (() => false),
       _isOffline = isOffline ?? (() => false),
       _remote = remote,
       _syncQueueManager = syncQueueManager,
       _guard =
           identityGuard ??
           SyncIdentityGuard(
             identity: identity,
             currentSupabaseUserId: currentSupabaseUserId,
           );

  final AppDatabase _db;
  final SecureStorageService _storage;
  final LocalDataIdentity _identity;
  final SyncAuthService _auth;
  final SyncEncryptionService _encryption;
  final bool Function() _isAppLocked;
  final bool Function() _isOffline;
  final SshAuthorityRemote _remote;
  final SyncQueueManager? _syncQueueManager;
  final SyncIdentityGuard _guard;
  final _revocations = StreamController<String>.broadcast();
  static const _uuid = Uuid();

  @override
  Stream<String> get revokedTargets => _revocations.stream;

  void dispose() => _revocations.close();

  String _credentialKey(String targetId) => 'ssh.target.v1.$targetId';

  void _requireUnlocked() {
    if (_isAppLocked()) throw const SshAuthorizationUnavailable();
  }

  SshTargetDefinition _fromRow(SshTarget row) => SshTargetDefinition(
    id: row.id,
    label: row.label,
    host: row.host,
    port: row.port,
    username: row.username,
    authentication: row.authentication,
    hostKeyType: row.hostKeyType,
    hostKeyFingerprint: row.hostKeyFingerprint,
  );

  Future<_CloudState> _readCloud() async {
    _requireUnlocked();
    _guard.requireOwnedAuthenticatedPartition();
    if (_identity.isGuest ||
        !_encryption.isInitialized ||
        !await _auth.isSyncEnabled() ||
        !await _auth.ensureCurrentResetGeneration()) {
      throw const SshAuthorizationUnavailable(syncNotReady: true);
    }
    final owner = _guard.requireOwnedAuthenticatedPartition();
    final generation = await _auth.getStoredResetGeneration();
    if (generation == null) {
      throw const SshAuthorizationUnavailable(syncNotReady: true);
    }
    final row = await _remote.read(owner);
    _requireUnlocked();
    _guard.requireOwnedAuthenticatedPartition();
    if (row == null || row.resetGeneration != generation) {
      return _CloudState(
        row?.revision ?? 0,
        generation,
        _AuthorityDocument.empty(),
      );
    }
    final doc = await _encryption.decryptJson(
      EncryptedSyncData(encryptedContent: row.ciphertext, nonce: row.nonce),
      context: SyncCiphertextContext(
        ownerUserId: owner,
        recordType: 'user_ssh_authority.ciphertext',
        recordId: owner,
        revision: row.revision,
      ),
    );
    _guard.requireOwnedAuthenticatedPartition();
    _requireUnlocked();
    return _CloudState(
      row.revision,
      generation,
      _AuthorityDocument.fromJson(doc),
    );
  }

  Future<_AuthorityDocument> _mutateCloud(
    void Function(_AuthorityDocument) mutate,
  ) async {
    final current = await _readCloud();
    final previousTargets = Map<String, _TargetRecord>.of(
      current.document.targets,
    );
    final previousGrants = Map<String, SshTargetGrant>.of(
      current.document.grants,
    );
    mutate(current.document);
    final owner = _guard.requireOwnedAuthenticatedPartition();
    final nextRevision = current.revision + 1;
    final encrypted = await _encryption.encryptJson(
      current.document.toJson(),
      context: SyncCiphertextContext(
        ownerUserId: owner,
        recordType: 'user_ssh_authority.ciphertext',
        recordId: owner,
        revision: nextRevision,
      ),
    );
    _guard.requireOwnedAuthenticatedPartition();
    _requireUnlocked();
    final wrote = await _remote.write(
      owner,
      expectedRevision: current.revision,
      next: SshAuthorityRow(
        revision: nextRevision,
        resetGeneration: current.generation,
        ciphertext: encrypted.encryptedContent,
        nonce: encrypted.nonce,
      ),
    );
    if (!wrote) throw const SshAuthorizationUnavailable();
    _guard.requireOwnedAuthenticatedPartition();
    final revoked = <String>{
      for (final old in previousGrants.values)
        if (!current.document.grants.containsKey(old.id)) old.targetId,
      for (final entry in previousTargets.entries)
        if (!current.document.targets.containsKey(entry.key) ||
            current.document.targets[entry.key]!.credential !=
                entry.value.credential ||
            current.document.targets[entry.key]!.target.host !=
                entry.value.target.host ||
            current.document.targets[entry.key]!.target.port !=
                entry.value.target.port ||
            current.document.targets[entry.key]!.target.username !=
                entry.value.target.username ||
            current.document.targets[entry.key]!.target.authentication !=
                entry.value.target.authentication ||
            current.document.targets[entry.key]!.target.hostKeyType !=
                entry.value.target.hostKeyType ||
            current.document.targets[entry.key]!.target.hostKeyFingerprint !=
                entry.value.target.hostKeyFingerprint)
          entry.key,
    };
    for (final targetId in revoked) {
      if (!_revocations.isClosed) _revocations.add(targetId);
    }
    await _mirror(current.document);
    return current.document;
  }

  Future<void> _mirror(_AuthorityDocument document) async {
    _guard.requireOwnedAuthenticatedPartition();
    final oldTargets = await _db.select(_db.sshTargets).get();
    final oldGrants = await _db.select(_db.sshChatGrants).get();
    for (final old in oldTargets) {
      final record = document.targets[old.id];
      final credential = await _storage.read(_credentialKey(old.id));
      final previous = SshAuthorizedTarget(_fromRow(old), credential ?? '');
      if (record != null &&
          previous.sameIncarnation(
            SshAuthorizedTarget(record.target, record.credential),
          )) {
        continue;
      }
      // Compare before overwriting the cached identity, including credentials.
      // A later grant for the same ID must not inherit the old command trust.
      _guard.requireOwnedAuthenticatedPartition();
      await _clearTrustForTarget(old.id);
      if (!_revocations.isClosed) _revocations.add(old.id);
      AppLogger.instance.event(
        LogEvents.agentCapabilityPermissionObserved,
        fields: {
          'name': LogValue.token('ssh_trust_clear'),
          'reason': LogValue.token('ssh_target_changed'),
          'targetId': LogValue.ref(LogRef.uuid(old.id)),
        },
      );
    }
    for (final record in document.targets.values) {
      await _storage.write(_credentialKey(record.target.id), record.credential);
    }
    final conversations = await _db.select(_db.conversations).get();
    final bySyncId = {
      for (final conversation in conversations)
        if (conversation.syncId != null && !conversation.isDeleted)
          conversation.syncId!: conversation.id,
    };
    _guard.requireOwnedAuthenticatedPartition();
    await _db.transaction(() async {
      await _db.delete(_db.sshChatGrants).go();
      await _db.delete(_db.sshTargets).go();
      for (final record in document.targets.values) {
        final target = record.target;
        await _db
            .into(_db.sshTargets)
            .insert(
              SshTargetsCompanion.insert(
                id: target.id,
                label: target.label,
                host: target.host,
                port: target.port,
                username: target.username,
                authentication: target.authentication,
                hostKeyType: target.hostKeyType,
                hostKeyFingerprint: target.hostKeyFingerprint,
                updatedAt: DateTime.now().toUtc(),
              ),
            );
      }
      for (final grant in document.grants.values) {
        final conversationId = bySyncId[grant.conversationSyncId];
        if (conversationId == null) continue;
        await _db
            .into(_db.sshChatGrants)
            .insert(
              SshChatGrantsCompanion.insert(
                id: grant.id,
                conversationId: conversationId,
                targetId: grant.targetId,
                createdAt: DateTime.now().toUtc(),
              ),
            );
      }
    });
    for (final old in oldTargets) {
      if (!document.targets.containsKey(old.id)) {
        await _storage.delete(_credentialKey(old.id));
      }
    }
    final retained = document.grants.keys.toSet();
    for (final old in oldGrants) {
      if (!retained.contains(old.id) && !_revocations.isClosed) {
        _revocations.add(old.targetId);
      }
    }
  }

  Future<List<SshTargetDefinition>> listTargets() async {
    _requireUnlocked();
    if (_identity.isGuest) {
      final rows = await _db.select(_db.sshTargets).get();
      return rows.map(_fromRow).toList(growable: false);
    }
    final cloud = await _readCloud();
    await _mirror(cloud.document);
    return cloud.document.targets.values
        .map((record) => record.target)
        .toList(growable: false);
  }

  /// Cached destinations are display-only. authorize() still reads fresh cloud
  /// authority, and ownership/lock failures never expose another account's data.
  Future<SshTargetList> listTargetsForDisplay() async {
    try {
      _requireUnlocked();
      if (!_identity.isGuest) {
        _guard.requireOwnedAuthenticatedPartition();
        // Avoid calling the sync account probe when connectivity already says
        // offline: that service reports probe failures as real sync errors.
        if (_isOffline()) {
          return _localTargetsForDisplay(SshTargetListState.offline);
        }
      }
      return SshTargetList(
        await listTargets(),
        state: _identity.isGuest
            ? SshTargetListState.signedOut
            : SshTargetListState.ready,
      );
    } catch (error) {
      final state = switch (error) {
        SyncOwnershipException(
          failure: SyncOwnershipFailure.noAuthenticatedSession,
        ) =>
          SshTargetListState.signedOut,
        SshAuthorizationUnavailable(syncNotReady: true) =>
          SshTargetListState.syncNotReady,
        SocketException() ||
        http.ClientException() => SshTargetListState.offline,
        SyncReasonException(reason: SyncStatusReason.networkErrorWillRetry) =>
          SshTargetListState.offline,
        _ => null,
      };
      if (state == null) rethrow;
      return _localTargetsForDisplay(state);
    }
  }

  Future<SshTargetList> _localTargetsForDisplay(
    SshTargetListState state,
  ) async {
    _requireDisplayPartition();
    final rows = await _db.select(_db.sshTargets).get();
    _requireDisplayPartition();
    return SshTargetList(
      rows.map(_fromRow).toList(growable: false),
      state: state,
    );
  }

  void _requireDisplayPartition() {
    _requireUnlocked();
    if (_identity.isGuest) return;
    try {
      _guard.requireOwnedAuthenticatedPartition();
    } on SyncOwnershipException catch (error) {
      if (error.failure != SyncOwnershipFailure.noAuthenticatedSession) rethrow;
      // Signed-out display stays in the captured local partition. Any new
      // authenticated owner must match it, both before and after the read.
      return;
    }
  }

  Future<List<SshTargetDefinition>> grantedTargets(
    int conversationId, {
    bool optionalDiscovery = false,
  }) async {
    _requireUnlocked();
    final conversation = await (_db.select(
      _db.conversations,
    )..where((table) => table.id.equals(conversationId))).getSingleOrNull();
    if (conversation == null || conversation.isDeleted) return const [];
    if (_identity.isGuest) {
      final grants = await (_db.select(
        _db.sshChatGrants,
      )..where((table) => table.conversationId.equals(conversationId))).get();
      final result = <SshTargetDefinition>[];
      for (final grant in grants) {
        final row = await (_db.select(
          _db.sshTargets,
        )..where((table) => table.id.equals(grant.targetId))).getSingleOrNull();
        if (row != null) result.add(_fromRow(row));
      }
      return result;
    }
    // A signed-in grant is keyed by the conversation's cloud identity.
    // A local-only chat cannot have one; avoid an inapplicable cloud probe.
    final syncId = conversation.syncId;
    if (syncId == null) return const [];
    // Discovery is optional. Never fall back to cached grants: execution
    // still requires a fresh authority check in authorize().
    final _CloudState cloud;
    try {
      cloud = await _readCloud();
    } catch (error, stackTrace) {
      if (!optionalDiscovery) rethrow;
      if (error is SshAuthorizationUnavailable && error.syncNotReady) {
        AppLogger.instance.event(
          LogEvents.agentOrchestratorRunObserved,
          fields: {
            'phase': LogValue.token('ssh_target_discovery'),
            'reason': LogValue.token('sync_not_ready'),
          },
        );
        return const [];
      }
      AppLogger.instance.event(
        LogEvents.agentOrchestratorRunDegraded,
        fields: {'phase': LogValue.token('ssh_target_discovery')},
        error: error,
        stackTrace: stackTrace,
      );
      return const [];
    }
    await _mirror(cloud.document);
    return [
      for (final grant in cloud.document.grants.values)
        if (grant.conversationSyncId == syncId)
          cloud.document.targets[grant.targetId]!.target,
    ];
  }

  @override
  Future<SshAuthorizedTarget> authorize(
    int conversationId,
    String targetId,
  ) async {
    _requireUnlocked();
    final conversation = await (_db.select(
      _db.conversations,
    )..where((table) => table.id.equals(conversationId))).getSingleOrNull();
    if (conversation == null || conversation.isDeleted) {
      throw const SshAuthorizationUnavailable();
    }
    if (_identity.isGuest) {
      final grant =
          await (_db.select(_db.sshChatGrants)..where(
                (table) =>
                    table.conversationId.equals(conversationId) &
                    table.targetId.equals(targetId),
              ))
              .getSingleOrNull();
      final row = await (_db.select(
        _db.sshTargets,
      )..where((table) => table.id.equals(targetId))).getSingleOrNull();
      if (grant == null || row == null) {
        throw const SshAuthorizationUnavailable();
      }
      final credential = await _storage.read(_credentialKey(targetId));
      _requireUnlocked();
      if (credential == null) throw const SshAuthorizationUnavailable();
      return SshAuthorizedTarget(_fromRow(row), credential, grantId: grant.id);
    }
    final cloud = await _readCloud();
    _requireUnlocked();
    final record = cloud.document.targets[targetId];
    if (record == null ||
        conversation.syncId == null ||
        !cloud.document.grants.values.any(
          (grant) =>
              grant.targetId == targetId &&
              grant.conversationSyncId == conversation.syncId,
        )) {
      throw const SshAuthorizationUnavailable();
    }
    final grant = cloud.document.grants.values.singleWhere(
      (grant) =>
          grant.targetId == targetId &&
          grant.conversationSyncId == conversation.syncId,
    );
    return SshAuthorizedTarget(
      record.target,
      record.credential,
      grantId: grant.id,
    );
  }

  /// The settings UI must supply the fingerprint the user explicitly accepted.
  Future<SshTargetDefinition> saveTarget({
    String? id,
    required String label,
    required String host,
    required int port,
    required String username,
    required String authentication,
    String? credential,
    required String hostKeyType,
    required String hostKeyFingerprint,
    required String confirmedFingerprint,
  }) async {
    _requireUnlocked();
    if (hostKeyFingerprint != confirmedFingerprint ||
        (credential != null &&
            (credential.isEmpty || credential.length > 65536))) {
      throw const SshAuthorizationUnavailable();
    }
    final target = SshTargetDefinition.fromJson({
      'id': id ?? _uuid.v4(),
      'label': label,
      'host': host,
      'port': port,
      'username': username,
      'authentication': authentication,
      'hostKeyType': hostKeyType,
      'hostKeyFingerprint': hostKeyFingerprint,
    });
    if (_identity.isGuest) {
      final old = await (_db.select(
        _db.sshTargets,
      )..where((table) => table.id.equals(target.id))).getSingleOrNull();
      final oldCredential = await _storage.read(_credentialKey(target.id));
      final effectiveCredential = credential ?? oldCredential;
      if (effectiveCredential == null ||
          (credential == null && old?.authentication != authentication)) {
        throw const SshAuthorizationUnavailable();
      }
      final changesConnection =
          old != null &&
          (old.host != target.host ||
              old.port != target.port ||
              old.username != target.username ||
              old.authentication != target.authentication ||
              old.hostKeyType != target.hostKeyType ||
              old.hostKeyFingerprint != target.hostKeyFingerprint ||
              oldCredential != effectiveCredential);
      if (changesConnection) {
        await _clearTrustForTarget(target.id);
        // Revoke before replacing credentials: an in-flight action must not
        // combine the old connection identity with the new secret.
        await (_db.delete(
          _db.sshChatGrants,
        )..where((table) => table.targetId.equals(target.id))).go();
        _revocations.add(target.id);
      }
      if (credential != null) {
        await _storage.write(_credentialKey(target.id), credential);
      }
      await _db
          .into(_db.sshTargets)
          .insertOnConflictUpdate(
            SshTargetsCompanion.insert(
              id: target.id,
              label: target.label,
              host: target.host,
              port: target.port,
              username: target.username,
              authentication: target.authentication,
              hostKeyType: target.hostKeyType,
              hostKeyFingerprint: target.hostKeyFingerprint,
              updatedAt: DateTime.now().toUtc(),
            ),
          );
      return target;
    }
    var changesConnection = false;
    await _mutateCloud((document) {
      if (document.deletedTargets.contains(target.id)) {
        throw const SshAuthorizationUnavailable();
      }
      final old = document.targets[target.id];
      final effectiveCredential = credential ?? old?.credential;
      if (effectiveCredential == null ||
          (credential == null &&
              old?.target.authentication != authentication)) {
        throw const SshAuthorizationUnavailable();
      }
      if (old != null &&
          (old.target.host != target.host ||
              old.target.port != target.port ||
              old.target.username != target.username ||
              old.target.authentication != target.authentication ||
              old.target.hostKeyType != target.hostKeyType ||
              old.target.hostKeyFingerprint != target.hostKeyFingerprint ||
              old.credential != effectiveCredential)) {
        changesConnection = true;
        for (final grant
            in document.grants.values
                .where((grant) => grant.targetId == target.id)
                .toList()) {
          document.grants.remove(grant.id);
          document.revokedGrants.add(grant.id);
        }
      }
      document.targets[target.id] = _TargetRecord(target, effectiveCredential);
    });
    if (changesConnection) {
      await _clearTrustForTarget(target.id);
      _revocations.add(target.id);
    }
    return target;
  }

  Future<void> deleteTarget(String targetId) async {
    _requireUnlocked();
    await _clearTrustForTarget(targetId);
    if (_identity.isGuest) {
      await (_db.delete(
        _db.sshChatGrants,
      )..where((table) => table.targetId.equals(targetId))).go();
      await (_db.delete(
        _db.sshTargets,
      )..where((table) => table.id.equals(targetId))).go();
      await _storage.delete(_credentialKey(targetId));
      _revocations.add(targetId);
      return;
    }
    await _mutateCloud((document) {
      if (document.targets.remove(targetId) == null) return;
      document.deletedTargets.add(targetId);
      for (final grant
          in document.grants.values
              .where((grant) => grant.targetId == targetId)
              .toList()) {
        document.grants.remove(grant.id);
        document.revokedGrants.add(grant.id);
      }
    });
    _revocations.add(targetId);
  }

  Future<void> setGrant({
    required int conversationId,
    required String targetId,
    required bool granted,
  }) async {
    _requireUnlocked();
    final conversation = await (_db.select(
      _db.conversations,
    )..where((table) => table.id.equals(conversationId))).getSingleOrNull();
    if (conversation == null || conversation.isDeleted) {
      throw const SshAuthorizationUnavailable();
    }
    if (!granted) {
      await _clearTrustForTarget(targetId, conversationId: conversationId);
    }
    if (_identity.isGuest) {
      final target = await (_db.select(
        _db.sshTargets,
      )..where((table) => table.id.equals(targetId))).getSingleOrNull();
      if (target == null) throw const SshAuthorizationUnavailable();
      if (granted) {
        final existing =
            await (_db.select(_db.sshChatGrants)..where(
                  (table) =>
                      table.conversationId.equals(conversationId) &
                      table.targetId.equals(targetId),
                ))
                .getSingleOrNull();
        if (existing != null) return;
        await _db
            .into(_db.sshChatGrants)
            .insert(
              SshChatGrantsCompanion.insert(
                id: _uuid.v4(),
                conversationId: conversationId,
                targetId: targetId,
                createdAt: DateTime.now().toUtc(),
              ),
            );
      } else {
        await (_db.delete(_db.sshChatGrants)..where(
              (table) =>
                  table.conversationId.equals(conversationId) &
                  table.targetId.equals(targetId),
            ))
            .go();
        _revocations.add(targetId);
      }
      return;
    }
    var syncId = conversation.syncId;
    if (syncId == null) {
      syncId = _uuid.v4();
      await (_db.update(
        _db.conversations,
      )..where((table) => table.id.equals(conversationId))).write(
        ConversationsCompanion(
          syncId: Value(syncId),
          localRevision: Value(conversation.localRevision + 1),
          pendingSync: const Value(true),
        ),
      );
    }
    final conversationSyncId = syncId;
    await _mutateCloud((document) {
      if (!document.targets.containsKey(targetId)) {
        throw const SshAuthorizationUnavailable();
      }
      final existing = document.grants.values
          .where(
            (grant) =>
                grant.conversationSyncId == conversationSyncId &&
                grant.targetId == targetId,
          )
          .toList();
      if (granted && existing.isEmpty) {
        final id = _uuid.v4();
        document.grants[id] = SshTargetGrant(
          id: id,
          conversationSyncId: conversationSyncId,
          targetId: targetId,
        );
      } else if (!granted) {
        for (final grant in existing) {
          document.grants.remove(grant.id);
          document.revokedGrants.add(grant.id);
        }
      }
    });
    if (!granted) _revocations.add(targetId);
  }

  Future<void> _clearTrustForTarget(
    String targetId, {
    int? conversationId,
  }) async {
    await _db.transaction(() async {
      final conversations = await _db.select(_db.conversations).get();
      for (final conversation in conversations) {
        if (conversationId != null && conversation.id != conversationId) {
          continue;
        }
        final override = AgentChatSettingsOverride.decode(
          conversation.agentSettings,
        );
        if (!override.sshTrustedTargetIds.contains(targetId)) continue;
        final next = override.copyWith(
          sshTrustedTargetIds: {...override.sshTrustedTargetIds}
            ..remove(targetId),
        );
        final updated =
            await (_db.update(_db.conversations)..where(
                  (table) =>
                      table.id.equals(conversation.id) &
                      table.localRevision.equals(conversation.localRevision),
                ))
                .write(
                  ConversationsCompanion(
                    agentSettings: Value(jsonEncode(next.toJson())),
                    updatedAt: Value(DateTime.now()),
                    pendingSync: const Value(true),
                    localRevision: Value(conversation.localRevision + 1),
                  ),
                );
        if (updated != 1) {
          throw StateError('SSH chat trust changed during revocation');
        }
        await _syncQueueManager?.enqueue(
          entityType: 'conversation',
          entityId: conversation.id,
          syncId: conversation.syncId,
          operation: conversation.syncId == null
              ? SyncOperation.create
              : SyncOperation.update,
          skipIfExists: true,
        );
      }
      final runs = await _db.select(_db.agentRuns).get();
      for (final run in runs) {
        if (conversationId != null && run.conversationId != conversationId) {
          continue;
        }
        if (run.status != AgentRunStatus.running &&
            run.status != AgentRunStatus.queued) {
          continue;
        }
        final raw = run.metadata;
        if (raw == null) continue;
        Map<String, dynamic> metadata;
        try {
          final decoded = jsonDecode(raw);
          if (decoded is! Map<String, dynamic>) continue;
          metadata = decoded;
        } on FormatException catch (error) {
          AppLogger.instance.event(
            LogEvents.agentCapabilityExecutionFailed,
            fields: {
              'name': LogValue.token('ssh_trust_clear'),
              'failureType': LogValue.errorType(error),
            },
          );
          continue;
        }
        final settings = metadata[agentChatSettingsMetadataKey];
        var changed = false;
        if (settings is Map) {
          final trusted = settings['sshTrustedTargetIds'];
          if (trusted is List && trusted.contains(targetId)) {
            settings['sshTrustedTargetIds'] = trusted
                .where((id) => id != targetId)
                .toList();
            changed = true;
          }
        }
        final permissions = metadata[agentPermissionsMetadataKey];
        if (permissions is Map) {
          final scoped = permissions['scopedGrants'];
          if (scoped is List &&
              scoped.any(
                (key) => key is String && key.startsWith('ssh_access:'),
              )) {
            permissions['scopedGrants'] = scoped
                .where(
                  (key) => key is! String || !key.startsWith('ssh_access:'),
                )
                .toList();
            changed = true;
          }
        }
        if (!changed) continue;
        await (_db.update(_db.agentRuns)
              ..where((table) => table.id.equals(run.id)))
            .write(AgentRunsCompanion(metadata: Value(jsonEncode(metadata))));
      }
    });
  }
}
