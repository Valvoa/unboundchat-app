// SPDX-License-Identifier: MIT
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unbound_platform/unbound_platform.dart';

import '../../../core/config/interaction_budgets.dart';
import '../../../core/config/supabase_public_key.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../analytics/supabase_config.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../sync_auth_service.dart';
import '../sync_identity_guard.dart';
import '../auth_departure_coordinator.dart';
import 'auth_departure_service.dart';

typedef _DeletionDispatch =
    Future<FunctionResponse> Function(
      bool authenticated,
      Future<FunctionResponse> Function() invoke,
    );

/// Runs durable account deletion through remote completion and local cutover.
final class AccountDeletionService {
  AccountDeletionService({
    required SupabaseClient supabase,
    required GoogleSignInPort googleSignIn,
    required bool? useDesktopGoogleSignIn,
    required SyncIdentityGuard ownershipGuard,
    required AuthDepartureService departure,
    required this.prepareForAuthDeparture,
    required Future<void> Function() ensureGoogleSignInInitialized,
    required void Function(SyncAuthState) updateState,
    required Future<void> Function() clearDeletedAccountSyncData,
    required LocalAccountDeletionCutover? deleteLocalAccountAndActivateGuest,
    required LocalDataAccountErasureIntentPersistence? intents,
    required bool Function(LocalDataIdentity) isCurrent,
    required FunctionsClient? accountDeletionCapabilityClient,
    required AccountDeletionRetryWait waitForAccountDeletionRetry,
    required void Function(LocalDataIdentity, RemoteAccountDeletionPending)?
    onAccountDeletionPending,
  }) : _supabase = supabase,
       _googleSignIn = googleSignIn,
       _useDesktopGoogleSignIn = useDesktopGoogleSignIn,
       _ownershipGuard = ownershipGuard,
       _departure = departure,
       _ensureGoogleSignInInitialized = ensureGoogleSignInInitialized,
       _updateState = updateState,
       _clearDeletedAccountSyncData = clearDeletedAccountSyncData,
       _deleteLocalAccountAndActivateGuest = deleteLocalAccountAndActivateGuest,
       _intents = intents,
       _isCurrent = isCurrent,
       _accountDeletionCapabilityClient = accountDeletionCapabilityClient,
       _waitForAccountDeletionRetry = waitForAccountDeletionRetry,
       _onAccountDeletionPending = onAccountDeletionPending;

  final SupabaseClient _supabase;
  final GoogleSignInPort _googleSignIn;
  final bool? _useDesktopGoogleSignIn;
  final SyncIdentityGuard _ownershipGuard;
  final AuthDepartureService _departure;
  final Future<void> Function() _ensureGoogleSignInInitialized;
  final void Function(SyncAuthState) _updateState;
  final Future<void> Function() _clearDeletedAccountSyncData;
  final LocalAccountDeletionCutover? _deleteLocalAccountAndActivateGuest;
  final LocalDataAccountErasureIntentPersistence? _intents;
  final bool Function(LocalDataIdentity) _isCurrent;
  final FunctionsClient? _accountDeletionCapabilityClient;
  final AccountDeletionRetryWait _waitForAccountDeletionRetry;
  final void Function(LocalDataIdentity, RemoteAccountDeletionPending)?
  _onAccountDeletionPending;
  final Future<void> Function(AuthDepartureLease?) prepareForAuthDeparture;

  _LiveDeletion? _cutover;
  Future<SyncAuthResult>? _accountDeletionInFlight;

  User? get currentUser => _supabase.auth.currentUser;
  static bool get isDesktopPlatform => SyncAuthService.isDesktopPlatform;
  Future<AuthDepartureLease?> _beginAuthDeparture() =>
      _departure.beginAuthDeparture();
  void _finishAuthDeparture(AuthDepartureLease? transition) =>
      _departure.finishAuthDeparture(transition);
  Future<void> _signOutWithinTransition(SignOutScope scope) =>
      _departure.signOutWithinTransition(scope);

  /// Local deletion intent remains authoritative while the server retires Auth.
  bool get isAccountDeletionPending =>
      currentUser != null &&
      _cutover?.pendingIntent?.identity.userId == currentUser?.id;

