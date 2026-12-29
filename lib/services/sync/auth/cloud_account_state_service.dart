// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' show ClientException;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/departed_account_erasure.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_event.dart' show LogOutcome;
import '../../logging/log_fields.dart';
import '../../logging/failure_diagnostics.dart';
import '../../logging/failure_diagnosis.dart';
import '../../storage/secure_storage_service.dart';
import '../attachment_sync_operation.dart';
import '../auth_departure_coordinator.dart';
import '../bounded_postgrest.dart';
import '../sync_auth_failure.dart';
import '../sync_auth_service.dart';
import '../sync_encryption_service.dart' show serializeSyncKeyMaterialMutation;
import '../sync_identity_guard.dart';
import '../sync_remote_pager.dart';
import '../sync_types.dart';
import 'remote_data_wiper.dart';
import 'sync_sign_in_operation.dart';
import 'sync_sign_in_service.dart';

final _probeRetirementKey = Object();

/// Scopes retirement to one cloud account read through the existing auth API.
Future<SyncCloudAccountState> runCloudAccountProbe(
  Future<SyncCloudAccountState> Function() read,
  bool Function() isRetired,
) {
  bool Function()? retirement = isRetired;
  return runZoned(
    read,
    zoneValues: {
      _probeRetirementKey: () {
        // Claim once so nested reads cannot inherit this evaluation's owner.
        final claim = retirement;
        retirement = null;
        return claim;
      },
    },
  );
}

/// Session evidence retains the facade's original session and ABA fences.
abstract interface class CloudAccountEvidence implements RemoteWipeAuthority {
  /// Session freshness independently of a revocable attachment phase.
  bool isSessionCurrent();
  void expectSignedOut();
}

typedef _ObservedResetGeneration = ({
  int value,
  bool inferred,
  String? localSalt,
});

/// Classifies cloud account state and coordinates reset-generation recovery.
/// Auth lifetime and partition transitions remain owned by the facade.
final class CloudAccountStateService {
  CloudAccountStateService({
    required SupabaseClient supabase,
    required SecureStorageService secureStorage,
    required SyncIdentityGuard ownershipGuard,
    required CloudAccountEvidence Function() createEvidence,
    required SyncSignInOperation? Function() replacementOperation,
    required bool Function() replacementLeaseIsActive,
    required void Function() requireReplacementCurrent,
    required bool Function() isDisposed,
    required bool Function() isAuthenticated,
    required this.bootstrapRefusal,
    required Future<T> Function<T>(
      Future<T> Function() operation, {
      required String operationName,
      Duration? within,
    })
    boundedAuthRead,
    required Future<AuthDepartureLease?> Function() beginAuthDeparture,
    required Future<void>? Function(
      CloudAccountEvidence,
      Future<void> Function(AuthDepartureLease),
    )
    handOffAttachmentDeparture,
    required void Function(AuthDepartureLease?) finishAuthDeparture,
    required this.prepareForAuthDeparture,
    this.onWipedAccountSignOut,
    required Future<void> Function(SignOutScope) signOutDepartingSession,
    required LocalDataIdentityActivation activateLocalDataIdentity,
    required DepartedSyncCleanup Function(Session?, bool Function())
    beginSyncCleanup,
    required Future<void> Function(DepartedSyncCleanup, Future<void> Function())
    eraseSyncSlots,
    required Future<void> Function({bool Function()? isCurrent})
    clearLocalSyncData,
    required Session? Function() replacementSession,
    required void Function(SyncAuthState) updateState,
    required String resetGenerationKey,
    required String pendingRemoteWipeKey,
    required String encryptionSaltKey,
    required String pendingEncryptionIdentityKey,
  }) : _supabase = supabase,
       _secureStorage = secureStorage,
       _ownershipGuard = ownershipGuard,
       _createEvidence = createEvidence,
       _readReplacementOperation = replacementOperation,
       _replacementLeaseIsActive = replacementLeaseIsActive,
       _requireReplacementCurrent = requireReplacementCurrent,
       _isDisposed = isDisposed,
       _isAuthenticated = isAuthenticated,
       _boundedAuthRead = boundedAuthRead,
       _beginAuthDeparture = beginAuthDeparture,
       _handOffAttachmentDeparture = handOffAttachmentDeparture,
       _finishAuthDeparture = finishAuthDeparture,
       _signOutDepartingSession = signOutDepartingSession,
       _activateLocalDataIdentity = activateLocalDataIdentity,
       _beginSyncCleanup = beginSyncCleanup,
       _eraseSyncSlots = eraseSyncSlots,
       _clearLocalSyncData = clearLocalSyncData,
       _replacementSession = replacementSession,
       _updateState = updateState,
       _keyResetGeneration = resetGenerationKey,
       _keyPendingRemoteWipe = pendingRemoteWipeKey,
       _keyEncryptionSalt = encryptionSaltKey,
       _keyPendingEncryptionIdentity = pendingEncryptionIdentityKey;

