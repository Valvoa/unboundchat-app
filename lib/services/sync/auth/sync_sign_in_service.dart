// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:math' show Random;

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/services.dart' show ClipboardData;
import 'package:unbound_platform/unbound_platform.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/config/backend_build_profile.dart';
import '../../../core/errors/exceptions.dart';
import '../../deep_link/deep_link_service.dart';
import '../../deep_link/owned_auth_callbacks.dart';
import '../../storage/secure_supabase_auth_storage.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_event.dart' show LogOutcome;
import '../../logging/log_fields.dart';
import '../../logging/failure_diagnostics.dart';
import '../auth_departure_coordinator.dart';
import '../sync_auth_service.dart'
    show
        SyncAuthService,
        SyncAuthResult,
        SyncAuthState,
        SyncOwnedCallbackExchangeResult;
import '../sync_auth_browser.dart';
import '../sync_auth_failure.dart';
import '../sync_identity_guard.dart';
import '../sync_loopback_auth_callback.dart';
import 'sync_sign_in_operation.dart';
import 'sync_owned_auth_diagnostics.dart';

part 'sync_auth_browser_fallback.dart';

enum SyncSignInProfileStatus {
  newUser,
  existingUser,
  ownedResetPending,
  accountWiped,
  unavailable,
}

/// Account-entry orchestration. Replacement authority stays with the facade.
final class SyncSignInService {
  SyncSignInService({
    required SupabaseClient supabase,
    required GoogleSignInPort googleSignIn,
    required AppleSignInPort appleSignIn,
    required bool? useDesktopGoogleSignIn,
    required bool Function() useLoopbackAuth,
    required OwnedAuthCallbacks? ownedAuthCallbacks,
    required SecureSupabaseAuthStorage? authCallbackStorage,
    required Duration desktopOAuthTimeout,
    required DateTime Function() authCallbackClock,
    required SyncIdentityGuard ownershipGuard,
    required SyncSignInOperation? Function() readReplacementOperation,
    required SyncAuthState Function() readCurrentState,
    required Future<SyncAuthResult> Function(Future<SyncAuthResult> Function())
    runAccountReplacement,
    required Future<AuthDepartureResumeHandle?> Function()
    prepareForReversibleAuthDeparture,
    required void Function() requireReplacementCurrent,
    required void Function(SyncAuthState) updateState,
    required String Function(String) emailForLog,
    required Future<void> Function(String?, AuthDepartureResumeHandle?)
    resumeAuthDepartureIfIdentityRetained,
    required Future<void> Function() ensureGoogleSignInInitialized,
    required FailureDiagnostic Function(
      Object, {
      required String flow,
      required Duration elapsed,
      String? stage,
    })
    reportAuthenticationFailure,
    required Future<SyncOwnedCallbackExchangeResult> Function(
      OwnedAuthIntent,
      String, {
      required bool recovery,
    })
    exchangeOwnedCallback,
    required this.bootstrapCiphertextSession,
    required Future<T> Function<T>(
      Future<T> Function(), {
      required String operationName,
      Duration? within,
    })
    boundedAuthRead,
    required Future<SyncSignInProfileStatus> Function(
      Map<String, dynamic>?, {
      Future<bool>? resetPendingFuture,
    })
    classifySyncProfile,
    required Future<bool> Function(String?, {bool Function()? isCurrent})
    activateLocalDataIdentity,
    required Future<({int generation, String nonce, bool blobCleanupPending})?>
    Function()
    readPendingRemoteWipe,
    required Future<bool> Function(
      String,
      ({int generation, String nonce, bool blobCleanupPending}),
    )
    completePendingBlobCleanup,
    required this.prepareForAuthDeparture,
    required Future<void> Function() handleCloudAccountWipedWithinTransition,
    required SyncAuthBrowser browser,
  }) : _supabase = supabase,
       _googleSignIn = googleSignIn,
       _appleSignIn = appleSignIn,
       _useDesktopGoogleSignIn = useDesktopGoogleSignIn,
       _readUseLoopbackAuth = useLoopbackAuth,
       _ownedAuthCallbacks = ownedAuthCallbacks,
       _authCallbackStorage = authCallbackStorage,
       _desktopOAuthTimeout = desktopOAuthTimeout,
       _authCallbackClock = authCallbackClock,
       _ownershipGuard = ownershipGuard,
       _readReplacementOperation = readReplacementOperation,
       _readCurrentState = readCurrentState,
       _runAccountReplacement = runAccountReplacement,
       _prepareForReversibleAuthDeparture = prepareForReversibleAuthDeparture,
       _requireReplacementCurrent = requireReplacementCurrent,
       _updateState = updateState,
       _emailForLog = emailForLog,
       _resumeAuthDepartureIfIdentityRetained =
           resumeAuthDepartureIfIdentityRetained,
       _ensureGoogleSignInInitialized = ensureGoogleSignInInitialized,
       _reportAuthenticationFailure = reportAuthenticationFailure,
       _exchangeOwnedCallback = exchangeOwnedCallback,
       _boundedAuthRead = boundedAuthRead,
       _classifySyncProfile = classifySyncProfile,
       _activateLocalDataIdentity = activateLocalDataIdentity,
       _readPendingRemoteWipe = readPendingRemoteWipe,
       _completePendingBlobCleanup = completePendingBlobCleanup,
       _handleCloudAccountWipedWithinTransition =
           handleCloudAccountWipedWithinTransition,
       _browser = browser;

