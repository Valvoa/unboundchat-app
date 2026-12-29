// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:package_info_plus/package_info_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/async/bounded.dart';
import '../../../core/config/interaction_budgets.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/departed_account_erasure.dart'
    show withSyncStorageWriteVeto;
import '../../logging/app_logger.dart';
import '../../logging/failure_diagnostics.dart';
import '../../logging/log_event.dart' show LogEvent, LogOutcome;
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../../storage/secure_storage_service.dart';
import '../remote_blob_store.dart';
import '../sync_auth_failure.dart';
import '../sync_auth_service.dart';
import '../sync_identity_guard.dart';
import '../sync_encryption_service.dart' show serializeSyncKeyMaterialMutation;
import 'cloud_account_state_service.dart';
import 'sync_reset_dispatch_journal.dart';
import 'sync_reset_response_classifier.dart';

/// Session snapshot and freshness fences owned by the auth facade.
abstract interface class RemoteWipeAuthority
    implements SyncAccountOperationAuthority {
  Session? get session;
}

typedef _ReportResetDispatch =
    SyncResetDispatchResult Function(
      SyncResetDispatchStatus status,
      LogEvent event,
      String reason, {
      int? generation,
      String? errorCode,
    });

bool _sameResetTuple(
  SyncResetDispatchIntent first,
  SyncResetDispatchIntent second,
) =>
    first.expectedGeneration == second.expectedGeneration &&
    first.capability == second.capability;

final class _ResetSendHistory {
  _ResetSendHistory(this.intent, {required this.mintedHere});

  final SyncResetDispatchIntent intent;
  final bool mintedHere;
  int _outstanding = 0;
  bool _unknownAdmission = false;

  bool get earlierSendsReconciled => _outstanding == 0 && !_unknownAdmission;

  Future<Map<String, dynamic>> track(
    Future<Map<String, dynamic>> Function() send,
  ) {
    _outstanding++;
    return Future.sync(send).then(
      (reply) {
        _outstanding--;
        final generation = reply['reset_generation'];
        if (generation is! int || generation != intent.resetGeneration) {
          _unknownAdmission = true;
        }
        return reply;
      },
      onError: (Object error, StackTrace stackTrace) {
        _outstanding--;
        if (error is! PostgrestException ||
            classifySyncResetResponse(error, cleanup: false) == null) {
          _unknownAdmission = true;
        }
        Error.throwWithStackTrace(error, stackTrace);
      },
    );
  }
}

/// Removes account sync rows and settles primary and legacy blob cleanup.
/// Fresh reset authority and cleanup progress live in the account journal.
final class RemoteDataWiper {
  RemoteDataWiper({
    required SupabaseClient supabase,
    required SecureStorageService secureStorage,
    required SyncIdentityGuard ownershipGuard,
    required RemoteBlobStore blobStore,
    required RemoteBlobStore legacyBlobStore,
    required RemoteWipeAuthority Function() createAuthority,
    required void Function() requireReplacementCurrent,
    required String pendingRemoteWipeKey,
    required Future<void> Function({
      required int generation,
      required String nonce,
      required bool blobCleanupPending,
    })
    writePendingRemoteWipe,
    required Future<void> Function({
      required bool Function() isCurrent,
      required Future<void> Function() checkSnapshot,
    })
    clearJoinedLocalSyncData,
    required String pendingIdentityKey,
    required String resetGenerationKey,
    required Future<int?> Function() readExpectedGeneration,
  }) : _supabase = supabase,
       _secureStorage = secureStorage,
       _ownershipGuard = ownershipGuard,
       _blobStore = blobStore,
       _legacyBlobStore = legacyBlobStore,
       _createAuthority = createAuthority,
       _requireReplacementCurrent = requireReplacementCurrent,
       _keyPendingRemoteWipe = pendingRemoteWipeKey,
       _writePendingRemoteWipe = writePendingRemoteWipe,
       _clearJoinedLocalSyncData = clearJoinedLocalSyncData,
       _keyPendingIdentity = pendingIdentityKey,
       _keyResetGeneration = resetGenerationKey,
       _readExpectedGeneration = readExpectedGeneration;

