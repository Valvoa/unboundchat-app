// SPDX-License-Identifier: MIT
part of 'sync_auth_service.dart';

/// An exact, device-local recovery form authority. No SDK credential or code is
/// exposed to presentation, and auth refresh or A-to-B-to-A permanently retires it.
final class SyncPasswordRecoveryAuthority {
  SyncPasswordRecoveryAuthority._(this._owner, this._callbacks, this._intent)
    : _session = _owner._supabase.auth.currentSession {
    _subscription = _owner._supabase.auth.onAuthStateChange.listen(
      (state) {
        if (state.event == AuthChangeEvent.tokenRefreshed ||
            state.event == AuthChangeEvent.signedOut ||
            !_AuthReplacementOperation._same(state.session, _session)) {
          _invalidate();
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.syncAuthObservationTimedOut
              : LogEvents.syncAuthObservationDegraded,
          fields: asyncFailureFields(
            error,
            source: 'sync_owned_auth_callbacks',
            operation: '',
            category: 'sync',
          ),
        );
        return _invalidate();
      },
    );
  }

  final SyncAuthService _owner;
  final OwnedAuthCallbacks _callbacks;
  final OwnedAuthIntent _intent;
  final Session? _session;
  late final StreamSubscription<AuthState> _subscription;
  bool _invalidated = false;
  bool _closed = false;
  Future<void>? _closing;

  bool get isCurrent =>
      !_closed &&
      !_invalidated &&
      !_owner._disposed &&
      _session != null &&
      identical(_callbacks.recoveryAuthority, _intent) &&
      _AuthReplacementOperation._same(
        _owner._supabase.auth.currentSession,
        _session,
      );

  void _invalidate() {
    if (_invalidated) return;
    _invalidated = true;
    unawaited(
      _callbacks.invalidateRecoveryAuthority().catchError((Object error) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.syncAuthObservationTimedOut
              : LogEvents.syncAuthObservationDegraded,
          fields: asyncFailureFields(
            error,
            source: 'sync_owned_auth_callbacks',
            operation: 'invalidate',
            category: 'sync',
          ),
        );

        _owner._reportOwnedCallbackFailure(
          'recovery_authority_retirement',
          error,
        );
      }),
    );
  }

  Future<void> get closeFuture => close();

  Future<void> close() {
    _closed = true;
    return _closing ??= _subscription.cancel();
  }
}

extension OwnedSyncAuthCallbacks on SyncAuthService {
  static final _recoveryPasswordUpdateIds = Expando<int>();