  static Future<void> resumeRemoteAccountDeletionForIntent(
    SupabaseClient client,
    LocalDataAccountErasureIntent intent, {
    bool retryHermesCleanup = false,
  }) => _resumeRemoteAccountDeletionForIntent(
    client,
    intent,
    retryHermesCleanup: retryHermesCleanup,
  );

  static Future<void> _resumeRemoteAccountDeletionForIntent(
    SupabaseClient client,
    LocalDataAccountErasureIntent intent, {
    required bool retryHermesCleanup,
    _DeletionDispatch? dispatch,
  }) async {
    final anonymousFunctions =
        FunctionsClient('${SupabaseConfig.supabaseUrl}/functions/v1', {
          ...SupabasePublicKey(
            SupabaseConfig.supabaseAnonKey,
          ).headers(legacyApikey: true),
        });
    try {
      await _deleteRemoteAccountForIntent(
        client,
        intent,
        capabilityClient: anonymousFunctions,
        dispatch: dispatch,
        retryHermesCleanup: retryHermesCleanup,
      );
    } finally {
      await anonymousFunctions.dispose();
    }
  }

  static Future<void> deleteRemoteAccountForIntent(
    SupabaseClient client,
    LocalDataAccountErasureIntent intent, {
    FunctionsClient? capabilityClient,
    bool retryHermesCleanup = false,
  }) => _deleteRemoteAccountForIntent(
    client,
    intent,
    capabilityClient: capabilityClient,
    retryHermesCleanup: retryHermesCleanup,
  );

  static Future<void> _deleteRemoteAccountForIntent(
    SupabaseClient client,
    LocalDataAccountErasureIntent intent, {
    FunctionsClient? capabilityClient,
    required bool retryHermesCleanup,
    _DeletionDispatch? dispatch,
  }) async {
    // The partition cutover (including its startup owner) reports the
    // classified failure. Keep transport details out of UI and exported logs.
    try {
      await _sendRemoteAccountDeletion(
        client,
        intent,
        capabilityClient: capabilityClient,
        dispatch: dispatch,
        retryHermesCleanup: retryHermesCleanup,
      );
    } on FunctionException catch (error) {
      final details = error.details;
      final code =
          error.status == 409 &&
              details is Map &&
              details['error'] == 'operation_binding_mismatch'
          ? AppErrorCode.remoteAccountDeletionBindingMismatch
          : error.status == 401 || error.status == 403
          ? AppErrorCode.remoteAccountDeletionAuthorizationRequired
          : AppErrorCode.accountDeletionFailed;
      throw AccountDeletionException(code);
    }
  }

  static Future<void> _sendRemoteAccountDeletion(
    SupabaseClient client,
    LocalDataAccountErasureIntent intent, {
    FunctionsClient? capabilityClient,
    required bool retryHermesCleanup,
    required _DeletionDispatch? dispatch,
  }) async {
    final body = {
      'user_id': intent.identity.userId,
      'deletion_capability': intent.capability,
      if (retryHermesCleanup) 'retry_hermes_cleanup': true,
    };
    Future<FunctionResponse> send({required bool authenticated}) {
      Future<FunctionResponse> invoke() => _invokeDeleteUser(
        authenticated ? client.functions : capabilityClient!,
        body,
      );
      return dispatch == null ? invoke() : dispatch(authenticated, invoke);
    }

    late final FunctionResponse response;
    if (capabilityClient == null) {
      response = await send(authenticated: true);
    } else {
      try {
        response = await send(authenticated: false);
      } on FunctionException catch (error) {
        final details = error.details;
        final requiresVerifiedStart =
            error.status == 401 &&
            details is Map &&
            details['error'] == 'valid_jwt_required';
        if (!requiresVerifiedStart ||
            (dispatch == null &&
                client.auth.currentUser?.id != intent.identity.userId)) {
          rethrow;
        }
        response = await send(authenticated: true);
      }
    }
    final data = response.data;
    if (response.status == 202 &&
        data is Map<String, dynamic> &&
        data['pending'] == true) {
      final rawRetrySeconds = data['retry_after_seconds'];
      final retrySeconds =
          rawRetrySeconds is int &&
              rawRetrySeconds >= 1 &&
              rawRetrySeconds <= const Duration(days: 1).inSeconds
          ? rawRetrySeconds
          : RemoteAccountDeletionPending.defaultRetryDelay.inSeconds;
      final retryable = data['retryable'] != false;
      final pausedReason = retryable
          ? null
          : _remoteAccountDeletionPausedReason(data['reason']);
      if (!retryable && pausedReason == null) {
        throw const AccountDeletionException(
          AppErrorCode.remoteAccountDeletionResponseInvalid,
        );
      }
      throw RemoteAccountDeletionPending(
        retryDelay: Duration(seconds: retrySeconds),
        retryable: retryable,
        pausedReason: pausedReason,
      );
    }
    if (response.status < 200 ||
        response.status >= 300 ||
        data is! Map<String, dynamic> ||
        data['success'] != true ||
        data['status'] != 'completed') {
      throw const AccountDeletionException(
        AppErrorCode.remoteAccountDeletionResponseInvalid,
      );
    }
  }