  final SupabaseClient _supabase;
  final SecureStorageService _secureStorage;
  final SyncIdentityGuard _ownershipGuard;
  final RemoteBlobStore _blobStore;
  final RemoteBlobStore _legacyBlobStore;
  final RemoteWipeAuthority Function() _createAuthority;
  final void Function() _requireReplacementCurrent;
  final String _keyPendingRemoteWipe;
  final Future<void> Function({
    required int generation,
    required String nonce,
    required bool blobCleanupPending,
  })
  _writePendingRemoteWipe;
  final Future<void> Function({
    required bool Function() isCurrent,
    required Future<void> Function() checkSnapshot,
  })
  _clearJoinedLocalSyncData;
  final String _keyPendingIdentity;
  final String _keyResetGeneration;
  final Future<int?> Function() _readExpectedGeneration;

  User? get currentUser => _supabase.auth.currentUser;

  Future<WipeRemoteResult> wipeAllRemoteData({
    bool forIdentityReset = false,
    String? expectedUserId,
  }) async {
    final userId = currentUser?.id;
    if (userId == null) {
      AppLogger.instance.event(
        LogEvents.syncRemoteWipeBlocked,
        fields: {
          'errorCode': LogValue.errorCode(
            AppErrorCode.syncAuthenticatedSessionMissing,
          ),
          'reason': LogValue.token('signed_out'),
        },
      );
      return WipeRemoteResult(
        success: false,
        error: 'Not authenticated',
        errorCode: AppErrorCode.syncAuthenticatedSessionMissing,
      );
    }
    _ownershipGuard.requireOwnedAuthenticatedPartition();

    final authority = _createAuthority();
    try {
      AppLogger.instance.event(LogEvents.syncRemoteWipeStarted);
      authority.requireCurrent();
      if (authority.session?.user.id != userId ||
          (expectedUserId != null && expectedUserId != userId)) {
        throw const SyncAuthContextChanged();
      }
      final build = await _requireInstalledBuildNumber();
      late final _WipeLocalSnapshot initial;
      await serializeSyncKeyMaterialMutation(_secureStorage, () async {
        // Admission can expire while this wipe waits for its FIFO turn.
        authority.requireCurrent();
        initial = await _readLocalSnapshot(authority, userId);
      });
      final existingPending = initial.pendingWipe;
      authority.requireCurrent();
      // SDK authorization can await token refresh; pin this destructive RPC
      // so a later session cannot supply its credentials at dispatch.
      final accessToken = authority.session!.accessToken;
      final counts = await _supabase
          .rpc<Map<String, dynamic>>(
            'wipe_own_sync_data',
            params: existingPending == null
                ? null
                : {'p_reset_nonce': existingPending.nonce},
          )
          .setHeader('Authorization', 'Bearer $accessToken')
          .setHeader(_buildHeader, build);
      authority.requireCurrent();
      final conversationsDeleted =
          (counts['conversations_deleted'] as num?)?.toInt() ?? 0;
      final messagesDeleted =
          (counts['messages_deleted'] as num?)?.toInt() ?? 0;
      final attachmentsDeleted =
          (counts['attachments_deleted'] as num?)?.toInt() ?? 0;
      final resetGeneration = (counts['reset_generation'] as num?)?.toInt();
      final resetNonce = counts['reset_nonce'];
      if (resetGeneration == null ||
          resetGeneration <= 0 ||
          resetNonce is! String ||
          resetNonce.isEmpty ||
          base64Decode(resetNonce).length != 32 ||
          (existingPending != null &&
              (existingPending.generation != resetGeneration ||
                  existingPending.nonce != resetNonce))) {
        throw StateError('Remote wipe returned an invalid reset capability');
      }

      await serializeSyncKeyMaterialMutation(_secureStorage, () async {
        await _requireLocalSnapshot(authority, userId, initial);
        await withSyncStorageWriteVeto(
          _secureStorage,
          authority.requireCurrent,
          () => _writePendingRemoteWipe(
            generation: resetGeneration,
            nonce: resetNonce,
            blobCleanupPending: true,
          ),
        );
      });
      authority.requireCurrent();
      final pending = (
        generation: resetGeneration,
        nonce: resetNonce,
        blobCleanupPending: true,
      );
      if (!await completePendingBlobCleanup(
        userId,
        pending,
        authority: authority,
        checkSnapshot: () => _requireLocalSnapshot(authority, userId, (
          journal: initial.journal,
          generation: initial.generation,
          pendingWipe: pending,
        )),
      )) {
        return WipeRemoteResult(
          success: false,
          error:
              'Remote records were removed, but attachment cleanup did not '
              'complete. Retry the wipe.',
          conversationsDeleted: conversationsDeleted,
          messagesDeleted: messagesDeleted,
          attachmentsDeleted: attachmentsDeleted,
          errorCode: AppErrorCode.syncAuthCleanupPending,
          outcomeUnknown: true,
        );
      }

      final settled = (
        generation: initial.generation,
        journal: initial.journal,
        pendingWipe: (
          generation: resetGeneration,
          nonce: resetNonce,
          blobCleanupPending: false,
        ),
      );
      await serializeSyncKeyMaterialMutation(_secureStorage, () async {
        await _clearJoinedLocalSyncData(
          isCurrent: authority.isCurrent,
          checkSnapshot: () =>
              _requireLocalSnapshot(authority, userId, settled),
        );
        await _requireLocalSnapshot(authority, userId, (
          generation: settled.generation,
          journal: null,
          pendingWipe: settled.pendingWipe,
        ));
        await withSyncStorageWriteVeto(
          _secureStorage,
          authority.requireCurrent,
          () => _secureStorage.write(
            _keyResetGeneration,
            resetGeneration.toString(),
          ),
        );
      });
      authority.requireCurrent();
      AppLogger.instance.event(
        LogEvents.syncRemoteWipeOk,
        fields: {
          'conversationCount': LogValue.count(conversationsDeleted),
          'messageCount': LogValue.count(messagesDeleted),
          'attachmentCount': LogValue.count(attachmentsDeleted),
        },
      );
      return WipeRemoteResult(
        success: true,
        conversationsDeleted: conversationsDeleted,
        messagesDeleted: messagesDeleted,
        attachmentsDeleted: attachmentsDeleted,
      );
    } catch (error, stackTrace) {
      final diagnostic = syncRemoteWipeFailure(error);
      AppLogger.instance.event(
        diagnostic.outcome == LogOutcome.timedOut
            ? LogEvents.syncRemoteWipeTimedOut
            : LogEvents.syncRemoteWipeFailed,
        fields: diagnostic.fields,
        error: diagnostic,
        stackTrace: stackTrace,
        localErrorDetail: false,
      );
      return WipeRemoteResult(
        success: false,
        error: 'Remote wipe failed before completion',
        errorCode: diagnostic.errorCode,
        outcomeUnknown:
            diagnostic.outcome == LogOutcome.timedOut ||
            diagnostic.outcome == LogOutcome.degraded,
      );
    } finally {
      await authority.close();
    }
  }