  final SupabaseClient _supabase;
  final SecureStorageService _secureStorage;
  final SyncIdentityGuard _ownershipGuard;
  final CloudAccountEvidence Function() _createEvidence;
  final SyncSignInOperation? Function() _readReplacementOperation;
  final bool Function() _replacementLeaseIsActive;
  final void Function() _requireReplacementCurrent;
  final bool Function() _isDisposed;
  final bool Function() _isAuthenticated;

  /// Null when the ciphertext session is admitted, otherwise why not.
  final Future<FailureDiagnostic?> Function() bootstrapRefusal;
  final Future<T> Function<T>(
    Future<T> Function() operation, {
    required String operationName,
    Duration? within,
  })
  _boundedAuthRead;
  final Future<AuthDepartureLease?> Function() _beginAuthDeparture;
  final Future<void>? Function(
    CloudAccountEvidence,
    Future<void> Function(AuthDepartureLease),
  )
  _handOffAttachmentDeparture;
  final void Function(AuthDepartureLease?) _finishAuthDeparture;
  final Future<void> Function(AuthDepartureLease?) prepareForAuthDeparture;
  final void Function(GoTrueClient)? onWipedAccountSignOut;
  final Future<void> Function(SignOutScope) _signOutDepartingSession;
  final LocalDataIdentityActivation _activateLocalDataIdentity;
  final DepartedSyncCleanup Function(Session?, bool Function())
  _beginSyncCleanup;
  final Future<void> Function(DepartedSyncCleanup, Future<void> Function())
  _eraseSyncSlots;
  final Future<void> Function({bool Function()? isCurrent}) _clearLocalSyncData;
  final Session? Function() _replacementSession;
  final void Function(SyncAuthState) _updateState;
  final String _keyResetGeneration;
  final String _keyPendingRemoteWipe;
  final String _keyEncryptionSalt;
  final String _keyPendingEncryptionIdentity;

  SyncSignInOperation? get _replacementOperation => _readReplacementOperation();
  bool get _disposed => _isDisposed();
  bool get isAuthenticated => _isAuthenticated();
  User? get currentUser => _supabase.auth.currentUser;

  Future<SyncSignInProfileStatus> classifySyncProfile(
    Map<String, dynamic>? profile, {
    Future<bool>? resetPendingFuture,
  }) async {
    if (profile == null) {
      // Older wipe deployments deleted the profile but retained this
      // server-only reset guard. A missing row without the guard is the
      // legitimate first-setup state.
      final resetPending =
          await (resetPendingFuture ??
              _boundedAuthRead(
                () =>
                    _supabase.rpc<bool>('is_own_sync_encryption_reset_pending'),
                operationName: 'reset_pending',
              ));
      if (!resetPending) return SyncSignInProfileStatus.newUser;
      return await readPendingRemoteWipe() == null
          ? SyncSignInProfileStatus.accountWiped
          : SyncSignInProfileStatus.ownedResetPending;
    }

    final salt = profile['encryption_salt'] as String?;
    final isDeleted = profile['is_deleted'] == true || salt == 'DELETED';
    final serverGeneration =
        (profile['reset_generation'] as num?)?.toInt() ?? 0;
    final pendingReset = await readPendingRemoteWipe();
    final ownsReset =
        pendingReset != null && pendingReset.generation == serverGeneration;
    if (isDeleted) {
      return ownsReset
          ? SyncSignInProfileStatus.ownedResetPending
          : SyncSignInProfileStatus.accountWiped;
    }
    final hasActiveSalt = salt != null && salt.trim().isNotEmpty;
    return hasActiveSalt
        ? SyncSignInProfileStatus.existingUser
        : SyncSignInProfileStatus.newUser;
  }