  final SupabaseClient _supabase;
  final GoogleSignInPort _googleSignIn;
  final AppleSignInPort _appleSignIn;
  final bool? _useDesktopGoogleSignIn;
  final bool Function() _readUseLoopbackAuth;
  bool get _useLoopbackAuth => _readUseLoopbackAuth();
  final OwnedAuthCallbacks? _ownedAuthCallbacks;
  final SecureSupabaseAuthStorage? _authCallbackStorage;
  final Duration _desktopOAuthTimeout;
  final DateTime Function() _authCallbackClock;
  final SyncIdentityGuard _ownershipGuard;
  final SyncSignInOperation? Function() _readReplacementOperation;
  final SyncAuthState Function() _readCurrentState;
  final Future<SyncAuthResult> Function(Future<SyncAuthResult> Function())
  _runAccountReplacement;
  final Future<AuthDepartureResumeHandle?> Function()
  _prepareForReversibleAuthDeparture;
  final void Function() _requireReplacementCurrent;
  final void Function(SyncAuthState) _updateState;
  final String Function(String) _emailForLog;
  final Future<void> Function(String?, AuthDepartureResumeHandle?)
  _resumeAuthDepartureIfIdentityRetained;
  final Future<void> Function() _ensureGoogleSignInInitialized;
  final FailureDiagnostic Function(
    Object, {
    required String flow,
    required Duration elapsed,
    String? stage,
  })
  _reportAuthenticationFailure;
  final Future<SyncOwnedCallbackExchangeResult> Function(
    OwnedAuthIntent,
    String, {
    required bool recovery,
  })
  _exchangeOwnedCallback;
  final Future<bool> Function() bootstrapCiphertextSession;
  final Future<T> Function<T>(
    Future<T> Function(), {
    required String operationName,
    Duration? within,
  })
  _boundedAuthRead;
  final Future<SyncSignInProfileStatus> Function(
    Map<String, dynamic>?, {
    Future<bool>? resetPendingFuture,
  })
  _classifySyncProfile;
  final Future<bool> Function(String?, {bool Function()? isCurrent})
  _activateLocalDataIdentity;
  final Future<({int generation, String nonce, bool blobCleanupPending})?>
  Function()
  _readPendingRemoteWipe;
  final Future<bool> Function(
    String,
    ({int generation, String nonce, bool blobCleanupPending}),
  )
  _completePendingBlobCleanup;
  final Future<void> Function() prepareForAuthDeparture;
  final Future<void> Function() _handleCloudAccountWipedWithinTransition;
  final SyncAuthBrowser _browser;

  User? get currentUser => _supabase.auth.currentUser;
  SyncAuthState get _currentState => _readCurrentState();
  SyncSignInOperation? get _replacementOperation => _readReplacementOperation();

  SyncAuthResult missingCallbackOwner() => _browser.missingCallbackOwner();

  /// Sign in with email and password
  Future<SyncAuthResult> signInWithEmail({
    required String email,
    required String password,
  }) async {
    final stopwatch = Stopwatch()..start();
    var stage = 'departure_prepare';
    return _runAccountReplacement(() async {
      final departingUserId = currentUser?.id;
      AuthDepartureResumeHandle? departureResumeHandle;
      try {
        departureResumeHandle = await _prepareForReversibleAuthDeparture();
        _requireReplacementCurrent();
        _updateState(SyncAuthState.loading);
        AppLogger.instance.event(
          LogEvents.syncAuthenticationStarted,
          fields: {
            'flow': LogValue.token('email_sign_in'),
            'operationId': LogValue.count(
              identityHashCode(_replacementOperation),
            ),
            'hasDomain': LogValue.flag(
              _emailForLog(email) != '[redacted-email]',
            ),
            'stage': LogValue.token('starting'),
          },
        );

        stage = 'credential_exchange';
        _replacementOperation!.beginProviderResponse();
        final response = await _supabase.auth.signInWithPassword(
          email: email,
          password: password,
        );

        AppLogger.instance.event(
          LogEvents.syncAuthenticationTrace,
          fields: {
            'flow': LogValue.token('email_sign_in'),
            'hasUser': LogValue.flag(response.user != null),
            'hasSession': LogValue.flag(response.session != null),
            'stage': LogValue.token('provider_response'),
          },
        );

        if (response.user == null) {
          AppLogger.instance.event(
            LogEvents.syncAuthenticationBlocked,
            fields: {
              'flow': LogValue.token('email_sign_in'),
              'reason': LogValue.token('missing_user'),
              'errorCode': LogValue.errorCode(
                AppErrorCode.syncAuthProviderResponseInvalid,
              ),
            },
          );
          _updateState(SyncAuthState.unauthenticated);
          return SyncAuthResult.failure(
            'Sign in failed - invalid credentials',
            errorCode: AppErrorCode.syncAuthProviderResponseInvalid,
          );
        }

        if (response.session == null) {
          AppLogger.instance.event(
            LogEvents.syncAuthenticationBlocked,
            fields: {
              'flow': LogValue.token('email_sign_in'),
              'reason': LogValue.token('missing_session'),
              'errorCode': LogValue.errorCode(
                AppErrorCode.syncAuthProviderResponseInvalid,
              ),
            },
          );
          _updateState(SyncAuthState.unauthenticated);
          return SyncAuthResult.failure(
            'Sign in failed - no session created',
            errorCode: AppErrorCode.syncAuthProviderResponseInvalid,
          );
        }

        stage = 'profile_adoption';
        return await completeAuthenticatedSignIn(
          response.user!,
          session: response.session!,
          flow: 'Email sign in',
        );
        // log-hygiene: ignore _reportAuthenticationFailure emits the terminal event with code, stage and duration.
      } on AuthException catch (e) {
        final diagnostic = _reportAuthenticationFailure(
          e,
          flow: 'email_sign_in',
          elapsed: stopwatch.elapsed,
          stage: stage,
        );
        _updateState(SyncAuthState.error);
        return SyncAuthResult.failure(
          e.message,
          errorCode: diagnostic.errorCode,
        );
        // log-hygiene: ignore _reportAuthenticationFailure emits the terminal event with code, stage and duration.
      } catch (e) {
        final diagnostic = _reportAuthenticationFailure(
          e,
          flow: 'email_sign_in',
          elapsed: stopwatch.elapsed,
          stage: stage,
        );
        _updateState(SyncAuthState.error);
        return SyncAuthResult.failure(
          'Sign in failed: $e',
          errorCode: diagnostic.errorCode,
        );
      } finally {
        await _resumeAuthDepartureIfIdentityRetained(
          departingUserId,
          departureResumeHandle,
        );
      }
    });
  }

  /// Native Google is absent on FOSS; existing desktop OAuth remains available.
  bool get isGoogleSignInAvailable =>
      (_useDesktopGoogleSignIn ?? SyncAuthService.isDesktopPlatform) ||
      _googleSignIn.supported;

  /// Sign in with Google
  ///
  /// Uses native Google Sign-In on mobile platforms.
  /// Uses browser-based OAuth on desktop platforms (Windows, macOS, Linux).
  Future<SyncAuthResult> signInWithGoogle() async {
    if (!isGoogleSignInAvailable) {
      return SyncAuthResult.failure('Google authorization is not available');
    }
    return _runAccountReplacement(() async {
      final departingUserId = currentUser?.id;
      AuthDepartureResumeHandle? departureResumeHandle;
      try {
        try {
          departureResumeHandle = await _prepareForReversibleAuthDeparture();
          _requireReplacementCurrent();
        } catch (error) {
          AppLogger.instance.event(
            syncAuthenticationFailure(error).authenticationEvent,
            fields: {
              'flow': LogValue.token('google_departure'),
              ...syncAuthenticationFailure(error).fields,
            },
          );
          _updateState(SyncAuthState.error);
          return SyncAuthResult.failure(
            'Google sign in failed: $error',
            errorCode: syncAuthenticationFailure(error).errorCode,
          );
        }
        if (_useDesktopGoogleSignIn ?? SyncAuthService.isDesktopPlatform) {
          return await _signInWithGoogleDesktop();
        } else {
          return await _signInWithGoogleMobile();
        }
      } finally {
        await _resumeAuthDepartureIfIdentityRetained(
          departingUserId,
          departureResumeHandle,
        );
      }
    });
  }