  static final _activeDispatches = <String>{};
  static final _resetSendHistory = <String, _ResetSendHistory>{};
  // The Supabase client lives across account facade rebuilds in this launch.
  static final _deferredResets =
      Expando<
        Map<
          String,
          ({SyncResetDispatchIntent intent, SyncResetRefusal refusal})
        >
      >();
  static final _buildFormat = RegExp(r'[0-9]{1,19}');
  static const _buildHeader = 'x-unbound-app-build';

  static Future<String> _installedBuildNumber() async =>
      (await PackageInfo.fromPlatform()).buildNumber;

  static Future<String> _requireInstalledBuildNumber() async {
    final build = await _withinResetDeadline(
      _installedBuildNumber(),
      InteractionBudgets.storage,
    );
    if (_buildFormat.matchAsPrefix(build)?.end != build.length) {
      throw StateError('Invalid installed build');
    }
    return build;
  }

  static _ReportResetDispatch _startDispatchReport() {
    final stopwatch = Stopwatch()..start();
    final operationId = identityHashCode(stopwatch);
    AppLogger.instance.event(
      LogEvents.syncRemoteWipeStarted,
      fields: {
        'operationId': LogValue.count(operationId),
        'stage': LogValue.token('fresh_reset'),
      },
    );
    return (
      SyncResetDispatchStatus status,
      LogEvent event,
      String reason, {
      int? generation,
      String? errorCode,
    }) {
      AppLogger.instance.event(
        event,
        fields: {
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          'reason': LogValue.token(reason),
          if (errorCode != null) 'errorCode': LogValue.errorCode(errorCode),
          'stage': LogValue.token('fresh_reset'),
        },
      );
      return (status: status, resetGeneration: generation);
    };
  }