  Future<T> _joinOwnedCallbackRemote<T>(Future<T> effect, Future<T> bounded) {
    final operation = _replacementOperation;
    final observed = effect.then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {
        _reportOwnedCallbackFailure('joined_profile_effect', error);
      },
    );
    operation?._ownedRemoteEffects.add(observed);
    unawaited(
      observed.whenComplete(() {
        operation?._ownedRemoteEffects.remove(observed);
      }),
    );
    // The responsiveness deadline still refuses the outcome, but cannot release
    // the account lease while a physical profile/RPC effect is still running.
    return bounded.whenComplete(() => observed);
  }

  /// Explicit withdrawal of known pending recovery under account serialization.
  Future<bool> cancelPendingPasswordRecovery() async {
    final callbacks = _ownedAuthCallbacks;
    if (callbacks == null) return true;
    final result = await _runAccountReplacement(() async {
      try {
        return SyncAuthResult._(
          success: await callbacks.cancelPendingRecovery(),
        );
        // log-hygiene: ignore _reportOwnedCallbackFailure emits sync.authentication.failed with categorical fields.
      } catch (error) {
        _reportOwnedCallbackFailure('recovery_withdrawal', error);
        return SyncAuthResult.failure(
          'Password recovery withdrawal unavailable',
        );
      }
    });
    return result.success;
  }

  OwnedAuthRecoveryDismissal? capturePasswordRecoveryDismissal() =>
      _ownedAuthCallbacks?.captureRecoveryDismissal();

  Future<bool> dismissPasswordRecovery(
    OwnedAuthRecoveryDismissal dismissal,
  ) async {
    final callbacks = _ownedAuthCallbacks;
    if (callbacks == null) return false;
    final result = await _runAccountReplacement(() async {
      try {
        return SyncAuthResult._(
          success: await callbacks.dismissRecovery(dismissal),
        );
        // log-hygiene: ignore _reportOwnedCallbackFailure emits sync.authentication.failed with categorical fields.
      } catch (error) {
        _reportOwnedCallbackFailure('recovery_dismissal', error);
        return SyncAuthResult.failure(
          'Password recovery withdrawal unavailable',
        );
      }
    });
    return result.success;
  }

  SyncPasswordRecoveryAuthority? capturePasswordRecoveryAuthority() {
    final callbacks = _ownedAuthCallbacks;
    final intent = callbacks?.recoveryAuthority;
    if (_disposed ||
        callbacks == null ||
        intent == null ||
        currentUser == null ||
        callbacks.isRecoveryPasswordUpdateInProgress(intent)) {
      return null;
    }
    return SyncPasswordRecoveryAuthority._(this, callbacks, intent);
  }

  Future<SyncAuthResult> updatePasswordForRecovery({
    required SyncPasswordRecoveryAuthority authority,
    required String password,
  }) async {
    const unavailable = 'Password recovery is no longer available';
    final clock = Stopwatch()..start();
    var stage = 'pre_dispatch';
    SyncPasswordUpdateRefusal? refusal;
    SyncAuthResult? result;
    Object? failure;
    int? attemptId;
    try {
      if (!identical(authority._owner, this) ||
          !authority.isCurrent ||
          password.isEmpty) {
        final refused = SyncAuthResult.failure(unavailable);
        // No lease or attempt exists: this is the only row for the refusal.
        _reportRecoveryPasswordUpdate(null, clock, 'preflight', (
          refused,
          null,
          null,
        ));
        return refused;
      }
      return result = await _runAccountReplacement(() async {
        final id = (_recoveryPasswordUpdateIds[this] ?? 0) + 1;
        _recoveryPasswordUpdateIds[this] = id;
        attemptId = id;
        _reportRecoveryPasswordUpdate(id, clock, stage);
        final operation = _replacementOperation;
        if (operation == null || !authority.isCurrent) {
          return SyncAuthResult.failure(unavailable);
        }
        operation.ownsCallback = true;
        operation.callbackFence = () => authority.isCurrent;
        try {
          final storage = _authCallbackStorage;
          if (storage == null) throw const AuthCallbackStorageUnavailable();
          return await authority._callbacks.withRecoveryPasswordUpdate(
            authority._intent,
            isCurrent: operation.isCurrent,
            refusedWithoutEffect: (error) =>
                stage == 'sdk_await' &&
                error is AuthException &&
                const {
                  SyncPasswordUpdateRefusal.weakPassword,
                  SyncPasswordUpdateRefusal.samePassword,
                }.contains(_classifyRecoveryPasswordRefusal(error)),
            update: (claimed) async {
              final auth = _supabase.auth;
              final captured = authority._session!;
              final before = jsonEncode(captured.toJson());
              bool matches(String serialized) =>
                  operation.isCurrent() &&
                  authority._callbacks.hasAdoptionProof(captured.user.id) &&
                  jsonEncode(auth.currentSession?.toJson()) == serialized;
              final user = await updateRecoveryPassword(
                _supabase,
                serializedSession: before,
                password: password,
                beforeDispatch: () {
                  if (!matches(before)) throw const _StaleAuthReplacement();
                  stage = 'sdk_await';
                },
              );
              stage = 'settlement';
              if (user == null || user.id != captured.user.id) {
                throw const _StaleAuthReplacement();
              }
              final after = jsonEncode(captured.copyWith(user: user).toJson());
              if (!matches(before)) throw const _StaleAuthReplacement();
              if (after != before) await auth.setInitialSession(after);
              await storage.commitProvedCallbackSession(
                claimed,
                serializedSession: after,
                isCurrent: () => matches(after),
              );
              _requireReplacementCurrent();
              await authority._callbacks.finish(authority._intent);
              await authority.close();
              return SyncAuthResult.success(user);
            },
          );
        } catch (error) {
          failure = error;
          refusal = stage == 'sdk_await' && error is AuthException
              ? _classifyRecoveryPasswordRefusal(error)
              : null;
          return refusal == null
              ? SyncAuthResult.failure('Password update failed')
              : SyncPasswordUpdateRefused._(refusal!);
        }
      });
    } catch (error) {
      failure ??= error;
      rethrow;
    } finally {
      // Save owns the terminal after its admitted replacement lease has joined.
      if (attemptId case final id?) {
        _reportRecoveryPasswordUpdate(id, clock, stage, (
          result,
          refusal,
          failure,
        ));
      }
    }
  }

  SyncPasswordUpdateRefusal? _classifyRecoveryPasswordRefusal(
    AuthException error,
  ) {
    // GoTrue 2.26.0 maps legacy weak_password in fetch.dart:79–108 to AuthWeakPasswordException in auth_exception.dart:93–100.
    if (error is! AuthApiException && error is! AuthWeakPasswordException) {
      return null;
    }
    for (final refusal in SyncPasswordUpdateRefusal.values) {
      if (error.code == enumToken(refusal.name) &&
          refusal._statuses.contains(error.statusCode)) {
        return refusal;
      }
    }
    return null;
  }

  void _reportRecoveryPasswordUpdate(
    int? attemptId,
    Stopwatch clock,
    String stage, [
    (SyncAuthResult?, SyncPasswordUpdateRefusal?, Object?)? terminal,
  ]) {
    final (result, refusal, error) = terminal ?? (null, null, null);
    final dispatch = stage == 'sdk_await';
    final status = dispatch && error is AuthException
        ? int.tryParse(error.statusCode ?? '')
        : null;
    final event = switch (stage) {
      _ when terminal == null => LogEvents.syncAuthenticationStarted,
      _ when refusal != null => LogEvents.syncAuthenticationBlocked,
      _ when result?.success == true => LogEvents.syncAuthenticationOk,
      'sdk_await'
          when status == 408 || status == 504 || error is TimeoutException =>
        LogEvents.syncAuthenticationTimedOut,
      _ when !dispatch && (error == null || error is _StaleAuthReplacement) =>
        LogEvents.syncAuthenticationCancelled,
      _ => LogEvents.syncAuthenticationFailed,
    };
    final reason = switch (event) {
      LogEvents.syncAuthenticationCancelled => 'recovery_unavailable',
      _ when stage == 'pre_dispatch' => 'callback_storage_unavailable',
      _ => dispatch ? 'outcome_unknown' : 'settlement_failed',
    };
    final code = switch (reason) {
      'outcome_unknown' => AppErrorCode.syncAuthOutcomeUnknown,
      'recovery_unavailable' => AppErrorCode.syncAuthCancelled,
      _ => AppErrorCode.syncAuthCallbackRejected,
    };
    final provider = refusal == null ? null : LogValue.name(refusal);
    AppLogger.instance.event(
      event,
      fields: {
        'flow': LogValue.token('password_update'),
        'stage': LogValue.token(stage),
        if (attemptId != null) 'operationId': LogValue.count(attemptId),
        if (terminal != null) 'elapsedMs': LogValue.elapsed(clock.elapsed),
        if (terminal != null && result?.success != true) ...{
          'reason': provider ?? LogValue.token(reason),
          'errorCode': LogValue.errorCode(result?.errorCode ?? code),
        },
        if (error != null) 'failureType': LogValue.errorType(error),
        if (refusal != null) 'providerCode': LogValue.name(refusal),
        if (status != null) 'statusCode': LogValue.number(status),
      },
    );
  }

  /// App-wide cold handler; warm email work also enters a new root lease only
  /// after preparation's actual POST and previous lease have settled.
  Future<OwnedAuthCallbackDisposition> handleOwnedPasswordRecovery(
    OwnedAuthIntent intent,
    String code,
  ) async {
    final callbacks = _ownedAuthCallbacks;
    if (callbacks == null ||
        _authCallbackStorage == null ||
        intent.kind != AuthCallbackKind.passwordRecovery ||
        !callbacks.isOwned(intent)) {
      return OwnedAuthCallbackDisposition.unavailable;
    }
    var disposition = OwnedAuthCallbackDisposition.unavailable;
    await _runAccountReplacement(() async {
      final departing = currentUser?.id;
      AuthDepartureResumeHandle? resume;
      try {
        resume = await _prepareForReversibleAuthDeparture();
        _requireReplacementCurrent();
        final result = await _exchangeOwnedCallback(
          intent,
          code,
          recovery: true,
        );
        disposition = result.disposition;
        return result.result;
        // log-hygiene: ignore _reportOwnedCallbackFailure emits sync.authentication.failed with categorical fields.
      } catch (error) {
        _reportOwnedCallbackFailure('recovery', error);
        return SyncAuthResult.failure('Password recovery failed');
      } finally {
        await _resumeAuthDepartureIfIdentityRetained(departing, resume);
      }
    });
    return disposition;
  }

  Future<bool> _sendOwnedPasswordResetEmail(String email) async {
    final resetClock = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.syncAuthenticationStarted,
      fields: {
        'flow': LogValue.token('password_reset'),
        'stage': LogValue.token('recovery_transport'),
        'loopback': LogValue.flag(false),
        'operationId': LogValue.count(identityHashCode(resetClock)),
      },
    );
    final callbacks = _ownedAuthCallbacks;
    if (callbacks == null || _authCallbackStorage == null) {
      _reportPasswordResetFailure(
        'callback_owner',
        const AuthCallbackStorageUnavailable(),
        clock: resetClock,
      );
      return false;
    }
    OwnedAuthIntent? prepared;
    var stage = 'cancel_pending';
    final result = await _runAccountReplacement(() async {
      try {
        _requireReplacementCurrent();
        if (!await callbacks.cancelPendingRecovery()) {
          throw const AuthCallbackStorageUnavailable();
        }
        _requireReplacementCurrent();
        stage = 'prepare_intent';
        final intent = await callbacks.prepare(
          AuthCallbackKind.passwordRecovery,
          expectedUserId: _ownershipGuard.identity.userId,
          expiresAt: _authCallbackClock().add(const Duration(minutes: 30)),
          warmHandler: handleOwnedPasswordRecovery,
        );
        prepared = intent;
        // Email links must remain reachable after shutdown. The hosted handoff
        // carries journal-derived state and the persisted verifier survives.
        _requireReplacementCurrent();
        stage = 'send_request';
        await _supabase.auth.resetPasswordForEmail(
          email,
          redirectTo: intent
              .customSchemeRedirect(DeepLinkService.passwordResetCallbackUrl)
              .toString(),
        );
        _requireReplacementCurrent();
        stage = 'arm_intent';
        await callbacks.arm(intent);
        _requireReplacementCurrent();
        // This result carries no account/session to the reset-email caller.
        return SyncAuthResult._(success: true);
        // log-hygiene: ignore _reportPasswordResetFailure emits a categorical structured reset outcome.
      } catch (error, stackTrace) {
        _reportPasswordResetFailure(stage, error, clock: resetClock);
        final intent = prepared;
        if (intent != null) {
          try {
            await callbacks.abandon(intent);
            // log-hygiene: ignore _reportOwnedCallbackFailure emits sync.authentication.failed with categorical fields.
          } catch (cleanupError) {
            _reportOwnedCallbackFailure('reset_cleanup', cleanupError);
          }
        }
        _throwActionablePasswordResetFailure(error, stackTrace);
        return SyncAuthResult.failure('Password reset request failed');
      }
    });
    final intent = prepared;
    if (!result.success || intent == null) return false;
    try {
      // _runAccountReplacement has actually joined and released its lease.
      callbacks.markPreparationSettled(intent);
      AppLogger.instance.event(
        LogEvents.syncAuthenticationOk,
        fields: {
          'flow': LogValue.token('password_reset'),
          'stage': LogValue.token('recovery_transport'),
          'operationId': LogValue.count(identityHashCode(resetClock)),
          'elapsedMs': LogValue.elapsed(resetClock.elapsed),
        },
      );
      return true;
      // log-hygiene: ignore _reportPasswordResetFailure emits a categorical reset outcome.
    } on AuthCallbackStorageUnavailable catch (error) {
      _reportPasswordResetFailure('reset_settlement', error, clock: resetClock);
      return false;
    }
  }

  _PasswordResetFailure _passwordResetFailure(Object error) {
    if (error is TimeoutException ||
        error is BoundedRemoteTimeout ||
        error is AuthException &&
            const {'408', '504'}.contains(error.statusCode) ||
        error is SocketException &&
            error.message.toLowerCase().contains('timed out') ||
        error is ClientException &&
            error.message.toLowerCase().contains('timed out') ||
        error is AuthRetryableFetchException &&
            error.statusCode == null &&
            (error.message.startsWith('TimeoutException') ||
                error.message.toLowerCase().contains('timed out'))) {
      return _PasswordResetFailure.outcomeUnknown;
    }
    if (error is SocketException ||
        error is ClientException ||
        error is SyncReasonException &&
            error.reason == SyncStatusReason.networkErrorWillRetry ||
        error is AuthRetryableFetchException &&
            error.statusCode == null &&
            SyncAuthService.isTransientAuthNetworkError(error)) {
      return _PasswordResetFailure.network;
    }
    if (error is AuthException && error.statusCode == '429') {
      return _PasswordResetFailure.rateLimited;
    }
    return _PasswordResetFailure.failed;
  }

  void _reportPasswordResetFailure(
    String stage,
    Object error, {
    Stopwatch? clock,
  }) {
    final failure = _passwordResetFailure(error);
    final status = error is AuthException
        ? int.tryParse(error.statusCode ?? '')
        : null;
    AppLogger.instance.event(
      switch (failure) {
        _PasswordResetFailure.outcomeUnknown =>
          LogEvents.syncAuthenticationTimedOut,
        _PasswordResetFailure.network || _PasswordResetFailure.rateLimited =>
          LogEvents.syncAuthenticationBlocked,
        _PasswordResetFailure.failed => LogEvents.syncPasswordResetFailed,
      },
      fields: {
        'flow': LogValue.token('password_reset'),
        'stage': LogValue.token(stage),
        'reason': LogValue.name(failure),
        'failureType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          syncAuthenticationFailure(error).errorCode,
        ),
        if (clock != null)
          'operationId': LogValue.count(identityHashCode(clock)),
        if (clock != null) 'elapsedMs': LogValue.elapsed(clock.elapsed),
        if (status != null) 'statusCode': LogValue.number(status),
      },
    );
  }

  void _throwActionablePasswordResetFailure(Object error, StackTrace stack) {
    switch (_passwordResetFailure(error)) {
      case _PasswordResetFailure.network:
        Error.throwWithStackTrace(
          const SyncReasonException(SyncStatusReason.networkErrorWillRetry),
          stack,
        );
      case _PasswordResetFailure.rateLimited:
        Error.throwWithStackTrace(error, stack);
      case _PasswordResetFailure.outcomeUnknown:
        Error.throwWithStackTrace(
          error is TimeoutException || error is BoundedRemoteTimeout
              ? error
              : TimeoutException('Password reset outcome unknown'),
          stack,
        );
      case _PasswordResetFailure.failed:
        return;
    }
  }

  Future<SyncOwnedCallbackExchangeResult> _exchangeOwnedCallback(
    OwnedAuthIntent intent,
    String code, {
    required bool recovery,
  }) async {
    final callbacks = _ownedAuthCallbacks;
    final storage = _authCallbackStorage;
    final operation = _replacementOperation;
    if (callbacks == null ||
        storage == null ||
        operation == null ||
        intent.kind !=
            (recovery
                ? AuthCallbackKind.passwordRecovery
                : AuthCallbackKind.google)) {
      return SyncOwnedCallbackExchangeResult.unavailable();
    }
    Session? candidate;
    AuthCallbackIntent? claimedIntent;
    String? serializedCandidate;
    var tokenDispatchStarted = false;
    var tokenExchangeCompleted = false;
    final exchangeClock = Stopwatch();
    operation.ownsCallback = true;
    operation.callbackFence = () => callbacks.isActive(intent);
    try {
      _requireReplacementCurrent();
      final journal = await storage.readCallbackIntent();
      final rawOrigin = journal?.previousSession;
      final origin = rawOrigin == null
          ? null
          : Session.fromJson(jsonDecode(rawOrigin));
      if (journal == null ||
          !_AuthReplacementOperation._same(origin, operation._initialSession)) {
        throw const AuthCallbackStorageUnavailable();
      }
      _requireReplacementCurrent();
      final claimed = await callbacks.claimOwned(intent);
      claimedIntent = claimed;
      _requireReplacementCurrent();
      operation.beginProviderResponse();
      tokenDispatchStarted = true;
      exchangeClock.start();
      final response = await _supabase.auth.exchangeCodeForSession(code);
      tokenExchangeCompleted = true;
      exchangeClock.stop();
      AppLogger.instance.event(
        LogEvents.syncAuthenticationOk,
        fields: {
          'stage': LogValue.token('code_exchange'),
          'operationId': LogValue.count(identityHashCode(intent)),
          'elapsedMs': LogValue.elapsed(exchangeClock.elapsed),
        },
      );
      final returnedCandidate = response.session;
      candidate = returnedCandidate;
      // Bind the actual returned SDK candidate before testing continuation
      // freshness. Its public auth event is asynchronous and may arrive after
      // this response; bindSession checks exact SDK bytes and live ownership.
      final result = await _completeAuthenticatedSignIn(
        returnedCandidate.user,
        session: returnedCandidate,
        flow: recovery ? 'Password recovery' : 'Desktop Google sign in',
        preservePriorOnRefusal: true,
      );
      _requireReplacementCurrent();
      if (!result.success) {
        final rolledBack = await _rollbackOwnedCallback(
          operation,
          returnedCandidate,
          storage,
          claimed,
          intent,
        );
        return SyncOwnedCallbackExchangeResult(
          result,
          rolledBack
              ? OwnedAuthCallbackDisposition.refused
              : OwnedAuthCallbackDisposition.unavailable,
        );
      }
      final serialized = jsonEncode(returnedCandidate.toJson());
      serializedCandidate = serialized;
      bool candidateIsCurrent() =>
          operation.isCurrent() &&
          callbacks.isActive(intent) &&
          _exactOwnedCallbackSession(
            _supabase.auth.currentSession,
            returnedCandidate,
          ) &&
          callbacks.hasAdoptionProof(returnedCandidate.user.id);
      if (!candidateIsCurrent()) throw const _StaleAuthReplacement();
      if (recovery) {
        await storage.completeRecoveryIntent(
          claimed,
          userId: returnedCandidate.user.id,
          serializedSession: serialized,
          isCurrent: candidateIsCurrent,
        );
        _requireReplacementCurrent();
        return SyncOwnedCallbackExchangeResult(
          result,
          OwnedAuthCallbackDisposition.recoveryReady,
        );
      }
      await storage.commitProvedCallbackSession(
        claimed,
        serializedSession: serialized,
        isCurrent: candidateIsCurrent,
      );
      if (await storage.accessToken() != serialized) {
        throw const AuthCallbackStorageUnavailable();
      }
      _requireReplacementCurrent();
      return SyncOwnedCallbackExchangeResult(
        result,
        OwnedAuthCallbackDisposition.completed,
      );
    } catch (error) {
      final rejection = error is AuthApiException
          ? authCallbackRejectionDiagnosis(error.code)
          : null;
      if (tokenDispatchStarted && !tokenExchangeCompleted) {
        final diagnostic = syncAuthenticationFailure(error);
        AppLogger.instance.event(
          rejection != null
              ? LogEvents.syncAuthenticationBlocked
              : error is TimeoutException || error is BoundedRemoteTimeout
              ? LogEvents.syncAuthenticationTimedOut
              : LogEvents.syncAuthenticationFailed,
          fields: {
            'stage': LogValue.token('code_exchange'),
            'reason': LogValue.token(
              rejection?.reason ??
                  (error is TimeoutException || error is BoundedRemoteTimeout
                      ? 'exchange_outcome_unknown'
                      : 'code_exchange_failed'),
            ),
            'operationId': LogValue.count(identityHashCode(intent)),
            'elapsedMs': LogValue.elapsed(exchangeClock.elapsed),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              rejection?.code ??
                  (error is TimeoutException || error is BoundedRemoteTimeout
                      ? diagnostic.errorCode
                      : AppErrorCode.syncAuthExchangeFailed),
            ),
          },
        );
      }
      bool rejectionStillOwned() =>
          !operation._cancelled &&
          operation.lease.isActive &&
          !operation._foreignCallbackSession &&
          operation._providerCandidate == null &&
          _exactOwnedCallbackSession(
            _supabase.auth.currentSession,
            operation._initialSession,
          ) &&
          callbacks.matchesOriginPartition(intent);
      // A definite rejection is the same proof for Google as for recovery:
      // without it the claim would refuse every later attempt until restart.
      if (tokenDispatchStarted &&
          candidate == null &&
          rejectionStillOwned() &&
          error is AuthApiException &&
          const {'400', '403', '404', '422'}.contains(error.statusCode) &&
          rejection != null) {
        operation.callbackFence = await callbacks.retireRejectedExchange(
          intent,
          isCurrent: rejectionStillOwned,
        );
        return SyncOwnedCallbackExchangeResult(
          SyncAuthResult.failure(
            recovery
                ? 'Password recovery link rejected'
                : 'Google sign in callback refused',
            errorCode: rejection.code,
          ),
          // A definite rejection preserves origin resumption, even if the
          // local deadline passed while awaiting the server. Its precise
          // reason belongs to the diagnostic above.
          OwnedAuthCallbackDisposition.refused,
        );
      }
      _reportOwnedCallbackFailure('owned_exchange', error);
      if (!tokenDispatchStarted) {
        try {
          await callbacks.retireUndispatchedClaim(intent);
          return SyncOwnedCallbackExchangeResult(
            SyncAuthResult.cancelled(),
            OwnedAuthCallbackDisposition.cancelled,
          );
          // log-hygiene: ignore _reportOwnedCallbackFailure emits sync.authentication.failed with categorical fields.
        } catch (cleanupError) {
          _reportOwnedCallbackFailure('undispatched_cleanup', cleanupError);
        }
      }
      // A thrown SDK exchange has no exact returned candidate proof. Its
      // claimed journal remains startup quarantine, even if SDK emitted events.
      final provedCandidate = candidate;
      final claimed = claimedIntent;
      if (provedCandidate != null &&
          claimed != null &&
          await _rollbackOwnedCallback(
            operation,
            provedCandidate,
            storage,
            claimed,
            intent,
            expectedProvedCandidate: serializedCandidate,
          )) {
        return SyncOwnedCallbackExchangeResult(
          SyncAuthResult.cancelled(),
          OwnedAuthCallbackDisposition.cancelled,
        );
      }
      return SyncOwnedCallbackExchangeResult.unavailable();
    }
  }

  Future<bool> _rollbackOwnedCallback(
    _AuthReplacementOperation operation,
    Session candidate,
    SecureSupabaseAuthStorage storage,
    AuthCallbackIntent claimed,
    OwnedAuthIntent intent, {
    String? expectedProvedCandidate,
  }) async {
    bool candidateStillOwned() =>
        operation.lease.isActive &&
        !operation._foreignCallbackSession &&
        (operation._providerCandidate == null ||
            _AuthReplacementOperation._same(
              operation._providerCandidate,
              candidate,
            )) &&
        _exactOwnedCallbackSession(_supabase.auth.currentSession, candidate);
    // Every exit leaves the candidate unadopted. Its server session must not
    // outlive this attempt as an orphaned refresh token and device row.
    if (!candidateStillOwned()) {
      await _revokeUnadoptedCandidate(candidate);
      return false;
    }
    final prior = operation._initialSession;
    operation._ownedRollbackStarted = true;
    var candidateRevoked = false;
    try {
      if (prior == null) {
        await _supabase.auth.signOut(scope: SignOutScope.local);
        // The SDK's local sign-out already revoked the candidate session.
        candidateRevoked = true;
      } else {
        await _supabase.auth.setInitialSession(jsonEncode(prior.toJson()));
      }
      bool priorSdkStillOwned() =>
          operation.lease.isActive &&
          _exactOwnedCallbackSession(_supabase.auth.currentSession, prior);
      if (!priorSdkStillOwned()) return false;
      // Readiness of the original partition is proved before canonical repair.
      // The authority supplied to the actual controller remains root-owned
      // even if that planned cutover reconstructs this service facade again.
      if (!await _activateLocalDataIdentity(
        prior?.user.id,
        isCurrent: priorSdkStillOwned,
      )) {
        return false;
      }
      final callbacks = _ownedAuthCallbacks;
      bool rollbackIsCurrent() =>
          priorSdkStillOwned() &&
          callbacks != null &&
          callbacks.matchesOriginPartition(intent);
      if (!rollbackIsCurrent()) return false;
      await storage.discardCallbackCandidate(
        claimed,
        expectedProvedCandidate: expectedProvedCandidate,
        isCurrent: rollbackIsCurrent,
      );
      if (await storage.accessToken() != claimed.previousSession) return false;
      final proved = rollbackIsCurrent() && !operation._foreignCallbackSession;
      if (proved) operation._ownedRollbackProved = true;
      return proved;
      // log-hygiene: ignore _reportOwnedCallbackFailure emits sync.authentication.failed with categorical fields.
    } catch (error) {
      _reportOwnedCallbackFailure('owned_rollback', error);
      return false;
    } finally {
      if (!candidateRevoked) await _revokeUnadoptedCandidate(candidate);
    }
  }

  /// Revokes the refused candidate unless the SDK still holds its session.
  Future<void> _revokeUnadoptedCandidate(Session candidate) async {
    if (_holdsServerSession(_supabase.auth.currentSession, candidate)) return;
    final clock = Stopwatch()..start();
    final revoked = await boundedOr<bool>(
      Future<bool>.sync(() async {
        await _supabase.auth.admin.signOut(
          candidate.accessToken,
          scope: SignOutScope.local,
        );
        return true;
      }),
      fallback: false,
      within: _timeouts.write,
      onFailure: LogEvents.syncAuthenticationFailed,
      fields: {'stage': LogValue.token('candidate_revocation')},
    );
    if (!revoked) return;
    AppLogger.instance.event(
      LogEvents.syncAuthenticationOk,
      fields: {
        'stage': LogValue.token('candidate_revocation'),
        'elapsedMs': LogValue.elapsed(clock.elapsed),
      },
    );
  }

  bool _holdsServerSession(Session? held, Session candidate) {
    if (held == null || held.user.id != candidate.user.id) return false;
    if (held.accessToken == candidate.accessToken) return true;
    final heldId = _serverSessionId(held);
    final candidateId = _serverSessionId(candidate);
    // Refresh preserves the session ID. Unreadable IDs leave ownership unclear.
    return heldId == null || candidateId == null || heldId == candidateId;
  }

  String? _serverSessionId(Session session) {
    try {
      final claim = decodeJwt(session.accessToken).payload.claims['session_id'];
      return claim is String && claim.isNotEmpty ? claim : null;
    } on AuthInvalidJwtException catch (error) {
      AppLogger.instance.event(
        LogEvents.syncAuthenticationDegraded,
        fields: {'stage': LogValue.token('candidate_session_identity')},
        errorMetadata: (
          type: LogValue.errorType(error),
          code: stableDiagnosticErrorCode(error, 'sync'),
          bucket: sessionStatsErrorBucket(error),
        ),
      );
      return null;
    }
  }

  bool _exactOwnedCallbackSession(Session? current, Session? proved) =>
      jsonEncode(current?.toJson()) == jsonEncode(proved?.toJson());

  void _reportOwnedCallbackFailure(String flow, Object error) {
    final diagnostic = syncAuthenticationFailure(error);
    AppLogger.instance.event(
      diagnostic.authenticationEvent,
      fields: {
        'flow': LogValue.token(flow),
        if (_replacementOperation case final operation?) ...{
          'operationId': LogValue.count(identityHashCode(operation)),
          'elapsedMs': LogValue.elapsed(operation.clock.elapsed),
        },
        ...diagnostic.fields,
        'failureType': LogValue.errorType(error),
      },
    );
  }
}