  static Future<FunctionResponse> _invokeDeleteUser(
    FunctionsClient functions,
    Object body,
  ) async {
    try {
      return await functions.invoke(
        'delete-user',
        method: HttpMethod.post,
        body: body,
      );
    } on FunctionException catch (error) {
      final details = error.details;
      if (error.status == 503 &&
          details is Map &&
          details['retryable'] == true) {
        final rawRetrySeconds = details['retry_after_seconds'];
        final retrySeconds =
            rawRetrySeconds is int &&
                rawRetrySeconds >= 1 &&
                rawRetrySeconds <= const Duration(days: 1).inSeconds
            ? rawRetrySeconds
            : RemoteAccountDeletionPending.defaultRetryDelay.inSeconds;
        throw RemoteAccountDeletionPending(
          retryDelay: Duration(seconds: retrySeconds),
        );
      }
      rethrow;
    }
  }

  /// Permanently delete the current user's account.
  ///
  /// Starts or resumes the durable `delete-user` saga, then runs complete
  /// outgoing local erasure inside the serialized partition cutover only after
  /// the server confirms terminal completion. Guest is not activated until
  /// both remote deletion and the outgoing local erasure have succeeded.
  Future<SyncAuthResult> deleteAccount() {
    final existing = _accountDeletionInFlight;
    if (existing != null) return existing;

    late final Future<SyncAuthResult> tracked;
    tracked = _deleteAccount().whenComplete(() {
      if (identical(_accountDeletionInFlight, tracked)) {
        _accountDeletionInFlight = null;
      }
    });
    _accountDeletionInFlight = tracked;
    return tracked;
  }