  /// Starts a fresh reset or resumes this account's saved intent on demand.
  /// The caller owns the transfer fence. Passphrase setup consumes the receipt.
  Future<SyncResetDispatchResult> dispatchFreshReset() async {
    final finish = _startDispatchReport();
    RemoteWipeAuthority? authority;
    String? activeOwner;
    SyncResetDispatchIntent? intent;
    var canClearIntent = false;
    var stage = 'authority_unavailable';
    try {
      final owner = _ownershipGuard.requireOwnedAuthenticatedPartition();
      authority = _createAuthority();
      final session = authority.session;
      if (session == null ||
          session.user.id != owner ||
          _secureStorage.localDataIdentity.userId != owner) {
        throw const SyncAuthContextChanged();
      }
      authority.requireCurrent();
      if (!_activeDispatches.add(owner)) {
        return finish(
          SyncResetDispatchStatus.failed,
          LogEvents.syncRemoteWipeBlocked,
          'dispatch_in_progress',
          errorCode: AppErrorCode.syncAuthInProgress,
        );
      }
      activeOwner = owner;

      final journal = SyncResetDispatchJournal(_secureStorage);
      stage = 'intent_read_failed';
      intent = await journal.read();
      authority.requireCurrent();
      if (intent?.phase == SyncResetDispatchPhase.settled) {
        return finish(
          SyncResetDispatchStatus.settled,
          LogEvents.syncRemoteWipeOk,
          'already_settled',
          generation: intent!.resetGeneration,
        );
      }
      // Match the durable tuple so a replaced or erased journal cannot
      // inherit a refusal from an older reset.
      if (_deferredResets[_supabase]?[owner]
          case (intent: final previous, refusal: final refusal)
          when intent != null &&
              _sameResetTuple(intent, previous) &&
              intent.phase == previous.phase) {
        return _finishRefusal(refusal, intent, finish);
      }
      _deferredResets[_supabase]?.remove(owner);
      stage = 'build_unavailable';
      final build = await _requireInstalledBuildNumber();
      stage = 'authority_unavailable';
      authority.requireCurrent();
      if (intent == null) {
        stage = 'generation_read_failed';
        final expected = await _readExpectedGeneration() ?? 0;
        authority.requireCurrent();
        intent = SyncResetDispatchIntent.create(expected);
        stage = 'intent_write_failed';
        await journal.write(intent);
        _resetSendHistory[owner] = _ResetSendHistory(intent, mintedHere: true);
      }
      stage = 'authority_unavailable';
      authority.requireCurrent();

      if (intent.phase == SyncResetDispatchPhase.dispatching) {
        final history = _sendHistoryFor(owner, intent);
        // A later completion cannot make this attempt's refusal safe to clear.
        canClearIntent = history.mintedHere && history.earlierSendsReconciled;
        stage = 'dispatch_unknown';
        final generation = await _sendFreshReset(history, session, build);
        authority.requireCurrent();
        if (generation is! int || generation != intent.resetGeneration) {
          throw StateError('Invalid reset generation in dispatch reply');
        }
        stage = 'cleanup_marker_write_failed';
        intent = intent.withPhase(SyncResetDispatchPhase.cleanupPending);
        await journal.write(intent);
        _resetSendHistory.remove(owner);
      }

      stage = 'cleanup_unknown';
      authority.requireCurrent();
      final pending = await _retirementPending(intent, session, build);
      authority.requireCurrent();
      if (pending > 0) {
        return finish(
          SyncResetDispatchStatus.cleanupPending,
          LogEvents.syncRemoteBlobCleanupDegraded,
          'inventory_pending',
          generation: intent.resetGeneration,
          errorCode: AppErrorCode.syncAuthCleanupPending,
        );
      }
      stage = 'settled_marker_write_failed';
      await journal.write(intent.withPhase(SyncResetDispatchPhase.settled));
      authority.requireCurrent();
      return finish(
        SyncResetDispatchStatus.settled,
        LogEvents.syncRemoteWipeOk,
        'inventory_settled',
        generation: intent.resetGeneration,
      );
      // log-hygiene: ignore _reportDispatchFailure emits the terminal dispatch event.
    } on Object catch (error) {
      return await _reportDispatchFailure(
        error,
        stage,
        authority,
        intent,
        activeOwner,
        finish,
        canClearIntent: canClearIntent,
      );
    } finally {
      try {
        await authority?.close();
      } finally {
        if (activeOwner != null) _activeDispatches.remove(activeOwner);
      }
    }
  }