/// Structured server refusals before a recovery password mutation.
enum SyncPasswordUpdateRefusal {
  weakPassword({'422'}, AppErrorCode.syncAuthWeakPassword),
  samePassword({'422'}),
  reauthenticationNeeded({'400'}),
  reauthenticationNotValid({'400', '422'}),
  insufficientAal({'403'}),
  sessionNotFound({'401', '403'}, AppErrorCode.syncAuthSessionRejected),
  sessionExpired({'401', '403'}, AppErrorCode.syncAuthSessionRejected),
  overRequestRateLimit({'429'}, AppErrorCode.syncAuthRateLimited);

  const SyncPasswordUpdateRefusal(
    this._statuses, [
    this.errorCode = AppErrorCode.syncAuthProviderRejected,
  ]);

  final Set<String> _statuses;
  final String errorCode;
}

/// A recovery Save declined by the provider before changing the password.
final class SyncPasswordUpdateRefused extends SyncAuthResult {
  SyncPasswordUpdateRefused._(this.refusal)
    : super._(
        success: false,
        error: 'Password update failed',
        errorCode: refusal.errorCode,
      );

  final SyncPasswordUpdateRefusal refusal;
}

enum _PasswordResetFailure { network, rateLimited, outcomeUnknown, failed }

/// Shared result of a root-owned Google or password-recovery code exchange.
final class SyncOwnedCallbackExchangeResult {
  const SyncOwnedCallbackExchangeResult(this.result, this.disposition);
  factory SyncOwnedCallbackExchangeResult.unavailable() =>
      SyncOwnedCallbackExchangeResult(
        SyncAuthResult.failure('Authentication callback unavailable'),
        OwnedAuthCallbackDisposition.unavailable,
      );
  final SyncAuthResult result;
  final OwnedAuthCallbackDisposition disposition;
}