  Future<SyncAuthResult> _deleteAccount() async {
    final priorUser = currentUser;
    final transition = await _beginAuthDeparture();
    try {
      if (priorUser == null ||
          currentUser?.id != priorUser.id ||
          !_isCurrent(LocalDataIdentity.authenticated(priorUser.id))) {
        return SyncAuthResult.failure(
          'No authenticated user to delete',
          errorCode: AppErrorCode.remoteAccountDeletionAuthorizationRequired,
        );
      }
      try {
        await prepareForAuthDeparture(transition);
        _updateState(SyncAuthState.loading);
        final intents = _intents;
        final localCutover = _deleteLocalAccountAndActivateGuest;
        if (intents == null || localCutover == null) {
          throw const AccountDeletionException(
            AppErrorCode.localAccountDeletionPersistenceUnavailable,
          );
        }
        final pending = _cutover;
        final remembered = pending?.pendingIntent;
        final previous = remembered?.identity.userId == priorUser.id
            ? pending
            : null;
        final intent = previous?.pendingIntent;
        if (intent == null) {
          _ownershipGuard.requireOwnedAuthenticatedPartition();
        }
        final cutover = _LiveDeletion(
          intent?.identity ?? _ownershipGuard.identity,
          intent: intent,
          confirmedIntent: previous?.confirmedIntent,
          retryHermesCleanup: previous?.retryHermesCleanup ?? false,
        );
        _cutover = cutover;

        bool isCurrent() {
          if (!identical(_cutover, cutover)) return false;
          final userId = currentUser?.id;
          // Guest activation can rebuild the auth provider after finalization.
          return (cutover.finalized || _isCurrent(cutover.identity)) &&
              (userId == null || userId == cutover.identity.userId);
        }

        void requireCurrent(bool authenticated) {
          const refusal = AccountDeletionException(
            AppErrorCode.remoteAccountDeletionAuthorizationRequired,
          );
          if (!isCurrent()) {
            cutover.retiredBy = refusal;
            cutover.retryHermesCleanup = false;
            throw refusal;
          }
          if (authenticated && currentUser?.id != cutover.identity.userId) {
            throw refusal;
          }
        }

        requireCurrent(false);
        if (!await localCutover(
          expectedIdentity: cutover.identity,
          isCurrent: isCurrent,
          canRetry: () => cutover.canRetry,
          deleteRemoteAccount: () =>
              _deleteLiveRemoteAccount(cutover, intents, requireCurrent),
          confirmedRemoteIntent: () => cutover.confirmedIntent,
          clearAuthStorage: _clearDeletedAccountSyncData,
          finalizeDeletion: () =>
              _finalizeLiveDeletion(cutover, intents, requireCurrent),
        )) {
          throw const AccountDeletionException(
            AppErrorCode.localAccountDeletionCutoverFailed,
          );
        }

        return SyncAuthResult.success(priorUser, isNewUser: false);
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.syncAccountDeleteFailed,
          fields: {
            'errorCode': LogValue.errorCode(accountDeletionErrorCode(error)),
          },
          error: error,
        );
        _updateState(SyncAuthState.error);
        return SyncAuthResult.failure(
          'Account deletion failed; local cleanup will resume safely',
          errorCode: accountDeletionErrorCode(error),
        );
      }
    } finally {
      _finishAuthDeparture(transition);
    }
  }

  Future<void> _deleteLiveRemoteAccount(
    _LiveDeletion cutover,
    LocalDataAccountErasureIntentPersistence intents,
    void Function(bool authenticated) requireCurrent,
  ) async {
    requireCurrent(false);
    final retired = cutover.retiredBy;
    if (retired != null) throw retired;
    if (cutover.confirmedIntent != null) return;
    if (cutover.intent == null) {
      requireCurrent(true);
      if (cutover.intentSelection == _IntentSelection.started) {
        throw const AccountDeletionException(
          AppErrorCode.localAccountDeletionPersistenceUnavailable,
        );
      }
      // A failed write or verification may leave a durable capability.
      final requireAbsent =
          cutover.intentSelection == _IntentSelection.retryAfterReadFailure;
      cutover.intentSelection = _IntentSelection.started;
      final LocalDataAccountErasureIntent intent;
      try {
        intent = await intents.create(
          cutover.identity,
          requireAbsent: requireAbsent,
          requireCurrent: () => requireCurrent(true),
        );
      } on AccountErasureIntentPreWriteReadFailed {
        cutover.intentSelection = _IntentSelection.retryAfterReadFailure;
        rethrow;
      }
      if (intent.identity != cutover.identity) {
        throw const AccountDeletionException(
          AppErrorCode.localAccountDeletionCutoverFailed,
        );
      }
      cutover.intent = intent;
    }
    final intent = cutover.intent!;

    while (true) {
      // Keep the restart request armed until the server reports new progress.
      // An uncertain send can be retried explicitly with the same intent.
      final retryHermesCleanup = cutover.retryHermesCleanup;
      Future<FunctionResponse> dispatch(
        bool authenticated,
        Future<FunctionResponse> Function() invoke,
      ) async {
        final state = await readAccountDeletionIntentState(
          intents,
          intent,
          readBudget: InteractionBudgets.storage,
        );
        requireCurrent(false);
        if (state != null) {
          const step = 'pre_send';
          logAccountDeletionIntentRecheck(step, state.logToken);
          final refusal = AccountDeletionIntentChanged(
            step: step,
            state: state,
          );
          if (!state.isUnavailable) {
            cutover.retiredBy = refusal;
            cutover.retryHermesCleanup = false;
          }
          throw refusal;
        }
        requireCurrent(authenticated);
        return invoke();
      }

      AppLogger.instance.event(
        LogEvents.syncAccountDeleteStarted,
        fields: {'stage': LogValue.token('remote_delete')},
      );
      try {
        final capabilityClient = _accountDeletionCapabilityClient;
        if (capabilityClient == null) {
          await _resumeRemoteAccountDeletionForIntent(
            _supabase,
            intent,
            retryHermesCleanup: retryHermesCleanup,
            dispatch: dispatch,
          );
        } else {
          await _deleteRemoteAccountForIntent(
            _supabase,
            intent,
            capabilityClient: capabilityClient,
            retryHermesCleanup: retryHermesCleanup,
            dispatch: dispatch,
          );
        }
        cutover.confirmedIntent = intent;
        cutover.retryHermesCleanup = false;
        break;
      } on RemoteAccountDeletionPending catch (pending) {
        requireCurrent(false);
        cutover.retryHermesCleanup =
            pending.pausedReason ==
            RemoteAccountDeletionPausedReason.automaticRetriesExhausted;
        AppLogger.instance.event(
          LogEvents.syncAccountDeleteProgress,
          fields: {
            'stage': LogValue.token('remote_delete_pending'),
            'retryDelay': LogValue.elapsed(pending.retryDelay),
          },
          error: pending,
        );
        _onAccountDeletionPending?.call(cutover.identity, pending);
        if (!pending.retryable) rethrow;
        await _waitForAccountDeletionRetry(pending.retryDelay);
      }
    }
    AppLogger.instance.event(
      LogEvents.syncAccountDeleteOk,
      fields: {'stage': LogValue.token('remote_delete')},
    );
  }

  Future<void> _finalizeLiveDeletion(
    _LiveDeletion cutover,
    LocalDataAccountErasureIntentPersistence intents,
    void Function(bool authenticated) requireCurrent,
  ) async {
    if (cutover.finalized) return;
    requireCurrent(false);
    final intent = cutover.confirmedIntent;
    if (intent == null) {
      throw const AccountDeletionException(
        AppErrorCode.localAccountDeletionCutoverFailed,
      );
    }
    try {
      if (!(_useDesktopGoogleSignIn ?? isDesktopPlatform) &&
          _googleSignIn.supported) {
        await _ensureGoogleSignInInitialized();
        await recheckAccountDeletionIntent(
          intents,
          intent,
          'google_disconnect',
          readBudget: InteractionBudgets.storage,
        );
        requireCurrent(false);
        await _googleSignIn.disconnect();
      }
    } on AccountDeletionIntentChanged {
      rethrow;
    } on AccountDeletionException {
      rethrow;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.syncAccountDeleteTrace,
        fields: {
          'provider': LogValue.token('google'),
          'stage': LogValue.token('disconnect'),
        },
        error: error,
      );
    }
    await recheckAccountDeletionIntent(
      intents,
      intent,
      'sign_out',
      readBudget: InteractionBudgets.storage,
    );
    requireCurrent(false);
    await _signOutWithinTransition(SignOutScope.local);
    await recheckAccountDeletionIntent(
      intents,
      intent,
      'intent_clear',
      readBudget: InteractionBudgets.storage,
    );
    requireCurrent(false);
    await intents.clear(intent);
    requireCurrent(false);
    cutover.finalized = true;
    _updateState(SyncAuthState.unauthenticated);
  }
}

enum _IntentSelection { initial, retryAfterReadFailure, started }

final class _LiveDeletion {
  _LiveDeletion(
    this.identity, {
    this.intent,
    this.confirmedIntent,
    required this.retryHermesCleanup,
  });

  final LocalDataIdentity identity;
  LocalDataAccountErasureIntent? intent;
  LocalDataAccountErasureIntent? confirmedIntent;
  Exception? retiredBy;
  bool retryHermesCleanup;
  bool finalized = false;
  _IntentSelection intentSelection = _IntentSelection.initial;

  bool get canRetry =>
      retiredBy == null &&
      (intentSelection != _IntentSelection.started || intent != null);

  LocalDataAccountErasureIntent? get pendingIntent =>
      finalized || retiredBy != null ? null : intent;
}

RemoteAccountDeletionPausedReason? _remoteAccountDeletionPausedReason(
  Object? value,
) {
  return switch (value) {
    'inventory_unqualified' =>
      RemoteAccountDeletionPausedReason.inventoryUnqualified,
    'automatic_retries_exhausted' =>
      RemoteAccountDeletionPausedReason.automaticRetriesExhausted,
    _ => null,
  };
}