  static _ResetSendHistory _sendHistoryFor(
    String owner,
    SyncResetDispatchIntent intent,
  ) {
    final history = _resetSendHistory[owner];
    if (history != null && _sameResetTuple(history.intent, intent)) {
      return history;
    }
    return _resetSendHistory[owner] = _ResetSendHistory(
      intent,
      mintedHere: false,
    );
  }

  Future<SyncResetDispatchResult> _reportDispatchFailure(
    Object error,
    String stage,
    RemoteWipeAuthority? authority,
    SyncResetDispatchIntent? intent,
    String? owner,
    _ReportResetDispatch finish, {
    required bool canClearIntent,
  }) async {
    final refusal = switch (stage) {
      'dispatch_unknown' => classifySyncResetResponse(error, cleanup: false),
      'cleanup_unknown' => classifySyncResetResponse(error, cleanup: true),
      _ => null,
    };
    if (refusal != null && intent != null && owner != null) {
      if (refusal.status == SyncResetDispatchStatus.staleGeneration ||
          refusal.status == SyncResetDispatchStatus.capabilityMismatch) {
        if (!canClearIntent) return _finishRefusal(refusal, intent, finish);
        try {
          authority!.requireCurrent();
          await SyncResetDispatchJournal(_secureStorage).clear();
          _resetSendHistory.remove(owner);
          // log-hygiene: ignore finish reports the failed intent clear.
        } on Object {
          return finish(
            refusal.status,
            LogEvents.syncRemoteWipeFailed,
            refusal.status == SyncResetDispatchStatus.staleGeneration
                ? 'stale_intent_clear_failed'
                : 'dead_intent_clear_failed',
            errorCode: AppErrorCode.syncAuthSecureStorageFailed,
          );
        }
      } else if (refusal.status != SyncResetDispatchStatus.cleanupPending &&
          refusal.status != SyncResetDispatchStatus.signInRequired) {
        final deferred = _deferredResets[_supabase] ??= {};
        deferred[owner] = (intent: intent, refusal: refusal);
      }
      return _finishRefusal(refusal, intent, finish);
    }
    final (status, event) = switch (stage) {
      'build_unavailable' => (
        SyncResetDispatchStatus.buildUnavailable,
        LogEvents.syncRemoteWipeBlocked,
      ),
      'cleanup_unknown' || 'settled_marker_write_failed' => (
        SyncResetDispatchStatus.cleanupPending,
        LogEvents.syncRemoteBlobCleanupDegraded,
      ),
      'dispatch_unknown' || 'cleanup_marker_write_failed' => (
        SyncResetDispatchStatus.dispatchUnknown,
        error is TimeoutException
            ? LogEvents.syncRemoteWipeTimedOut
            : LogEvents.syncRemoteWipeFailed,
      ),
      _ => (SyncResetDispatchStatus.failed, LogEvents.syncRemoteWipeFailed),
    };
    return finish(
      status,
      event,
      stage,
      generation: status == SyncResetDispatchStatus.cleanupPending
          ? intent?.resetGeneration
          : null,
      errorCode: switch (stage) {
        'intent_read_failed' ||
        'intent_write_failed' ||
        'cleanup_marker_write_failed' ||
        'settled_marker_write_failed' =>
          AppErrorCode.syncAuthSecureStorageFailed,
        'build_unavailable' => AppErrorCode.operationInvalidFormat,
        'cleanup_unknown' => AppErrorCode.syncAuthCleanupPending,
        _ when error is TimeoutException => AppErrorCode.operationTimedOut,
        'dispatch_unknown' => AppErrorCode.syncAuthOutcomeUnknown,
        _ => AppErrorCode.syncAuthStateInvalid,
      },
    );
  }