  /// Desktop Google Sign-In using browser-based OAuth
  Future<SyncAuthResult> _signInWithGoogleDesktop() async {
    if (_ownedAuthCallbacks != null || _authCallbackStorage != null) {
      return _signInWithGoogleOwnedDesktop();
    }
    if (_useLoopbackAuth) return missingCallbackOwner();
    final operation = _replacementOperation!;
    final result = Completer<SyncAuthResult>();
    final stopwatch = Stopwatch()..start();
    StreamSubscription<AuthState>? subscription;
    Timer? timeout;
    Future<void>? callbackWork;

    void refuse(String message, {String? errorCode}) {
      operation.cancel();
      // Once profile/partition work has started it remains owned to actual
      // settlement. Completing the waiter now would release its root lease.
      if (callbackWork == null && !result.isCompleted) {
        result.complete(SyncAuthResult.failure(message, errorCode: errorCode));
      }
    }

    Future<void> completeCallback(Session session) async {
      try {
        final completed = await completeAuthenticatedSignIn(
          session.user,
          session: session,
          flow: 'Desktop Google sign in',
        );
        if (!result.isCompleted) result.complete(completed);
      } on Object catch (error) {
        AppLogger.instance.event(
          syncAuthenticationFailure(error).authenticationEvent,
          fields: {
            'flow': LogValue.token('google_desktop_callback'),
            ...syncAuthenticationFailure(error).fields,
          },
        );
        // The outcome is observed even when browser dispatch itself fails
        // before the caller begins awaiting the callback.
        if (!result.isCompleted) {
          result.complete(
            SyncAuthResult.failure(
              'Google sign in failed',
              errorCode: syncAuthenticationFailure(error).errorCode,
            ),
          );
        }
      }
    }

    try {
      _updateState(SyncAuthState.loading);
      AppLogger.instance.event(
        LogEvents.syncAuthenticationTrace,
        fields: {
          'flow': LogValue.token('google_desktop'),
          'stage': LogValue.token('starting'),
        },
      );
      operation.beginProviderResponse();
      // Subscribe before launching. An OS launch acknowledgement may arrive
      // after the real callback has already adopted its session.
      subscription = _supabase.auth.onAuthStateChange.listen(
        (state) {
          final session = state.session;
          if (state.event != AuthChangeEvent.signedIn ||
              session == null ||
              result.isCompleted ||
              callbackWork != null) {
            return;
          }
          if (!operation.isCurrent()) {
            refuse('Sign-in session was replaced');
            return;
          }
          callbackWork = completeCallback(session);
        },
        onError: (Object error, StackTrace stackTrace) {
          final diagnostic = syncAuthenticationFailure(error);
          AppLogger.instance.event(
            diagnostic.outcome == LogOutcome.timedOut
                ? LogEvents.syncAuthObservationTimedOut
                : LogEvents.syncAuthObservationDegraded,
            fields: {
              ...diagnostic.fields,
              'operation': LogValue.token('sign_in_with_google_desktop'),
              'operationId': LogValue.count(identityHashCode(operation)),
              'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
            },
          );
          // GoTrue retains its session after retryable refresh errors. The
          // callback and its deadline remain authoritative for this sign-in.
          if (diagnostic.outcome != LogOutcome.degraded &&
              diagnostic.outcome != LogOutcome.timedOut) {
            AppLogger.instance.event(
              diagnostic.authenticationEvent,
              fields: {
                ...diagnostic.fields,
                'flow': LogValue.token('google_desktop'),
                'operationId': LogValue.count(identityHashCode(operation)),
                'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
              },
            );
            refuse('Google sign in failed', errorCode: diagnostic.errorCode);
          }
        },
      );
      unawaited(
        operation.cancellation.then((_) {
          refuse('Sign-in session was replaced');
        }),
      );
      timeout = Timer(_desktopOAuthTimeout, () {
        if (result.isCompleted) return;
        AppLogger.instance.event(
          LogEvents.syncAuthenticationTimedOut,
          fields: {
            'flow': LogValue.token('google_desktop'),
            'budget': LogValue.elapsed(_desktopOAuthTimeout),
            'reason': LogValue.token('callback_not_observed'),
            'errorCode': LogValue.errorCode(
              AppErrorCode.syncAuthCallbackTimedOut,
            ),
            'operationId': LogValue.count(identityHashCode(operation)),
            'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          },
        );
        refuse(
          'Sign in timed out. Please try again.',
          errorCode: AppErrorCode.syncAuthCallbackTimedOut,
        );
      });
      final response = await _supabase.auth.getOAuthSignInUrl(
        provider: OAuthProvider.google,
        redirectTo: DeepLinkService.authCallbackUrl,
      );
      _requireReplacementCurrent();
      final launch = await _browser.openAuthBrowser(Uri.parse(response.url));
      if (launch != AuthBrowserOutcome.opened && callbackWork == null) {
        final failure = _browser.browserFailure(launch);
        refuse(failure.error!, errorCode: failure.errorCode);
      }
      AppLogger.instance.event(
        LogEvents.syncAuthenticationStarted,
        fields: {
          'flow': LogValue.token('google_desktop'),
          'stage': LogValue.token('awaiting_callback'),
        },
      );
      return await result.future;
    } catch (error) {
      AppLogger.instance.event(
        syncAuthenticationFailure(error).authenticationEvent,
        fields: {
          'flow': LogValue.token('google_desktop'),
          ...syncAuthenticationFailure(error).fields,
        },
      );
      _updateState(SyncAuthState.error);
      return SyncAuthResult.failure(
        'Google sign in failed',
        errorCode: syncAuthenticationFailure(error).errorCode,
      );
    } finally {
      timeout?.cancel();
      await subscription?.cancel();
      // The completion helper observes and routes every failure to result;
      // this join cannot hide a detached profile or partition continuation.
      await callbackWork;
    }
  }

  /// Mobile Google Sign-In using native plugin (google_sign_in 7.x API)
  Future<SyncAuthResult> _signInWithGoogleMobile() async {
    final stopwatch = Stopwatch()..start();
    final previousState = _currentState;
    var stage = 'sdk_initialization';
    try {
      _updateState(SyncAuthState.loading);
      AppLogger.instance.event(
        LogEvents.syncAuthenticationStarted,
        fields: {
          'flow': LogValue.token('google_mobile'),
          'operationId': LogValue.count(
            identityHashCode(_replacementOperation),
          ),
          'stage': LogValue.token('starting'),
        },
      );

      // SDK setup belongs to the process, but this pre-prompt wait belongs
      // to the cancellable account operation. The shared setup continues.
      _requireReplacementCurrent();
      await _replacementOperation!.awaitPrePromptInitialization(
        _ensureGoogleSignInInitialized(),
      );
      _requireReplacementCurrent();

      // Check if platform supports interactive authentication
      if (!_googleSignIn.supportsAuthenticate()) {
        AppLogger.instance.event(
          LogEvents.syncAuthenticationBlocked,
          fields: {
            'flow': LogValue.token('google_mobile'),
            'reason': LogValue.token('native_unsupported'),
          },
        );
        return await _signInWithGoogleDesktop();
      }

      // Trigger Google Sign-In (7.x uses authenticate() instead of signIn())
      // Note: authenticate() throws on cancellation, handled by catch block
      // Once dispatched, retain the root lease until the singleton prompt
      // settles, even if account authority is cancelled. The SDK exposes no
      // prompt cancellation API; releasing early would permit overlapping UI.
      _requireReplacementCurrent();
      stage = 'native_prompt';
      final googleUser = await _googleSignIn.authenticate();

      AppLogger.instance.event(
        LogEvents.syncAuthenticationTrace,
        fields: {
          'flow': LogValue.token('google_mobile'),
          'stage': LogValue.token('user_authenticated'),
        },
      );

      // Get authentication details (7.x uses authentication property - synchronous getter)
      final idToken = googleUser.idToken;

      AppLogger.instance.event(
        LogEvents.syncAuthenticationTrace,
        fields: {
          'flow': LogValue.token('google_mobile'),
          'hasToken': LogValue.flag(idToken != null),
          'stage': LogValue.token('token_received'),
        },
      );

      if (idToken == null) {
        AppLogger.instance.event(
          LogEvents.syncAuthenticationFailed,
          fields: {
            'flow': LogValue.token('google_mobile'),
            'stage': LogValue.token('token_received'),
            ...FailureDiagnostic(
              reason: 'missing_token',
              errorCode: AppErrorCode.syncGoogleMissingToken,
              cause: StateError('missing_token'),
            ).fields,
            'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          },
        );
        _updateState(SyncAuthState.error);
        return SyncAuthResult.failure(
          'Failed to get Google ID token - please try again',
          errorCode: AppErrorCode.syncGoogleMissingToken,
        );
      }

      AppLogger.instance.event(
        LogEvents.syncAuthenticationTrace,
        fields: {
          'flow': LogValue.token('google_mobile'),
          'stage': LogValue.token('supabase_exchange'),
        },
      );

      // Sign in to Supabase with Google credentials (accessToken is optional)
      _requireReplacementCurrent();
      _replacementOperation!.beginProviderResponse();
      stage = 'supabase_exchange';
      final response = await _supabase.auth.signInWithIdToken(
        provider: OAuthProvider.google,
        idToken: idToken,
      );

      AppLogger.instance.event(
        LogEvents.syncAuthenticationTrace,
        fields: {
          'flow': LogValue.token('google_mobile'),
          'hasUser': LogValue.flag(response.user != null),
          'hasSession': LogValue.flag(response.session != null),
          'stage': LogValue.token('provider_response'),
        },
      );

      if (response.user == null) {
        AppLogger.instance.event(
          LogEvents.syncAuthenticationFailed,
          fields: {
            'flow': LogValue.token('google_mobile'),
            ...FailureDiagnostic(
              reason: 'missing_user',
              errorCode: AppErrorCode.syncAuthProviderResponseInvalid,
              cause: StateError('missing_user'),
            ).fields,
          },
        );
        _updateState(SyncAuthState.unauthenticated);
        return SyncAuthResult.failure(
          'Supabase sign in failed - no user returned',
          errorCode: AppErrorCode.syncAuthProviderResponseInvalid,
        );
      }

      if (response.session == null) {
        AppLogger.instance.event(
          LogEvents.syncAuthenticationFailed,
          fields: {
            'flow': LogValue.token('google_mobile'),
            ...FailureDiagnostic(
              reason: 'missing_session',
              errorCode: AppErrorCode.syncAuthProviderResponseInvalid,
              cause: StateError('missing_session'),
            ).fields,
          },
        );
        _updateState(SyncAuthState.unauthenticated);
        return SyncAuthResult.failure(
          'Supabase sign in failed - no session created',
          errorCode: AppErrorCode.syncAuthProviderResponseInvalid,
        );
      }

      stage = 'profile_adoption';
      return await completeAuthenticatedSignIn(
        response.user!,
        session: response.session!,
        flow: 'Google sign in',
      );
      // log-hygiene: ignore _reportAuthenticationFailure emits the terminal event with code, stage and duration.
    } catch (e) {
      final diagnostic = _reportAuthenticationFailure(
        e,
        flow: 'google_mobile',
        elapsed: stopwatch.elapsed,
        stage: stage,
      );
      _updateState(
        diagnostic.outcome == LogOutcome.cancelled
            ? previousState
            : SyncAuthState.error,
      );
      return SyncAuthResult.failure(
        'Google sign in failed: $e',
        errorCode: diagnostic.errorCode,
      );
    }
  }

  /// Sign in with Apple
  ///
  /// Uses native Sign in with Apple on iOS / macOS. Generates a fresh
  /// random nonce, hashes it with SHA-256 for the Apple credential
  /// request, and passes the raw nonce to Supabase's `signInWithIdToken`
  /// so the OIDC layer can verify the nonce embedded in the ID token.
  Future<SyncAuthResult> signInWithApple() async {
    final clock = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.syncAuthenticationStarted,
      fields: {
        'flow': LogValue.token('apple'),
        'available': LogValue.flag(_appleSignIn.supported),
      },
    );
    if (!_appleSignIn.supported) {
      final error = UnsupportedError('Apple sign-in is unavailable');
      AppLogger.instance.event(
        LogEvents.syncAuthenticationBlocked,
        fields: {
          'flow': LogValue.token('apple'),
          'failureType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.syncAppleUnavailable),
          'elapsedMs': LogValue.elapsed(clock.elapsed),
        },
      );
      return SyncAuthResult.failure(
        'Sign in with Apple is only available on iOS and macOS.',
      );
    }

    var admitted = false;
    final outcome = await _runAccountReplacement(() async {
      admitted = true;
      final departingUserId = currentUser?.id;
      AuthDepartureResumeHandle? departureResumeHandle;
      try {
        departureResumeHandle = await _prepareForReversibleAuthDeparture();
        _requireReplacementCurrent();
        _updateState(SyncAuthState.loading);
        AppLogger.instance.event(
          LogEvents.syncAuthenticationTrace,
          fields: {
            'flow': LogValue.token('apple'),
            'stage': LogValue.token('starting'),
          },
        );

        // Nonce flow: generate a random raw nonce → hash with SHA-256 →
        // pass the hash to Apple → pass the raw nonce to Supabase. Apple
        // embeds the hash in the issued ID token; Supabase recomputes the
        // hash from the raw nonce we send and compares.
        final rawNonce = _generateNonce();
        final hashedNonce = sha256.convert(utf8.encode(rawNonce)).toString();

        _requireReplacementCurrent();
        final identityToken = await _appleSignIn.identityToken(
          nonce: hashedNonce,
        );
        if (identityToken == null) {
          AppLogger.instance.event(
            LogEvents.syncAuthenticationFailed,
            fields: {
              'flow': LogValue.token('apple'),
              'reason': LogValue.token('missing_token'),
              'failureType': LogValue.errorType(StateError('missing_token')),
              'errorCode': LogValue.errorCode(
                AppErrorCode.syncAppleMissingToken,
              ),
              'elapsedMs': LogValue.elapsed(clock.elapsed),
            },
          );
          _updateState(SyncAuthState.error);
          return SyncAuthResult.failure(
            'Apple sign in failed - missing identity token',
          );
        }

        AppLogger.instance.event(
          LogEvents.syncAuthenticationTrace,
          fields: {
            'flow': LogValue.token('apple'),
            'stage': LogValue.token('supabase_exchange'),
          },
        );

        _requireReplacementCurrent();
        _replacementOperation!.beginProviderResponse();
        final response = await _supabase.auth.signInWithIdToken(
          provider: OAuthProvider.apple,
          idToken: identityToken,
          nonce: rawNonce,
        );

        if (response.user == null || response.session == null) {
          AppLogger.instance.event(
            LogEvents.syncAuthenticationFailed,
            fields: {
              'flow': LogValue.token('apple'),
              'reason': LogValue.token('missing_session'),
              'failureType': LogValue.errorType(StateError('missing_session')),
              'errorCode': LogValue.errorCode(
                AppErrorCode.syncAppleMissingSession,
              ),
              'elapsedMs': LogValue.elapsed(clock.elapsed),
            },
          );
          _updateState(SyncAuthState.unauthenticated);
          return SyncAuthResult.failure(
            'Apple sign in failed - Supabase did not return a session',
          );
        }

        final result = await completeAuthenticatedSignIn(
          response.user!,
          session: response.session!,
          flow: 'Apple sign in',
        );
        AppLogger.instance.event(
          result.success
              ? LogEvents.syncAuthenticationOk
              : LogEvents.syncAuthenticationFailed,
          fields: {
            'flow': LogValue.token('apple'),
            'elapsedMs': LogValue.elapsed(clock.elapsed),
            if (!result.success) ...{
              'failureType': LogValue.errorType(StateError('adoption_failed')),
              'reason': LogValue.token('apple_sign_in_failed'),
              'errorCode': LogValue.errorCode(AppErrorCode.syncAppleFailed),
            },
          },
        );
        return result;
      } on AppleAuthException catch (e) {
        // User cancelled, declined, or hit some Apple-side error.
        if (e.code == AppleAuthErrorCode.canceled) {
          AppLogger.instance.event(
            LogEvents.syncAuthenticationCancelled,
            fields: {
              'flow': LogValue.token('apple'),
              'providerCode': LogValue.token(enumToken(e.code.name)),
              'failureType': LogValue.errorType(e),
              'errorCode': LogValue.errorCode(AppErrorCode.syncAppleCancelled),
              'elapsedMs': LogValue.elapsed(clock.elapsed),
            },
          );
          AppLogger.instance.event(
            LogEvents.syncAuthenticationTrace,
            fields: {
              'flow': LogValue.token('apple'),
              'state': LogValue.token('cancelled'),
              'providerCode': LogValue.token(enumToken(e.code.name)),
              'failureType': LogValue.errorType(e),
              'errorCode': LogValue.errorCode(AppErrorCode.syncAppleCancelled),
              'elapsedMs': LogValue.elapsed(clock.elapsed),
            },
            error: e,
          );
          _updateState(SyncAuthState.unauthenticated);
          return SyncAuthResult.cancelled();
        }
        AppLogger.instance.event(
          LogEvents.syncAuthenticationFailed,
          fields: {
            'flow': LogValue.token('apple'),
            'stage': LogValue.token('authorization'),
            'providerCode': LogValue.token(enumToken(e.code.name)),
            'failureType': LogValue.errorType(e),
            'errorCode': LogValue.errorCode(
              AppErrorCode.syncAppleAuthorizationFailed,
            ),
            'reason': LogValue.token('authorization_rejected'),
            'elapsedMs': LogValue.elapsed(clock.elapsed),
          },
          error: e,
        );
        _updateState(SyncAuthState.error);
        return SyncAuthResult.failure('Apple sign in failed: ${e.message}');
      } on TimeoutException catch (e) {
        AppLogger.instance.event(
          LogEvents.syncAuthenticationTimedOut,
          fields: {
            'flow': LogValue.token('apple'),
            'failureType': LogValue.errorType(e),
            'errorCode': LogValue.errorCode(AppErrorCode.syncAppleTimedOut),
            'elapsedMs': LogValue.elapsed(clock.elapsed),
          },
        );
        _updateState(SyncAuthState.error);
        return SyncAuthResult.failure('Apple sign in failed: $e');
      } catch (e, stackTrace) {
        AppLogger.instance.event(
          LogEvents.syncAuthenticationFailed,
          fields: {
            'flow': LogValue.token('apple'),
            'failureType': LogValue.errorType(e),
            'reason': LogValue.token('apple_sign_in_failed'),
            'errorCode': LogValue.errorCode(AppErrorCode.syncAppleFailed),
            'elapsedMs': LogValue.elapsed(clock.elapsed),
          },
          error: e,
          stackTrace: stackTrace,
        );
        _updateState(SyncAuthState.error);
        return SyncAuthResult.failure('Apple sign in failed: $e');
      } finally {
        await _resumeAuthDepartureIfIdentityRetained(
          departingUserId,
          departureResumeHandle,
        );
      }
    });
    if (!admitted) {
      AppLogger.instance.event(
        LogEvents.syncAuthenticationBlocked,
        fields: {
          'flow': LogValue.token('apple'),
          'reason': LogValue.token('account_replacement_unavailable'),
          'failureType': LogValue.errorType(StateError('account_unavailable')),
          'errorCode': LogValue.errorCode(AppErrorCode.syncAppleUnavailable),
          'elapsedMs': LogValue.elapsed(clock.elapsed),
        },
      );
    }
    return outcome;
  }

  /// Generate a cryptographically-strong nonce for Apple Sign-In.
  ///
  /// Uses Random.secure() and the URL-safe alphabet so the resulting
  /// string is safe to embed in an ID token claim.
  String _generateNonce([int length = 32]) {
    const chars =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._';
    final random = Random.secure();
    return List.generate(
      length,
      (_) => chars[random.nextInt(chars.length)],
    ).join();
  }

  Future<SyncAuthResult> completeAuthenticatedSignIn(
    User user, {
    required Session session,
    required String flow,
    bool preservePriorOnRefusal = false,
  }) async {
    final operation = _replacementOperation!;
    operation.bindSession(session);
    _requireReplacementCurrent();
    final profile = await _checkSyncProfileStatus(user.id);
    final profileStatus = profile.status;
    final profileErrorCode =
        profile.errorCode ?? AppErrorCode.syncAuthProfileUnavailable;
    _requireReplacementCurrent();
    if (profileStatus == SyncSignInProfileStatus.unavailable) {
      AppLogger.instance.event(
        LogEvents.syncAuthenticationBlocked,
        fields: {
          ...authenticationFlowFields(flow),
          'operationId': LogValue.count(identityHashCode(operation)),
          'elapsedMs': LogValue.elapsed(operation.clock.elapsed),
          'reason': LogValue.token('profile_unavailable'),
          'errorCode': LogValue.errorCode(profileErrorCode),
        },
      );
      if (preservePriorOnRefusal) {
        return SyncAuthResult.failure(
          '$flow failed: sync profile unavailable',
          errorCode: profileErrorCode,
        );
      }
      var signedOut = false;
      try {
        await prepareForAuthDeparture();
        _requireReplacementCurrent();
        operation.expectSignedOut();
        await _supabase.auth.signOut(scope: SignOutScope.local);
        operation.bindSignedOut(session);
        _requireReplacementCurrent();
        signedOut = await _activateLocalDataIdentity(null);
        if (!signedOut) {
          AppLogger.instance.event(
            LogEvents.syncAuthenticationBlocked,
            fields: {
              ...authenticationFlowFields(flow),
              'operationId': LogValue.count(identityHashCode(operation)),
              'elapsedMs': LogValue.elapsed(operation.clock.elapsed),
              'reason': LogValue.token('partition_blocked'),
            },
          );
        }
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.syncAuthSessionFailed,
          fields: {'trigger': LogValue.token('profile_verification')},
          error: error.runtimeType,
          stackTrace: stackTrace,
          localErrorDetail: true,
        );
      }
      _updateState(
        signedOut ? SyncAuthState.unauthenticated : SyncAuthState.error,
      );
      return SyncAuthResult.failure(
        '$flow failed: sync profile unavailable',
        errorCode: profileErrorCode,
      );
    }

    if (profileStatus == SyncSignInProfileStatus.ownedResetPending) {
      final partitionReady = await _activateLocalDataIdentity(user.id);
      if (!partitionReady) {
        _updateState(SyncAuthState.error);
        return SyncAuthResult.failure(
          '$flow failed: local account data is unavailable',
          errorCode: AppErrorCode.syncAuthPartitionUnavailable,
        );
      }
      _requireReplacementCurrent();
      final pendingReset = await _readPendingRemoteWipe();
      _requireReplacementCurrent();
      if (pendingReset == null ||
          !await _completePendingBlobCleanup(user.id, pendingReset)) {
        _updateState(SyncAuthState.error);
        return SyncAuthResult.failure(
          '$flow failed: pending attachment cleanup must be retried',
          errorCode: AppErrorCode.syncAuthCleanupPending,
        );
      }
      _requireReplacementCurrent();
      _updateState(SyncAuthState.authenticated);
      return SyncAuthResult.success(user, isNewUser: true);
    }

    if (profileStatus == SyncSignInProfileStatus.accountWiped &&
        preservePriorOnRefusal) {
      return SyncAuthResult.failure(
        '$flow failed: account was wiped',
        errorCode: AppErrorCode.syncAuthSessionRejected,
      );
    }
    if (profileStatus == SyncSignInProfileStatus.accountWiped) {
      AppLogger.instance.event(
        LogEvents.syncAuthenticationBlocked,
        fields: {
          ...authenticationFlowFields(flow),
          'operationId': LogValue.count(identityHashCode(operation)),
          'elapsedMs': LogValue.elapsed(operation.clock.elapsed),
          'reason': LogValue.token('profile_wiped'),
          'errorCode': LogValue.errorCode(AppErrorCode.syncAuthSessionRejected),
        },
      );
      try {
        await _handleCloudAccountWipedWithinTransition();
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.syncAuthSessionFailed,
          fields: {'trigger': LogValue.token('profile_wipe')},
          error: error.runtimeType,
          stackTrace: stackTrace,
          localErrorDetail: true,
        );
        _updateState(SyncAuthState.error);
      }
      return SyncAuthResult.failure(
        '$flow failed: account was wiped',
        errorCode: AppErrorCode.syncAuthSessionRejected,
      );
    }