  Future<({int generation, String nonce, bool blobCleanupPending})?>
  readPendingRemoteWipe() async =>
      parsePendingRemoteWipe(await _secureStorage.read(_keyPendingRemoteWipe));

  static ({int generation, String nonce, bool blobCleanupPending})?
  parsePendingRemoteWipe(String? raw) {
    if (raw == null) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('invalid reset state');
      }
      final generation = decoded['generation'];
      final nonce = decoded['nonce'];
      final blobCleanupPending = decoded['blob_cleanup_pending'];
      if (generation is! int ||
          generation <= 0 ||
          nonce is! String ||
          nonce.isEmpty ||
          blobCleanupPending is! bool ||
          base64Decode(nonce).length != 32) {
        throw const FormatException('invalid reset capability');
      }
      return (
        generation: generation,
        nonce: nonce,
        blobCleanupPending: blobCleanupPending,
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.syncStateValidationFailed,
        fields: {'stateType': LogValue.token('pending_remote_wipe')},
        error: error.runtimeType,
        localErrorDetail: true,
      );
      throw StateError('Invalid pending remote wipe state');
    }
  }

  Future<bool> ownsPendingResetGeneration([int? generation]) async {
    final pending = await readPendingRemoteWipe();
    return pending != null &&
        (generation == null || pending.generation == generation);
  }

  Future<void> writePendingRemoteWipe({
    required int generation,
    required String nonce,
    required bool blobCleanupPending,
  }) {
    _requireReplacementCurrent();
    return _secureStorage.write(
      _keyPendingRemoteWipe,
      jsonEncode({
        'generation': generation,
        'nonce': nonce,
        'blob_cleanup_pending': blobCleanupPending,
      }),
    );
  }

  Future<int?> getStoredResetGeneration() async {
    return parseStoredResetGeneration(
      await _secureStorage.read(_keyResetGeneration),
    );
  }

  /// Validates a generation captured from the scoped secure store.
  static int? parseStoredResetGeneration(String? raw) {
    if (raw == null) return null;
    final parsed = int.tryParse(raw);
    if (parsed == null || parsed < 0) {
      throw StateError('Invalid local reset generation state');
    }
    return parsed;
  }

  Future<SyncCloudAccountState> getCloudAccountState({
    bool allowSameIdentityTransition = false,
  }) async {
    final read = await readCloudAccountState(
      allowSameIdentityTransition: allowSameIdentityTransition,
    );
    await read.authority.close();
    return read.state;
  }

  /// Delivers the state with the evidence it was read under still open, so a
  /// consumer can refuse to act once that session is gone.
  Future<CloudAccountRead> readCloudAccountState({
    bool allowSameIdentityTransition = false,
  }) async {
    final claimRetirement = Zone.current[_probeRetirementKey];
    final isRetired = claimRetirement is bool Function()? Function()
        ? claimRetirement()
        : null;
    void requireActive() {
      if (isRetired?.call() == true) throw const SyncAuthContextChanged();
    }

    final stopwatch = Stopwatch()..start();
    final operationId = identityHashCode(stopwatch);
    AppLogger.instance.event(
      LogEvents.syncCloudAccountStarted,
      fields: {
        'operation': LogValue.token('cloud_state_read'),
        'operationId': LogValue.count(operationId),
      },
    );
    final evidence = _createEvidence();
    var delivered = false;
    try {
      final state = await _getCloudAccountState(
        evidence,
        allowSameIdentityTransition: allowSameIdentityTransition,
        requireActive: isRetired == null ? null : requireActive,
      );
      requireActive();
      AppLogger.instance.event(
        LogEvents.syncCloudAccountOk,
        fields: {
          'operation': LogValue.token('cloud_state_read'),
          'operationId': LogValue.count(operationId),
          'state': LogValue.token(state.name),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
      delivered = true;
      return CloudAccountRead(state, evidence);
    } catch (error) {
      final retired = isRetired?.call() == true;
      const refusal = SyncAuthContextChanged();
      final diagnostic = retired
          ? FailureDiagnostic(
              reason: LogOutcome.cancelled.name,
              errorCode: AppErrorCode.syncAuthCancelled,
              outcome: LogOutcome.cancelled,
              cause: refusal,
            )
          : FailureDiagnostic.cloudAccount(
              error is CloudAccountStaleReplacement
                  ? const FailureDiagnostic(
                      reason: 'stale_auth_evidence',
                      errorCode: AppErrorCode.syncAuthCancelled,
                      outcome: LogOutcome.blocked,
                    )
                  : error,
              signedOut: !isAuthenticated,
            );
      AppLogger.instance.event(
        diagnostic.cloudAccountEvent,
        fields: {
          'operation': LogValue.token('cloud_state_read'),
          'operationId': LogValue.count(operationId),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          ...diagnostic.fields,
        },
      );
      if (retired) throw refusal;
      if (diagnostic.outcome == LogOutcome.observed) {
        delivered = true;
        return CloudAccountRead(
          SyncCloudAccountState.unauthenticated,
          evidence,
        );
      }
      if (error is BoundedRemoteTimeout || error is SyncReasonException) {
        rethrow;
      }
      if (error is SocketException || error is ClientException) {
        throw SyncReasonException(
          SyncStatusReason.networkErrorWillRetry,
          cause: diagnostic,
        );
      }
      // Unknown is not evidence of deletion or of a replacement identity.
      throw SyncReasonException(
        SyncStatusReason.accountValidityCheckFailed,
        cause: diagnostic,
      );
    } finally {
      if (!delivered) await evidence.close();
    }
  }

  Future<SyncCloudAccountState> _getCloudAccountState(
    CloudAccountEvidence evidence, {
    required bool allowSameIdentityTransition,
    bool persistInferredGeneration = true,
    void Function()? requireActive,
    void Function(_ObservedResetGeneration)? onCurrentGeneration,
  }) async {
    requireActive?.call();
    final userId = evidence.session?.user.id;
    if (userId == null) return SyncCloudAccountState.unauthenticated;
    evidence.requireCurrent();
    if (allowSameIdentityTransition) {
      _ownershipGuard.requirePartitionOwnerDuringSameIdentityTransition();
    } else {
      _ownershipGuard.requireOwnedAuthenticatedPartition();
    }
    // The v3 RPC returns false for both stale sessions and migration
    // contention; refusal alone cannot establish an upgrade wait.
    final refusal = await bootstrapRefusal();
    if (refusal != null) throw refusal;
    requireActive?.call();
    evidence.requireCurrent();

    final pendingIdentity = await _secureStorage.read(
      _keyPendingEncryptionIdentity,
    );
    evidence.requireCurrent();
    final pendingWipe = await _secureStorage.read(_keyPendingRemoteWipe);
    requireActive?.call();
    evidence.requireCurrent();
    final profile = await _boundedAuthRead(
      () => _supabase
          .from('user_sync_profiles')
          .select('encryption_salt, is_deleted, reset_generation')
          .eq('id', userId)
          .maybeSingle(),
      operationName: 'cloud_account_state',
    );
    requireActive?.call();
    evidence.requireCurrent();
    final serverGeneration =
        (profile?['reset_generation'] as num?)?.toInt() ?? 0;
    final profileStatus = await classifySyncProfile(profile);
    requireActive?.call();
    evidence.requireCurrent();
    final terminalState = _terminalCloudState(profileStatus);
    if (terminalState != null) return terminalState;

    final storedGeneration = await getStoredResetGeneration();
    requireActive?.call();
    evidence.requireCurrent();
    var localGeneration = storedGeneration;
    String? localSalt;
    if (localGeneration == null) {
      localSalt = await _secureStorage.read(_keyEncryptionSalt);
      requireActive?.call();
      evidence.requireCurrent();
      final serverSalt = profile!['encryption_salt'] as String;
      if (serverGeneration == 0 || localSalt == serverSalt) {
        // Recovery inventory may infer the effective generation while the
        // same-owner partition is switching, but that exception is read-only.
        if (!allowSameIdentityTransition && persistInferredGeneration) {
          await serializeSyncKeyMaterialMutation(_secureStorage, () async {
            void check() {
              _ownershipGuard.requireOwnedAuthenticatedPartition();
              evidence.requireCurrent();
              requireActive?.call();
            }

            Future<String?> compare(String key) => readSyncIdentityComparison(
              _secureStorage,
              key,
              requireCurrent: check,
            );
            final latestGeneration = parseStoredResetGeneration(
              await compare(_keyResetGeneration),
            );
            final latestSalt = await compare(_keyEncryptionSalt);
            check();
            if (latestGeneration != null) {
              localGeneration = latestGeneration;
              return;
            }
            if (latestSalt != localSalt ||
                await compare(_keyPendingEncryptionIdentity) !=
                    pendingIdentity ||
                await compare(_keyPendingRemoteWipe) != pendingWipe) {
              throw const CloudAccountStaleReplacement();
            }
            check();
            await withSyncStorageWriteVeto(
              _secureStorage,
              check,
              () => _secureStorage.write(
                _keyResetGeneration,
                serverGeneration.toString(),
              ),
            );
            check();
          });
        }
        localGeneration ??= serverGeneration;
      }
    }
    if (localGeneration != serverGeneration) {
      return SyncCloudAccountState.reauthenticationRequired;
    }
    onCurrentGeneration?.call((
      value: serverGeneration,
      inferred: storedGeneration == null,
      localSalt: localSalt,
    ));
    return SyncCloudAccountState.current;
  }

  SyncCloudAccountState? _terminalCloudState(
    SyncSignInProfileStatus profileStatus,
  ) {
    switch (profileStatus) {
      case SyncSignInProfileStatus.accountWiped:
        return SyncCloudAccountState.accountWiped;
      case SyncSignInProfileStatus.ownedResetPending:
        return SyncCloudAccountState.ownedResetPending;
      case SyncSignInProfileStatus.newUser:
        return SyncCloudAccountState.setupRequired;
      case SyncSignInProfileStatus.unavailable:
        throw const FailureDiagnostic(
          reason: 'profile_unavailable',
          errorCode: AppErrorCode.syncCloudProfileUnavailable,
        );
      case SyncSignInProfileStatus.existingUser:
        return null;
    }
  }

  Future<int> _readVerifiedAttachmentGeneration(
    _ObservedResetGeneration generation,
    CloudAccountEvidence evidence,
  ) async {
    evidence.requireCurrent();
    if (generation.inferred) {
      final salt = await _secureStorage.read(_keyEncryptionSalt);
      evidence.requireCurrent();
      if (salt != generation.localSalt) {
        throw StateError('Attachment generation changed during upload');
      }
    }
    final stored = await getStoredResetGeneration();
    evidence.requireCurrent();
    if (stored == generation.value || (stored == null && generation.inferred)) {
      return generation.value;
    }
    throw StateError('Attachment generation changed during upload');
  }

  Future<void> _releaseAttachmentGenerationEvidence(
    CloudAccountEvidence evidence,
  ) async {
    try {
      await evidence.close();
    } on Object catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.syncAuthObservationDegraded,
        fields: {'operation': LogValue.token('attachment_generation_release')},
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Verifies that this account partition belongs to the active server reset
  /// generation. Returns false for setup-needed profiles, the initiating
  /// client's pending reset, and stale generations. Only authoritative wipe
  /// evidence may sign the session out. Read-only restore/import probes may
  /// opt into the same-owner transition boundary; ordinary sync work must
  /// retain the ready-partition requirement.
  Future<bool> ensureCurrentResetGeneration({
    bool signOutOnMismatch = true,
    bool allowSameIdentityTransition = false,
  }) async {
    final evidence = _createEvidence();
    final attachment = AttachmentSyncOperation.current;
    var retainedEvidence = false;
    try {
      final state = await _getCloudAccountState(
        evidence,
        allowSameIdentityTransition: allowSameIdentityTransition,
        // A revocable attachment phase cannot own a secure-storage mutation.
        // Ordinary sync still persists the inferred generation.
        persistInferredGeneration: attachment == null,
        onCurrentGeneration: attachment == null || allowSameIdentityTransition
            ? null
            : (generation) {
                retainedEvidence = attachment.retainVerifiedResetGeneration(
                  generation: generation.value,
                  sessionIsCurrent: evidence.isSessionCurrent,
                  read: () =>
                      _readVerifiedAttachmentGeneration(generation, evidence),
                  release: () =>
                      unawaited(_releaseAttachmentGenerationEvidence(evidence)),
                );
              },
      );
      if (!evidence.isCurrent()) return false;
      if (state == SyncCloudAccountState.accountWiped && signOutOnMismatch) {
        final handedOff = _handOffAttachmentDeparture(
          evidence,
          (lease) => handleCloudAccountWipedWithinTransition(
            evidence: evidence,
            lease: lease,
          ),
        );
        await (handedOff ?? _handleCloudAccountWipedWithEvidence(evidence));
      }
      return state == SyncCloudAccountState.current && evidence.isCurrent();
    } on CloudAccountStaleReplacement {
      AppLogger.instance.event(
        LogEvents.syncAuthSessionBlocked,
        fields: {'reason': LogValue.token('stale_cloud_state_evidence')},
      );
      return false;
    } on BoundedRemoteTimeout {
      // The bounded read already logged its distinct unknown outcome.
      rethrow;
    } on SocketException {
      throw const SyncReasonException(SyncStatusReason.networkErrorWillRetry);
    } on ClientException {
      throw const SyncReasonException(SyncStatusReason.networkErrorWillRetry);
    } on SyncReasonException {
      rethrow;
    } catch (error) {
      final diagnostic = FailureDiagnostic.cloudAccount(
        error is CloudAccountStaleReplacement
            ? const FailureDiagnostic(
                reason: 'stale_auth_evidence',
                errorCode: AppErrorCode.syncAuthCancelled,
                outcome: LogOutcome.blocked,
              )
            : error,
      );
      AppLogger.instance.event(
        diagnostic.cloudAccountEvent,
        fields: {
          'operation': LogValue.token('reset_generation_read'),
          ...diagnostic.fields,
        },
      );
      throw SyncReasonException(
        SyncStatusReason.accountValidityCheckFailed,
        cause: diagnostic,
      );
    } finally {
      if (!retainedEvidence) await evidence.close();
    }
  }

  /// Reads a replacement workspace identity without adopting its generation.
  ///
  /// Like [getStoredSalt], this read leaves the local generation unchanged.
  /// Re-authentication must defer adoption until the user
  /// has explicitly selected device-wins or cloud-wins, otherwise an automatic
  /// sync can push the preserved pre-reset queue into the new workspace.
  Future<SyncGenerationReauthenticationIdentity>
  readGenerationReauthenticationIdentity() async {
    final userId = currentUser?.id;
    if (userId == null) {
      throw StateError('Not logged in');
    }
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    final refusal = await bootstrapRefusal();
    if (refusal != null) throw refusal;

    final fromGeneration = await getStoredResetGeneration();
    final response = await _boundedAuthRead(
      () => _supabase
          .from('user_sync_profiles')
          .select('encryption_salt, is_deleted, reset_generation')
          .eq('id', userId)
          .maybeSingle(),
      operationName: 'generation_identity_read',
    );
    if (await classifySyncProfile(response) !=
        SyncSignInProfileStatus.existingUser) {
      throw StateError('Sync encryption profile is unavailable');
    }

    final saltString = response!['encryption_salt'] as String;
    final toGeneration = (response['reset_generation'] as num?)?.toInt() ?? 0;
    if (fromGeneration == toGeneration) {
      throw StateError('Sync reset generation no longer requires re-auth');
    }

    return SyncGenerationReauthenticationIdentity(
      salt: Uint8List.fromList(base64Decode(saltString)),
      fromGeneration: fromGeneration,
      toGeneration: toGeneration,
    );
  }

  /// Check if the cloud account is still valid (profile with salt exists)
  /// This detects when another device wiped the cloud data
  /// Returns true if valid, false if wiped/invalid
  Future<bool> isCloudAccountValid() async {
    if (currentUser == null) {
      AppLogger.instance.event(
        LogEvents.syncCloudAccountTrace,
        fields: {
          'stage': LogValue.token('validity_check'),
          'reason': LogValue.token('not_authenticated'),
        },
      );
      return false;
    }
    return ensureCurrentResetGeneration(signOutOnMismatch: false);
  }

  /// Handle cloud account being wiped from another device
  /// Clears local sync state and logs out
  ///
  /// [authority] is the evidence of the read that found the wipe. A session
  /// that changed since that read is refused before anything is touched, and
  /// the departure keeps that evidence instead of adopting the current session.
  Future<void> handleCloudAccountWiped({
    SyncAccountOperationAuthority? authority,
  }) async {
    if (authority != null && !authority.isCurrent()) {
      throw const SyncAuthContextChanged();
    }
    final owned = authority is CloudAccountEvidence ? null : _createEvidence();
    final evidence = owned ?? authority as CloudAccountEvidence;
    try {
      await _handleCloudAccountWipedWithEvidence(evidence);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        failureIsTimedOut(error)
            ? LogEvents.syncCloudAccountTimedOut
            : LogEvents.syncCloudAccountFailed,
        fields: {
          'stage': LogValue.token('wiped_account_logout'),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.syncAuthUnexpectedException,
          ),
        },
        error: error,
        stackTrace: stackTrace,
      );
      rethrow;
    } finally {
      await owned?.close();
    }
  }

  Future<void> _handleCloudAccountWipedWithEvidence(
    CloudAccountEvidence evidence,
  ) async {
    if (!evidence.isCurrent()) return;
    final replacement = _replacementOperation;
    if (replacement != null && _replacementLeaseIsActive()) {
      _requireReplacementCurrent();
      try {
        await handleCloudAccountWipedWithinTransition(evidence: evidence);
      } finally {
        replacement.cancel();
      }
      return;
    }
    final transition = await _beginAuthDeparture();
    try {
      if (!evidence.isCurrent()) return;
      await handleCloudAccountWipedWithinTransition(
        evidence: evidence,
        lease: transition,
      );
    } finally {
      _finishAuthDeparture(transition);
    }
  }

  Future<void> handleCloudAccountWipedWithinTransition({
    CloudAccountEvidence? evidence,
    AuthDepartureLease? lease,
  }) async {
    bool valid() =>
        (evidence?.isCurrent() ??
            _replacementOperation?.isCurrent() ??
            !_disposed) &&
        (_replacementOperation?.isCurrent() ?? true);
    if (!valid()) return;
    AppLogger.instance.event(
      LogEvents.syncRemoteWipeBlocked,
      fields: {'source': LogValue.token('another_device')},
    );

    await prepareForAuthDeparture(lease);
    if (!valid()) return;
    final wasAuthenticated = currentUser != null;
    final cleanup = _beginSyncCleanup(
      evidence == null ? _replacementSession() : evidence.session,
      valid,
    );
    try {
      evidence?.expectSignedOut();
      await _signOutDepartingSession(SignOutScope.local);
      if (!valid()) return;
      if (wasAuthenticated && currentUser == null) {
        onWipedAccountSignOut?.call(_supabase.auth);
      }
      Future<bool> activate() =>
          _activateLocalDataIdentity(null, isCurrent: valid);
      if (!await cleanup.activate(activate)) {
        if (!valid()) return;
        throw StateError('Local account partition switch failed');
      }
      if (!valid()) return;
      await _eraseSyncSlots(
        cleanup,
        () => _clearLocalSyncData(isCurrent: valid),
      );
      if (!valid()) return;

      _updateState(SyncAuthState.unauthenticated);
      AppLogger.instance.event(
        LogEvents.syncCloudAccountOk,
        fields: {'stage': LogValue.token('wiped_account_logout')},
      );
    } finally {
      cleanup.close();
    }
  }

  /// Get statistics about cloud data (for showing to user)
  Future<CloudDataStats> getCloudDataStats() async {
    final userId = currentUser?.id;
    if (userId == null) {
      return CloudDataStats(conversationCount: 0, messageCount: 0);
    }
    _ownershipGuard.requireOwnedAuthenticatedPartition();

    try {
      final convCount = await SyncRemotePager.count(
        buildQuery: () => _supabase
            .from('sync_conversations')
            .select('sync_id,updated_at')
            .eq('user_id', userId)
            .eq('is_deleted', false),
      );
      final msgCount = await SyncRemotePager.count(
        buildQuery: () => _supabase
            .from('sync_messages')
            .select('sync_id,updated_at')
            .eq('user_id', userId)
            .eq('is_deleted', false),
      );

      return CloudDataStats(
        conversationCount: convCount,
        messageCount: msgCount,
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncCloudAccountDegraded,
        fields: {'stage': LogValue.token('stats')},
        error: e,
      );
      rethrow;
    }
  }
}