  static SyncResetDispatchResult _finishRefusal(
    SyncResetRefusal refusal,
    SyncResetDispatchIntent intent,
    _ReportResetDispatch finish,
  ) => finish(
    refusal.status,
    refusal.event,
    refusal.reason,
    generation: intent.phase == SyncResetDispatchPhase.cleanupPending
        ? intent.resetGeneration
        : null,
    errorCode: refusal.errorCode,
  );

  Future<Object?> _sendFreshReset(
    _ResetSendHistory history,
    Session session,
    String build,
  ) async {
    final reply = await _withinResetDeadline(
      history.track(
        () => _supabase
            .rpc<Map<String, dynamic>>(
              'wipe_own_sync_data_v2',
              params: {
                'p_expected_generation': history.intent.expectedGeneration,
                'p_capability': history.intent.capability,
              },
            )
            .setHeader('Authorization', 'Bearer ${session.accessToken}')
            .setHeader(_buildHeader, build),
      ),
      InteractionBudgets.network,
    );
    return reply['reset_generation'];
  }

  Future<int> _retirementPending(
    SyncResetDispatchIntent intent,
    Session session,
    String build,
  ) async {
    final reply = await _withinResetDeadline(
      _supabase.functions.invoke(
        'sync-blob-storage',
        headers: {
          'Authorization': 'Bearer ${session.accessToken}',
          _buildHeader: build,
        },
        body: {
          'action': 'retirement-cleanup',
          'resetGeneration': intent.resetGeneration.toString(),
          'capability': intent.capability,
        },
      ),
      const Duration(seconds: 150),
    );
    // The retirement action ends with a capability-authorized status read.
    // The ordinary cleanup-status endpoint requires the current generation.
    if (reply.data case {
      'pending': final int pending,
    } when reply.status == 200 && pending >= 0 && pending <= 4097) {
      return pending;
    }
    throw StateError('Invalid retirement cleanup status');
  }

  static Future<T> _withinResetDeadline<T>(Future<T> future, Duration within) =>
      bounded(
        future,
        within: within,
        onTimeout: LogEvents.syncRemoteWipeTimedOut,
        // dispatchFreshReset owns the content-free terminal event.
        reportError: (_, _) {},
      );

  Future<int> _deleteBlobPrefix(
    RemoteBlobStore store,
    String prefix, {
    SyncAccountOperationAuthority? authority,
  }) async {
    authority?.requireCurrent();
    _requireReplacementCurrent();
    final keys = await store.listObjectKeys(prefix: prefix);
    authority?.requireCurrent();
    _requireReplacementCurrent();
    if (keys.isNotEmpty) {
      await store.deleteObjects(keys);
      authority?.requireCurrent();
    }
    _requireReplacementCurrent();
    return keys.length;
  }

  void _requireLocalSnapshotAuthority(
    SyncAccountOperationAuthority authority,
    String userId,
  ) {
    authority.requireCurrent();
    _requireReplacementCurrent();
    if (_ownershipGuard.requireOwnedAuthenticatedPartition() != userId) {
      throw const SyncAuthContextChanged();
    }
  }