    final partitionReady = await _activateLocalDataIdentity(user.id);
    if (!partitionReady) {
      AppLogger.instance.event(
        LogEvents.syncAuthenticationBlocked,
        fields: {
          ...authenticationFlowFields(flow),
          'operationId': LogValue.count(identityHashCode(operation)),
          'elapsedMs': LogValue.elapsed(operation.clock.elapsed),
          'reason': LogValue.token('partition_switch_failed'),
          'errorCode': LogValue.errorCode(
            AppErrorCode.syncAuthPartitionUnavailable,
          ),
        },
      );
      _updateState(SyncAuthState.error);
      return SyncAuthResult.failure(
        '$flow failed: local account data is unavailable',
        errorCode: AppErrorCode.syncAuthPartitionUnavailable,
      );
    }

    _requireReplacementCurrent();
    final isNewUser = profileStatus == SyncSignInProfileStatus.newUser;
    AppLogger.instance.event(
      LogEvents.syncAuthenticationOk,
      fields: {
        ...authenticationFlowFields(flow),
        'operationId': LogValue.count(identityHashCode(operation)),
        'elapsedMs': LogValue.elapsed(operation.clock.elapsed),
        'isNewUser': LogValue.flag(isNewUser),
      },
    );
    _updateState(SyncAuthState.authenticated);
    return SyncAuthResult.success(user, isNewUser: isNewUser);
  }

  /// Distinguishes a missing profile from an existing encryption identity and
  /// from a lookup failure. An unavailable lookup must never be treated as a
  /// new account because doing so would allow a new salt to replace the
  /// account's existing encryption identity.
  Future<({SyncSignInProfileStatus status, String? errorCode})>
  _checkSyncProfileStatus(String userId) async {
    try {
      if (!await bootstrapCiphertextSession()) {
        return (status: SyncSignInProfileStatus.unavailable, errorCode: null);
      }
      _requireReplacementCurrent();
      AppLogger.instance.event(
        LogEvents.syncAuthenticationTrace,
        fields: {'stage': LogValue.token('profile_check')},
      );
      final resetPendingFuture = _boundedAuthRead(
        () => _supabase.rpc<bool>('is_own_sync_encryption_reset_pending'),
        operationName: 'reset_pending',
      );
      // The profile may make this result unnecessary. Observe errors now so
      // an early failure cannot escape before the profile read finishes.
      resetPendingFuture.ignore();
      final response = await _boundedAuthRead(
        () => _supabase
            .from('user_sync_profiles')
            .select('id, encryption_salt, is_deleted, reset_generation')
            .eq('id', userId)
            .maybeSingle(),
        operationName: 'sync_profile_status',
      );

      return (
        status: await _classifySyncProfile(
          response,
          resetPendingFuture: resetPendingFuture,
        ),
        errorCode: null,
      );
    } catch (error) {
      final diagnostic = syncAuthenticationFailure(error);
      AppLogger.instance.event(
        diagnostic.authenticationEvent,
        fields: {
          ...diagnostic.fields,
          'stage': LogValue.token('profile_verification'),
        },
      );
      return (
        status: SyncSignInProfileStatus.unavailable,
        // Keep the profile fallback for genuinely unclassified failures, but
        // preserve every actionable diagnosis instead of only keyring codes.
        errorCode:
            diagnostic.errorCode == AppErrorCode.syncAuthUnexpectedException
            ? null
            : diagnostic.errorCode,
      );
    }
  }

  Future<SyncAuthResult> _signInWithGoogleOwnedDesktop() async {
    final callbacks = _ownedAuthCallbacks;
    final operation = _replacementOperation;
    if (callbacks == null ||
        _authCallbackStorage == null ||
        operation == null) {
      if (_useLoopbackAuth) return missingCallbackOwner();
      return SyncAuthResult.failure('Google sign in unavailable');
    }
    final originalZone = Zone.current;
    OwnedAuthIntent? prepared;
    SyncAuthResult? exchanged;
    SyncAuthResult? terminalFailure;
    SyncLoopbackAuthCallback? listener;
    final deadline = _OwnedGoogleCallbackDeadline();
    Future<void>? cancellationWork;
    Future<void>? cancellationObserver;
    final cancellationFailed = Completer<OwnedAuthCallbackDisposition>();
    final fallback = _useLoopbackAuth
        ? AuthBrowserFallbackRequest.current
        : null;
    Uri? pendingLink;
    final callbackClock = Stopwatch()..start();
    SyncAuthResult callbackTimeout() {
      deadline.stop();
      if (terminalFailure != null) return terminalFailure!;
      reportOwnedCallbackTimeout(
        identityHashCode(prepared ?? operation),
        callbackClock.elapsed,
      );
      return terminalFailure = _ownedCallbackTimeoutResult();
    }

    void cancel() {
      pendingLink = null;
      operation.cancel();
      final intent = prepared;
      if (intent == null || cancellationWork != null) return;
      // log-hygiene: ignore reportOwnedCallbackFailure reports journal retirement.
      cancellationWork = callbacks.abandon(intent).catchError((Object error) {
        reportOwnedCallbackFailure('google_cancellation', error, operation);
        // The owner fences the intent before retirement, but a storage error
        // can prevent it from publishing a disposition.
        cancellationFailed.complete(OwnedAuthCallbackDisposition.cancelled);
      });
    }

    try {
      if (fallback != null) {
        fallback._cancel = () => originalZone.run(cancel);
        if (fallback._closed) cancel();
      }
      _requireReplacementCurrent();
      _updateState(SyncAuthState.loading);
      operation.ownsCallback = true;
      if (!await callbacks.cancelPendingRecovery()) {
        throw const AuthCallbackStorageUnavailable();
      }
      _requireReplacementCurrent();
      final intent = await callbacks.prepare(
        AuthCallbackKind.google,
        loopback: _useLoopbackAuth,
        expectedUserId: _ownershipGuard.identity.userId,
        expiresAt: _authCallbackClock().add(_desktopOAuthTimeout),
        onSelected: fallback?._selectCallback,
        warmHandler: (intent, code) => originalZone.run(() async {
          pendingLink = null;
          final outcome = await _exchangeOwnedCallback(
            intent,
            code,
            recovery: false,
          );
          exchanged = outcome.result;
          return outcome.disposition;
        }),
      );
      prepared = intent;
      operation.callbackOriginStateFence = () =>
          callbacks.matchesOriginPartition(intent);
      cancellationObserver = operation.cancellation.then((_) {
        if (callbacks.isActive(intent)) cancel();
      });
      _requireReplacementCurrent();
      if (_useLoopbackAuth) {
        listener =
            await SyncLoopbackAuthCallback.bind(
              operationId: identityHashCode(intent),
              callbackScheme: BackendBuildProfile.selected.authScheme,
              lifetime: _desktopOAuthTimeout,
              onFailure: (error) {
                terminalFailure = SyncAuthResult.failure(
                  'Sign in callback unavailable',
                  errorCode: AppErrorCode.syncAuthListenerFailed,
                );
                fallback?._selectCallback(); // Close or Escape cannot hide it.
                cancel();
              },
              onCallback: (uri) async {
                await callbacks.observeLoopback(intent, uri);
              },
              onExpired: () {
                callbackTimeout();
                cancel();
              },
            ).onError<Object>((error, _) {
              // The listener bind boundary reports the original error type.
              throw const AuthCallbackStorageUnavailable();
            });
        _requireReplacementCurrent();
      }
      final response = await _supabase.auth.getOAuthSignInUrl(
        provider: OAuthProvider.google,
        redirectTo:
            listener?.redirect.toString() ??
            intent
                .customSchemeRedirect(DeepLinkService.authCallbackUrl)
                .toString(),
      );
      _requireReplacementCurrent();
      await callbacks.arm(intent);
      _requireReplacementCurrent();
      deadline.start(
        within: _desktopOAuthTimeout,
        operationId: identityHashCode(intent),
        request: fallback,
        hasSelectedCallback: () => callbacks.hasSelectedCallback(intent),
        expireUnselected: () {
          terminalFailure ??= _ownedCallbackTimeoutResult();
          cancel();
        },
      );
      // The URL lives only in service memory for this one armed callback.
      // The UI receives an action handle and never receives the URL.
      pendingLink = Uri.parse(response.url);
      final disposition = await _waitForOwnedBrowser(
        pendingLink!,
        intent,
        callbacks,
        operation,
        fallback,
        cancellationFailed: cancellationFailed.future,
        copyLink: () => pendingLink,
        onLaunchFailure: (launch) {
          terminalFailure ??= _browser.browserFailure(launch);
          cancel();
        },
      );
      if (disposition == OwnedAuthCallbackDisposition.expired) {
        callbackTimeout();
        // Expiry fences synchronously, but its journal retirement is physical
        // storage work. Join that same memoized abandonment before a retry.
        cancel();
      }
      if (fallback?._offered == true) {
        reportAuthBrowserFallbackEnd(
          identityHashCode(intent),
          operation.clock.elapsed,
          disposition,
          terminalFailure?.errorCode == AppErrorCode.syncAuthCallbackTimedOut,
        );
      }
      if (deadline.expiredWhileSelected && exchanged != null) {
        // The owner rolls back a session that arrived after expiry (cancelled);
        // a rejected exchange has no session to roll back.
        reportLateOwnedCallbackResult(
          identityHashCode(intent),
          callbackClock.elapsed,
          disposition == OwnedAuthCallbackDisposition.cancelled
              ? LateOwnedCallbackOutcome.successDiscarded
              : LateOwnedCallbackOutcome.failureIgnored,
        );
      }
      operation.ownedCallbackFailed =
          terminalFailure != null ||
          (disposition == OwnedAuthCallbackDisposition.unavailable &&
              exchanged != null &&
              !exchanged!.success);
      return switch (disposition) {
        OwnedAuthCallbackDisposition.completed =>
          exchanged ?? SyncAuthResult.failure('Google sign in failed'),
        OwnedAuthCallbackDisposition.cancelled =>
          terminalFailure ??
              _browser.browserFailure(AuthBrowserOutcome.cancelled),
        OwnedAuthCallbackDisposition.expired => callbackTimeout(),
        // An exchange with an unknown outcome keeps its claim until restart,
        // so its result must carry the code that asks for one.
        OwnedAuthCallbackDisposition.unavailable
            when exchanged?.success == false && exchanged?.errorCode == null =>
          _ownedCallbackFailure(disposition),
        _ => exchanged ?? _ownedCallbackFailure(disposition),
      };
      // log-hygiene: ignore reportOwnedCallbackFailure emits sync.authentication.failed with categorical fields.
    } catch (error) {
      reportOwnedCallbackFailure(
        'google_desktop',
        error,
        _replacementOperation,
      );
      operation.ownedCallbackFailed = true;
      cancel();
      return SyncAuthResult.failure(
        'Google sign in failed',
        errorCode: syncAuthenticationFailure(error).errorCode,
      );
    } finally {
      pendingLink = null;
      if (fallback != null) fallback._cancel = null;
      if (fallback == null ||
          prepared == null ||
          !callbacks.hasSelectedCallback(prepared)) {
        deadline.stop();
      }
      try {
        await listener?.close();
      } finally {
        final intent = prepared;
        if (intent != null) {
          await cancellationWork;
          await callbacks.join(intent);
          if (callbacks.isActive(intent)) await callbacks.abandon(intent);
        }
        // Complete the operation's waiter without retaining an uncompleted
        // cancellation observer after a successful callback.
        operation.cancel();
        await cancellationObserver;
        await cancellationWork;
        operation.ownedCallbackEffectsJoined = true;
      }
    }
  }

  /// A provider's own refusal (for example `error=server_error`) is a rejected
  /// callback; only an unavailable callback keeps the listener failure code.
  static SyncAuthResult _ownedCallbackFailure(
    OwnedAuthCallbackDisposition disposition,
  ) => disposition == OwnedAuthCallbackDisposition.refused
      ? SyncAuthResult.failure(
          'Google sign in callback refused',
          errorCode: AppErrorCode.syncAuthCallbackRejected,
        )
      : SyncAuthResult.failure(
          'Google sign in callback unavailable',
          errorCode: AppErrorCode.syncAuthListenerFailed,
        );

  Future<OwnedAuthCallbackDisposition> _waitForOwnedBrowser(
    Uri uri,
    OwnedAuthIntent intent,
    OwnedAuthCallbacks callbacks,
    SyncSignInOperation operation,
    AuthBrowserFallbackRequest? request, {
    required Future<OwnedAuthCallbackDisposition> cancellationFailed,
    required Uri? Function() copyLink,
    required void Function(AuthBrowserOutcome) onLaunchFailure,
  }) async {
    final operationId = identityHashCode(intent);
    LogValue? dispatchErrorType;
    final disposition = Future.any([
      callbacks.outcome(intent),
      cancellationFailed,
    ]);
    final acknowledgement = _browser.openAuthBrowser(
      uri,
      callbackId: operationId,
      onDispatchError: (errorType) => dispatchErrorType = errorType,
    );
    final launch = request == null
        ? await acknowledgement
        : await Future.any<AuthBrowserOutcome?>([
            acknowledgement,
            disposition.then((_) => null),
          ]);
    return _settleOwnedBrowserLaunch(
      launch,
      disposition,
      browser: _browser,
      request: request,
      operationId: operationId,
      clock: operation.clock,
      dispatchErrorType: dispatchErrorType,
      live: () =>
          operation.isCurrent() &&
          callbacks.isActive(intent) &&
          !callbacks.hasSelectedCallback(intent),
      copyLink: copyLink,
      onLaunchFailure: onLaunchFailure,
    );
  }
}