  Future<_WipeLocalSnapshot> _readLocalSnapshot(
    SyncAccountOperationAuthority authority,
    String userId, {
    bool compare = false,
  }) async {
    void check() => _requireLocalSnapshotAuthority(authority, userId);
    Future<String?> read(String key) {
      check();
      return compare
          ? readSyncIdentityComparison(
              _secureStorage,
              key,
              requireCurrent: check,
            )
          : _secureStorage.read(key);
    }

    final journal = await read(_keyPendingIdentity);
    final rawGeneration = await read(_keyResetGeneration);
    check();
    final generation = CloudAccountStateService.parseStoredResetGeneration(
      rawGeneration,
    );
    final rawWipe = await read(_keyPendingRemoteWipe);
    check();
    return (
      generation: generation,
      journal: journal,
      pendingWipe: CloudAccountStateService.parsePendingRemoteWipe(rawWipe),
    );
  }

  Future<void> _requireLocalSnapshot(
    SyncAccountOperationAuthority authority,
    String userId,
    _WipeLocalSnapshot expected,
  ) async {
    if (await _readLocalSnapshot(authority, userId, compare: true) !=
        expected) {
      throw const SyncAuthContextChanged();
    }
    authority.requireCurrent();
  }

  Future<bool> completePendingBlobCleanup(
    String userId,
    ({int generation, String nonce, bool blobCleanupPending}) pending, {
    SyncAccountOperationAuthority? authority,
    Future<void> Function()? checkSnapshot,
  }) async {
    _requireReplacementCurrent();
    final captured = authority ?? _createAuthority();
    if (!pending.blobCleanupPending) {
      if (authority == null) await captured.close();
      return true;
    }
    try {
      late final _WipeLocalSnapshot expected;
      Future<void> checkIdentitySnapshot(Future<void> Function() check) async {
        _requireLocalSnapshotAuthority(captured, userId);
        await check();
        _requireLocalSnapshotAuthority(captured, userId);
      }

      await serializeSyncKeyMaterialMutation(_secureStorage, () async {
        if (checkSnapshot != null) {
          // The identity operation's snapshot includes this exact wipe tuple.
          await checkIdentitySnapshot(checkSnapshot);
        } else {
          expected = await _readLocalSnapshot(captured, userId);
          if (expected.pendingWipe != pending) {
            throw const SyncAuthContextChanged();
          }
        }
      });
      captured.requireCurrent();
      final deletedPrimary = await _deleteBlobPrefix(
        _blobStore,
        '$userId/',
        authority: captured,
      );
      final deletedLegacy = await _deleteBlobPrefix(
        _legacyBlobStore,
        userId,
        authority: captured,
      );
      captured.requireCurrent();
      final store = _blobStore;
      if (store is GenerationRemoteBlobStore &&
          await (store as GenerationRemoteBlobStore).getCleanupPendingCount() !=
              0) {
        // Issued uploads can still land after an empty listing. Only the
        // server's durable obligation inventory can prove cleanup settled.
        throw const FailureDiagnostic(
          reason: 'remote_blob_cleanup_pending',
          errorCode: AppErrorCode.syncAuthCleanupPending,
        );
      }
      captured.requireCurrent();
      await serializeSyncKeyMaterialMutation(_secureStorage, () async {
        if (checkSnapshot != null) {
          await checkIdentitySnapshot(checkSnapshot);
        } else {
          await _requireLocalSnapshot(captured, userId, expected);
        }
        await withSyncStorageWriteVeto(
          _secureStorage,
          captured.requireCurrent,
          () => _writePendingRemoteWipe(
            generation: pending.generation,
            nonce: pending.nonce,
            blobCleanupPending: false,
          ),
        );
      });
      captured.requireCurrent();
      AppLogger.instance.event(
        LogEvents.syncRemoteBlobCleanupOk,
        fields: {
          'deletedCount': LogValue.count(deletedPrimary + deletedLegacy),
        },
      );
      return true;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncRemoteBlobCleanupDegraded,
        fields: {
          'retryable': LogValue.flag(true),
          ...syncAuthenticationFailure(error).fields,
        },
        error: syncAuthenticationFailure(error),
        stackTrace: stackTrace,
        localErrorDetail: false,
      );
      return false;
    } finally {
      if (authority == null) await captured.close();
    }
  }
}

typedef _WipeLocalSnapshot = ({
  int? generation,
  String? journal,
  ({int generation, String nonce, bool blobCleanupPending})? pendingWipe,
});
