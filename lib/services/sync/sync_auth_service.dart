// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform, SocketException;

import 'package:flutter/foundation.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:http/http.dart' show ClientException;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/config/app_config.dart';
import '../../core/config/backend_build_profile.dart';
import '../../core/config/supabase_providers.dart';
import '../../core/errors/exceptions.dart';
import '../../core/async/bounded.dart';
import '../../core/local_data/departed_account_erasure.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/account_deletion.dart';

export '../../core/local_data/account_deletion.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../deep_link/deep_link_service.dart';
import '../e2e/device_key_store.dart';
import '../deep_link/owned_auth_callbacks.dart';
import '../storage/secure_supabase_auth_storage.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_event.dart' show LogOutcome;
import '../logging/log_fields.dart';
import '../logging/failure_diagnostics.dart';
import '../logging/failure_diagnosis.dart';
import '../storage/secure_storage_service.dart';
import 'auth/account_deletion_service.dart';
import 'auth/remote_data_wiper.dart';
import 'auth/sync_reset_dispatch_journal.dart';
import 'auth/cloud_account_state_service.dart';
import 'auth/auth_departure_service.dart';
import 'auth/auth_session_evidence.dart';
import 'auth/bounded_auth_operation.dart';
import 'auth/decryption_lockout.dart';
import 'auth/ciphertext_migration_gate.dart';
import 'auth/encryption_identity_store.dart';
import 'auth/device_session_monitor.dart';
import 'auth/recovery_password_mutation.dart';
import 'auth/sync_preferences.dart';
import 'auth/session_token_controller.dart';
import 'auth/sync_sign_in_service.dart';
import 'auth/sync_sign_in_operation.dart';
import 'sync_auth_browser.dart';
import 'auth_departure_coordinator.dart';
import 'attachment_sync_operation.dart';
import 'bounded_postgrest.dart';
import 'google_sign_in_initialization.dart';
import 'remote_blob_store.dart';
import 'sync_encryption_service.dart';
import 'sync_identity_guard.dart';
import 'sync_remote_inventory.dart' as inventory;
import 'sync_auth_failure.dart';
import 'sync_queue_manager.dart' show SyncRetrySchedule;
import 'sync_types.dart';
import 'supabase_storage_blob_store.dart';

export 'auth/encryption_identity_store.dart'
    show SyncEncryptionIdentityOperation;

part 'sync_generation_reconciliation_auth.dart';
part 'sync_owned_auth_callbacks.dart';

/// A content-free identity-commit refusal, retained across automatic resume.
/// The original PostgREST payload must never enter exported diagnostics.
final class SyncEncryptionIdentityDenied
    with LoggableError
    implements Exception {
  const SyncEncryptionIdentityDenied(this.denialReason, this.feedbackCode);

  factory SyncEncryptionIdentityDenied._fromPostgrest(
    PostgrestException error,
  ) {
    // Only stable tokens are protocol discriminators; server prose is
    // neither a compatibility contract nor safe diagnostic content.
    final tokens = [error.hint, error.details, error.message];
    bool hasToken(String token) => tokens.any(
      (value) => value is String && RegExp('\\b$token\\b').hasMatch(value),
    );
    final reason = hasToken('SYNC_CLIENT_UPGRADE_REQUIRED')
        ? 'client_upgrade'
        : hasToken('SYNC_SUBSCRIPTION_REQUIRED')
        ? 'entitlement'
        : 'unclassified';
    // Bounded compatibility until the denial-hint migration is deployed:
    // old servers keep subscription copy, but never claim entitlement in
    // diagnostics without the server's explicit discriminator.
    final denial = reason == 'client_upgrade'
        ? SyncBlockReason.serverWriteDenied
        : resolveWriteDenialBlockReason(
            SyncBlockReason.subscriptionRequired,
            source: 'encryption_identity_rpc',
          );
    final code = denial == SyncBlockReason.subscriptionRequired
        ? SyncAuthService.syncRequiresSubscriptionErrorCode
        : SyncAuthService.syncServerWriteDeniedErrorCode;
    return SyncEncryptionIdentityDenied(reason, code);
  }

  final String denialReason;
  final String feedbackCode;

  @override
  String get errorCode => AppErrorCode.syncCloudPermissionDenied;

  @override
  Map<String, LogValue> get fields => {
    'denialReason': LogValue.token(denialReason),
    'serverCode': LogValue.token('42501'),
  };

  @override
  String toString() => errorCode;
}

/// Authentication state for sync
enum SyncAuthState {
  /// Not authenticated
  unauthenticated,

  /// Currently checking auth status
  loading,

  /// Authenticated but encryption not set up
  authenticated,

  /// Fully ready (authenticated + encryption initialized)
  ready,

  /// Error occurred
  error,
}

enum SyncCloudAccountState {
  current,
  reauthenticationRequired,
  accountWiped,
  setupRequired,
  ownedResetPending,
  unauthenticated,
}

/// Authoritative replacement identity read without adopting its reset
/// generation locally.
///
/// Keeping [toGeneration] uncommitted is the generation-level sync gate while
/// the user decides which workspace copy wins.
final class SyncGenerationReauthenticationIdentity {
  const SyncGenerationReauthenticationIdentity({
    required this.salt,
    required this.fromGeneration,
    required this.toGeneration,
  });

  final Uint8List salt;
  final int? fromGeneration;
  final int toGeneration;
}

/// Server-owned state for this session's account ciphertext transition.
enum SyncCiphertextMigrationDisposition {
  disabled,
  quiescing,
  ready,
  migrate,
  wait,
  denied,
}

typedef _SyncProfileStatus = SyncSignInProfileStatus;

/// Auth operation freshness accompanies every production partition cutover.
typedef LocalDataIdentityActivation =
    Future<bool> Function(String? userId, {required bool Function() isCurrent});

typedef LocalAccountDeletionCutover =
    Future<bool> Function({
      required LocalDataIdentity expectedIdentity,
      required bool Function() isCurrent,
      required bool Function() canRetry,
      required Future<void> Function() deleteRemoteAccount,
      required LocalDataAccountErasureIntent? Function() confirmedRemoteIntent,
      required Future<void> Function() clearAuthStorage,
      required Future<void> Function() finalizeDeletion,
    });
typedef AccountDeletionRetryWait = Future<void> Function(Duration delay);

/// What the server decided about a freshly created email account.
///
/// Supabase — not the client — owns the "confirm your email" policy. The
/// signup reply is the only place that policy is visible, so it is carried
/// out of [SyncAuthService.signUpWithEmail] as a typed outcome instead of
/// being papered over with a second sign-in attempt.
enum SyncSignUpConfirmation {
  /// Signup returned a session. The account is usable immediately because
  /// email confirmation is disabled server-side.
  none,

  /// Signup returned a user but no session: confirmation is enabled and the
  /// emailed link must be followed before the account can sign in.
  confirmationRequired,

  /// An empty `identities` list gives the same copy for new and existing accounts.
  ambiguousExistingAccount,
}

/// Result of authentication operation
class SyncAuthResult {
  final bool success;
  final String? error;
  final User? user;
  final bool isNewUser;

  /// Stable [AppErrorCode] for failures the UI can act on, `null` when the
  /// failure has no actionable classification.
  final String? errorCode;

  /// Server-decided confirmation state for a signup; [SyncSignUpConfirmation.none]
  /// for every other operation.
  final SyncSignUpConfirmation confirmation;

  /// Address the confirmation link was sent to, for display only. Only set
  /// when [confirmation] is not [SyncSignUpConfirmation.none].
  final String? pendingConfirmationEmail;

  SyncAuthResult._({
    required this.success,
    this.error,
    this.user,
    this.isNewUser = false,
    this.errorCode,
    this.confirmation = SyncSignUpConfirmation.none,
    this.pendingConfirmationEmail,
  });

  factory SyncAuthResult.success(User user, {bool isNewUser = false}) {
    return SyncAuthResult._(success: true, user: user, isNewUser: isNewUser);
  }

  factory SyncAuthResult.failure(String error, {String? errorCode}) {
    return SyncAuthResult._(success: false, error: error, errorCode: errorCode);
  }

  /// Signup created the account but the server withheld the session.
  ///
  /// Not a failure of the request — the user must confirm the address first —
  /// but not a signed-in state either, so [success] stays false.
  factory SyncAuthResult.signUpConfirmationRequired({
    required String email,
    required bool alreadyRegisteredAmbiguous,
  }) {
    return SyncAuthResult._(
      success: false,
      error: 'Email confirmation required',
      errorCode: AppErrorCode.authEmailConfirmationRequired,
      confirmation: alreadyRegisteredAmbiguous
          ? SyncSignUpConfirmation.ambiguousExistingAccount
          : SyncSignUpConfirmation.confirmationRequired,
      pendingConfirmationEmail: email,
    );
  }

  /// True when signup created the account but the server withheld the
  /// session pending email confirmation.
  ///
  /// Exposed as a bool so presentation can branch on the outcome without
  /// importing the service layer for the enum.
  bool get requiresEmailConfirmation =>
      confirmation != SyncSignUpConfirmation.none;

  /// True when the server's reply cannot distinguish a new signup from an
  /// already-registered address, so the copy must disclose neither.
  bool get confirmationHidesAccountExistence =>
      confirmation == SyncSignUpConfirmation.ambiguousExistingAccount;

  factory SyncAuthResult.cancelled() {
    return SyncAuthResult._(success: false, error: 'Sign in cancelled');
  }
}

/// Service for handling sync authentication
///
/// Supports both Email/Password and Google Sign-In through Supabase Auth.
class SyncAuthService {
  static const syncRequiresSubscriptionErrorCode = 'SYNC_REQUIRES_SUBSCRIPTION';

  /// Neutral code for a server write denial on a build that sells no
  /// subscription ([AppConfig.kSubscriptionsEnabled] false). Deliberately not
  /// mapped to copy anywhere, so it falls through to the generic sync-error
  /// string instead of a paywall pitch the build cannot honour.
  static const syncServerWriteDeniedErrorCode = 'SYNC_SERVER_WRITE_DENIED';

  // Secure storage keys
  static const _keySyncEnabled = 'sync_enabled';
  // These are logical names. SecureStorageService maps them to the immutable
  // account namespace; Guest deliberately retains these legacy names.
  static const _keyEncryptionSalt = 'sync_encryption_salt';
  static const _keyAttachmentSyncEnabled = 'attachment_sync_enabled';
  static const _keyPendingEncryptionIdentity =
      'sync_pending_encryption_identity';

  late final CloudAccountStateService _cloudAccountState =
      CloudAccountStateService(
        supabase: _supabase,
        secureStorage: _secureStorage,
        ownershipGuard: _ownershipGuard,
        createEvidence: () => _AuthSessionEvidence(
          this,
          attachmentOperation: AttachmentSyncOperation.current,
        ),
        replacementOperation: () => _replacementOperation,
        replacementLeaseIsActive: () =>
            _replacementOperation?.lease.isActive ?? false,
        requireReplacementCurrent: _requireReplacementCurrent,
        isDisposed: () => _disposed,
        isAuthenticated: () => isAuthenticated,
        bootstrapRefusal: () => _ciphertextMigrationGate.bootstrapRefusal(),
        boundedAuthRead: _boundedAuthRead,
        beginAuthDeparture: _beginAuthDeparture,
        handOffAttachmentDeparture: _handOffAttachmentDeparture,
        finishAuthDeparture: _finishAuthDeparture,
        prepareForAuthDeparture: prepareForAuthDeparture,
        onWipedAccountSignOut: _onWipedAccountSignOut,
        signOutDepartingSession: _signOutDepartingSession,
        activateLocalDataIdentity: _activateLocalDataIdentity,
        beginSyncCleanup: (session, guard) =>
            _beginSyncCleanup(session, guard, 'wiped'),
        eraseSyncSlots: _eraseSyncSlots,
        clearLocalSyncData: _clearLocalSyncData,
        replacementSession: () => _replacementOperation?._session,
        updateState: _updateState,
        resetGenerationKey: _keyResetGeneration,
        pendingRemoteWipeKey: _keyPendingRemoteWipe,
        encryptionSaltKey: _keyEncryptionSalt,
        pendingEncryptionIdentityKey: _keyPendingEncryptionIdentity,
      );

  late final RemoteDataWiper _remoteDataWiper = RemoteDataWiper(
    supabase: _supabase,
    secureStorage: _secureStorage,
    ownershipGuard: _ownershipGuard,
    blobStore: _blobStore,
    legacyBlobStore: _legacyBlobStore,
    createAuthority: () => _AuthSessionEvidence(this),
    requireReplacementCurrent: _requireReplacementCurrent,
    pendingRemoteWipeKey: _keyPendingRemoteWipe,
    writePendingRemoteWipe: _writePendingRemoteWipe,
    clearJoinedLocalSyncData: _clearJoinedSyncMetadata,
    pendingIdentityKey: _keyPendingEncryptionIdentity,
    resetGenerationKey: _keyResetGeneration,
    readExpectedGeneration: getStoredResetGeneration,
  );

  late final SyncSignInService _signInService = SyncSignInService(
    supabase: _supabase,
    googleSignIn: _googleSignIn,
    appleSignIn: _appleSignIn,
    useDesktopGoogleSignIn: _useDesktopGoogleSignIn,
    useLoopbackAuth: () => _useLoopbackAuth,
    ownedAuthCallbacks: _ownedAuthCallbacks,
    authCallbackStorage: _authCallbackStorage,
    desktopOAuthTimeout: _desktopOAuthTimeout,
    authCallbackClock: _authCallbackClock,
    ownershipGuard: _ownershipGuard,
    readReplacementOperation: () => _replacementOperation,
    readCurrentState: () => _currentState,
    runAccountReplacement: _runAccountReplacement,
    prepareForReversibleAuthDeparture: _prepareForReversibleAuthDeparture,
    requireReplacementCurrent: _requireReplacementCurrent,
    updateState: _updateState,
    emailForLog: _emailForLog,
    resumeAuthDepartureIfIdentityRetained:
        _resumeAuthDepartureIfIdentityRetained,
    ensureGoogleSignInInitialized: _ensureGoogleSignInInitialized,
    reportAuthenticationFailure: _reportAuthenticationFailure,
    exchangeOwnedCallback: _exchangeOwnedCallback,
    bootstrapCiphertextSession: bootstrapCiphertextSession,
    boundedAuthRead: _boundedAuthRead,
    classifySyncProfile: _classifySyncProfile,
    activateLocalDataIdentity: _activateLocalDataIdentity,
    readPendingRemoteWipe: _readPendingRemoteWipe,
    completePendingBlobCleanup: _completePendingBlobCleanup,
    prepareForAuthDeparture: prepareForAuthDeparture,
    handleCloudAccountWipedWithinTransition:
        _handleCloudAccountWipedWithinTransition,
    browser: SyncAuthBrowser(
      replacementOperation: () => _replacementOperation,
      launchAuthBrowser: _launchAuthBrowser,
      desktopBrowserLaunchTimeout: _desktopBrowserLaunchTimeout,
    ),
  );

  late final AuthDepartureService _authDepartureService = AuthDepartureService(
    supabase: _supabase,
    accountReplacementCoordinator: _accountReplacementCoordinator,
    replacementOperation: () => _replacementOperation,
    replacementLeaseIsActive: () =>
        _replacementOperation?.lease.isActive ?? false,
    requireReplacementCurrent: _requireReplacementCurrent,
    isDisposed: () => _disposed,
    boundedAuthWrite: _boundedAuthWrite,
    prepareAuthDeparture: _prepareAuthDeparture,
    prepareReversibleAuthDeparture: _prepareReversibleAuthDeparture,
    confirmDurableSessionRemoved:
        _authCallbackStorage?.confirmPersistedSessionRemoved,
  );

  final SupabaseClient _supabase;
  final void Function(GoTrueClient)? _onWipedAccountSignOut;
  final Stream<AuthState>? _accountReplacementAuthEvents;
  final SecureStorageService _secureStorage;
  final Future<void> Function(AuthDepartureLease?)? _prepareAuthDeparture;
  final Future<AuthDepartureResumeHandle?> Function()?
  _prepareReversibleAuthDeparture;
  final AuthDepartureCoordinator _accountReplacementCoordinator;
  late final SyncIdentityGuard _ownershipGuard;
  late final EncryptionIdentityStore _encryptionIdentityStore =
      EncryptionIdentityStore(
        supabase: _supabase,
        secureStorage: _secureStorage,
        ownershipGuard: _ownershipGuard,
        isOffline: _isOffline,
        bootstrapRefusal: () => _ciphertextMigrationGate.bootstrapRefusal(),
        setLastError: (value) => _lastError = value,
        boundedAuthRead: _boundedAuthRead,
        boundedAuthWrite: _boundedAuthWrite,
        completePendingBlobCleanup: _completePendingBlobCleanup,
        identityDenied: SyncEncryptionIdentityDenied._fromPostgrest,
        encryptionSaltKey: _keyEncryptionSalt,
        pendingEncryptionIdentityKey: _keyPendingEncryptionIdentity,
        resetGenerationKey: _keyResetGeneration,
        pendingRemoteWipeKey: _keyPendingRemoteWipe,
      );
  late final CiphertextMigrationGate _ciphertextMigrationGate =
      CiphertextMigrationGate(
        supabase: _supabase,
        ownershipGuard: _ownershipGuard,
        isOffline: _isOffline,
        hasReplacementOperation: () => _replacementOperation != null,
        requireReplacementCurrent: _requireReplacementCurrent,
        boundedAuthWrite: _boundedAuthWrite,
        bootstrapRetrySchedule: _bootstrapRetrySchedule,
        waitForOwnerAdmissionRetry: _waitForOwnerAdmissionRetry,
        timeouts: _timeouts,
      );
  late final SyncPreferences _syncPreferences = SyncPreferences(
    secureStorage: _secureStorage,
    ownershipGuard: _ownershipGuard,
    syncEnabledKey: _keySyncEnabled,
    attachmentSyncEnabledKey: _keyAttachmentSyncEnabled,
  );
  late final DecryptionLockout _decryptionLockout = DecryptionLockout(
    supabase: _supabase,
    currentUserId: () => currentUser?.id,
    requireOwnedAuthenticatedPartition: () =>
        _ownershipGuard.requireOwnedAuthenticatedPartition(),
    boundedAuthWrite: _boundedAuthWrite,
    writeBudget: () => _policyBudget(
      _timeouts.write,
      CiphertextMigrationGate.fastCapabilityCeiling,
    ),
  );
  final Future<bool> Function(String? userId)? _switchLocalDataIdentity;
  late final SessionTokenController _sessionTokenController =
      SessionTokenController(
        supabase: _supabase,
        ownershipGuard: _ownershipGuard,
        deviceSessionMonitor: _deviceSessionMonitor,
        isDisposed: () => _disposed,
        boundedAuthRead: _boundedAuthRead,
        runRevocationTransition: _runTokenRevocationTransition,
        signOutDepartingSession: _signOutDepartingSession,
        activateLocalDataIdentity: _activateLocalDataIdentity,
        clearLocalSyncData: _clearLocalSyncData,
        clearDepartingKey: _clearDepartingKey,
        onSignedOut: () => _updateState(SyncAuthState.unauthenticated),
        onError: () => _updateState(SyncAuthState.error),
      );
  final LocalDataIdentityActivation? _activateLocalDataIdentityWithAuthority;
  final DepartedAccountErasureLedger _departedAccountErasure;
  static final Object _replacementZoneKey = Object();
  _AuthReplacementOperation? _activeReplacement;
  _AuthReplacementOperation? get _replacementOperation {
    final operation =
        Zone.current[_replacementZoneKey] as _AuthReplacementOperation?;
    return identical(operation?.owner, this) ? operation : null;
  }

  late final AccountDeletionService _accountDeletionService =
      AccountDeletionService(
        supabase: _supabase,
        googleSignIn: _googleSignIn,
        useDesktopGoogleSignIn: _useDesktopGoogleSignIn,
        ownershipGuard: _ownershipGuard,
        departure: _authDepartureService,
        prepareForAuthDeparture: prepareForAuthDeparture,
        ensureGoogleSignInInitialized: _ensureGoogleSignInInitialized,
        updateState: _updateState,
        clearDeletedAccountSyncData: _clearDeletedAccountSyncData,
        deleteLocalAccountAndActivateGuest: _deleteLocalAccountAndActivateGuest,
        intents: _accountErasureIntents,
        isCurrent: (identity) =>
            !_disposed &&
            (_accountDeletionOwnerIsCurrent?.call(identity) ?? true),
        accountDeletionCapabilityClient: _accountDeletionCapabilityClient,
        waitForAccountDeletionRetry: _waitForAccountDeletionRetry,
        onAccountDeletionPending: _onAccountDeletionPending,
      );

  final LocalAccountDeletionCutover? _deleteLocalAccountAndActivateGuest;
  final LocalDataAccountErasureIntentPersistence? _accountErasureIntents;
  final bool Function(LocalDataIdentity)? _accountDeletionOwnerIsCurrent;
  final FunctionsClient? _accountDeletionCapabilityClient;
  final AccountDeletionRetryWait _waitForAccountDeletionRetry;
  final void Function(LocalDataIdentity, RemoteAccountDeletionPending)?
  _onAccountDeletionPending;
  final Duration _desktopOAuthTimeout;
  final Duration _desktopBrowserLaunchTimeout;
  final bool? _useLoopbackAuthOverride;
  bool get _useLoopbackAuth =>
      _useLoopbackAuthOverride ??
      (!kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.linux ||
              defaultTargetPlatform == TargetPlatform.windows));
  final OwnedAuthCallbacks? _ownedAuthCallbacks;
  final SecureSupabaseAuthStorage? _authCallbackStorage;
  final Future<bool> Function(Uri) _launchAuthBrowser;
  final DateTime Function() _authCallbackClock;
  final SyncRetrySchedule _bootstrapRetrySchedule;
  final AccountDeletionRetryWait _waitForOwnerAdmissionRetry;
  final SyncTimeouts _timeouts;
  Session? _lastAuthenticatedSession;
  late final DeviceSessionMonitor _deviceSessionMonitor;
  bool _disposed = false;
  final AppLogger? _diagnosticLogger;
  late final RemoteBlobStore _blobStore;
  late final RemoteBlobStore _legacyBlobStore;

  // Google Sign-In singleton (7.x API)
  final GoogleSignInPort _googleSignIn;
  final AppleSignInPort _appleSignIn;
  final GoogleSignInInitialization _googleSignInInitialization;
  final bool? _useDesktopGoogleSignIn;
  bool _googleSignInReady = false;

  // Auth state stream
  final _authStateController = StreamController<SyncAuthState>.broadcast();

  // Subscription to the Supabase auth-state stream. Captured here (rather
  // than discarded at the listen-site) so dispose() can cancel it and stop
  // events from driving _onAuthStateChange after the service is torn down.
  StreamSubscription<AuthState>? _authStateSub;

  /// Stream of authentication state changes
  Stream<SyncAuthState> get authStateStream => _authStateController.stream;

  /// Current auth state
  SyncAuthState _currentState = SyncAuthState.unauthenticated;
  SyncAuthState get currentState => _currentState;

  // Web client ID — used as `serverClientId` so the issued ID token's
  // audience matches the Supabase project's Google OAuth provider.
  static String get _webClientId =>
      BackendBuildProfile.selected.googleWebClientId;

  @visibleForTesting
  static String get googleServerClientIdForTesting => _webClientId;

  /// Check if running on desktop platform (Windows, macOS, Linux)
  static bool get isDesktopPlatform {
    if (kIsWeb) return false;
    return Platform.isWindows || Platform.isMacOS || Platform.isLinux;
  }

  SyncAuthService({
    SupabaseClient? supabaseClient,
    void Function(GoTrueClient)? onWipedAccountSignOut,
    SecureStorageService? secureStorage,
    bool Function()? isOffline,
    Future<void> Function(AuthDepartureLease?)? prepareAuthDeparture,
    Future<AuthDepartureResumeHandle?> Function()?
    prepareReversibleAuthDeparture,
    AuthDepartureCoordinator? accountReplacementCoordinator,
    SyncIdentityGuard? ownershipGuard,
    Future<bool> Function(String? userId)? switchLocalDataIdentity,
    LocalDataIdentityActivation? activateLocalDataIdentityWithAuthority,
    DepartedAccountErasureLedger? departedAccountErasure,
    LocalAccountDeletionCutover? deleteLocalAccountAndActivateGuest,
    LocalDataAccountErasureIntentPersistence? accountErasureIntents,
    bool Function(LocalDataIdentity)? accountDeletionOwnerIsCurrent,
    FunctionsClient? accountDeletionCapabilityClient,
    AccountDeletionRetryWait? waitForAccountDeletionRetry,
    void Function(LocalDataIdentity, RemoteAccountDeletionPending)?
    onAccountDeletionPending,
    Duration desktopOAuthTimeout = const Duration(minutes: 5),
    Duration desktopBrowserLaunchTimeout = const Duration(seconds: 10),
    @visibleForTesting bool? useLoopbackAuth,
    OwnedAuthCallbacks? ownedAuthCallbacks,
    SecureSupabaseAuthStorage? authCallbackStorage,
    Future<bool> Function(Uri)? launchAuthBrowser,
    DateTime Function()? authCallbackClock,
    @visibleForTesting DateTime Function()? bootstrapClock,
    @visibleForTesting AccountDeletionRetryWait? waitForOwnerAdmissionRetry,
    SyncTimeouts timeouts = const SyncTimeouts(),
    RemoteBlobStore? blobStore,
    RemoteBlobStore? legacyBlobStore,
    AppLogger? diagnosticLogger,
    Future<bool> Function()? deviceSessionProbe,
    @visibleForTesting Future<void> Function()? deviceRegistration,
    GoogleSignInPort? googleSignInPort,
    AppleSignInPort? appleSignInPort,
    @visibleForTesting GoogleSignInInitialization? googleSignInInitialization,
    @visibleForTesting bool? useDesktopGoogleSignIn,
    @visibleForTesting Stream<AuthState>? accountReplacementAuthEvents,
  }) : _supabase = supabaseClient ?? backendClient(),
       _onWipedAccountSignOut = onWipedAccountSignOut,
       _accountReplacementAuthEvents = accountReplacementAuthEvents,
       _secureStorage = secureStorage ?? SecureStorageService(),
       _isOffline = isOffline ?? (() => false),
       _prepareAuthDeparture = prepareAuthDeparture,
       _prepareReversibleAuthDeparture = prepareReversibleAuthDeparture,
       _accountReplacementCoordinator =
           accountReplacementCoordinator ?? AuthDepartureCoordinator(),
       _switchLocalDataIdentity = switchLocalDataIdentity,
       _activateLocalDataIdentityWithAuthority =
           activateLocalDataIdentityWithAuthority,
       _departedAccountErasure =
           departedAccountErasure ??
           DepartedAccountErasureLedger(
             erase: DeviceKeyStore.eraseDepartedAccount,
           ),
       _deleteLocalAccountAndActivateGuest = deleteLocalAccountAndActivateGuest,
       _accountErasureIntents = accountErasureIntents,
       _accountDeletionOwnerIsCurrent = accountDeletionOwnerIsCurrent,
       _accountDeletionCapabilityClient = accountDeletionCapabilityClient,
       _onAccountDeletionPending = onAccountDeletionPending,
       _waitForAccountDeletionRetry =
           waitForAccountDeletionRetry ??
           ((delay) => Future<void>.delayed(delay)),
       _desktopOAuthTimeout = desktopOAuthTimeout,
       _desktopBrowserLaunchTimeout = desktopBrowserLaunchTimeout,
       _useLoopbackAuthOverride = useLoopbackAuth,
       _ownedAuthCallbacks = ownedAuthCallbacks,
       _authCallbackStorage = authCallbackStorage,
       _launchAuthBrowser =
           launchAuthBrowser ??
           ((uri) => launchUrl(uri, mode: LaunchMode.externalApplication)),
       _authCallbackClock = authCallbackClock ?? DateTime.now,
       _bootstrapRetrySchedule = SyncRetrySchedule(
         now: bootstrapClock,
         retryJitter: () => 0,
         baseDelay: const Duration(minutes: 1),
         maxDelay: const Duration(minutes: 15),
       ),
       _waitForOwnerAdmissionRetry =
           waitForOwnerAdmissionRetry ??
           ((delay) => Future<void>.delayed(delay)),
       _timeouts = timeouts,
       _diagnosticLogger = diagnosticLogger,
       _useDesktopGoogleSignIn = useDesktopGoogleSignIn,
       _googleSignIn = googleSignInPort ?? platformGoogleAuth.native,
       _appleSignIn = appleSignInPort ?? platformAppleSignIn,
       _googleSignInInitialization =
           googleSignInInitialization ??
           GoogleSignInInitialization.ownerFor(googleSignInPort) {
    _ownershipGuard =
        ownershipGuard ??
        SyncIdentityGuard.fromCurrentSession(
          currentSupabaseUserId: () => _supabase.auth.currentUser?.id,
        );
    _deviceSessionMonitor = DeviceSessionMonitor(
      supabase: _supabase,
      timeouts: _timeouts,
      isDisposed: () => _disposed,
      isAuthenticated: () => isAuthenticated,
      ensureValidToken: ensureValidToken,
      boundedAuthRead: _boundedAuthRead,
      handleRevokedSession: handleRevokedSession,
      deviceSessionProbe: deviceSessionProbe,
      deviceRegistration: deviceRegistration,
    );
    _blobStore = blobStore ?? SupabaseStorageBlobStore(_supabase);
    _legacyBlobStore = legacyBlobStore ?? SupabaseStorageBlobStore(_supabase);
    _currentState = _supabase.auth.currentUser == null
        ? SyncAuthState.unauthenticated
        : SyncAuthState.authenticated;
    _lastAuthenticatedSession = _supabase.auth.currentSession;
    AppLogger.instance.event(
      LogEvents.syncAuthenticationStarted,
      fields: {
        'stage': LogValue.token('callback_transport'),
        'loopback': LogValue.flag(_useLoopbackAuth),
        'platform': LogValue.token(defaultTargetPlatform.name),
      },
    );
    // Listen to Supabase auth state changes
    _authStateSub = _supabase.auth.onAuthStateChange.listen(
      _onAuthStateChange,
      onError: _onAuthStreamError,
    );
  }

  final bool Function() _isOffline;

  /// Started by the app provider, independently of sync and paid features.
  /// Offline checks keep local sign-in; only a server denial ends it.
  void startDeviceSessionMonitoring() => _deviceSessionMonitor.start();

  static const _fastInventoryCeiling = Duration(seconds: 5);

  Duration _policyBudget(Duration policy, Duration ceiling) {
    return policy.compareTo(ceiling) <= 0 ? policy : ceiling;
  }

  Future<T> _boundedAuthRead<T>(
    Future<T> Function() operation, {
    required String operationName,
    Duration? within,
  }) {
    final budget = within ?? _timeouts.read;
    final callbackEffect = _replacementOperation?.ownsCallback == true
        ? Future<T>.sync(operation)
        : null;
    final bounded = boundedAuthOperation(
      callbackEffect == null ? operation : () => callbackEffect,
      write: false,
      within: budget,
      auth: this,
      fields: {
        'entityType': LogValue.token('sync_auth'),
        'operation': LogValue.token(operationName),
        'budget': LogValue.elapsed(budget),
      },
    );
    return callbackEffect == null
        ? bounded
        : _joinOwnedCallbackRemote(callbackEffect, bounded);
  }

  Future<T> _boundedAuthWrite<T>(
    Future<T> Function() operation, {
    required String operationName,
    Duration? within,
  }) {
    final budget = within ?? _timeouts.write;
    final callbackEffect = _replacementOperation?.ownsCallback == true
        ? Future<T>.sync(operation)
        : null;
    final bounded = boundedAuthOperation(
      callbackEffect == null ? operation : () => callbackEffect,
      write: true,
      within: budget,
      auth: this,
      fields: {
        'entityType': LogValue.token('sync_auth'),
        'operation': LogValue.token(operationName),
        'budget': LogValue.elapsed(budget),
      },
    );
    return callbackEffect == null
        ? bounded
        : _joinOwnedCallbackRemote(callbackEffect, bounded);
  }

  Future<bool> _activateLocalDataIdentity(
    String? userId, {
    bool Function()? isCurrent,
  }) async {
    final operation = _replacementOperation;
    bool valid() => isCurrent?.call() ?? operation?.isCurrent() ?? true;
    if (!valid()) return false;
    // Provider invalidation during this owned cutover retires the facade,
    // while the root token and session remain the continuation's authority.
    if (operation != null) {
      operation.inPartitionCutover = true;
      if (operation.ownsCallback) operation.partitionCutoverAttempted = true;
    }
    try {
      final activate = _activateLocalDataIdentityWithAuthority;
      final ready = activate != null
          ? await activate(userId, isCurrent: valid)
          : await (_switchLocalDataIdentity?.call(userId) ??
                Future.value(true));
      return ready && valid();
    } finally {
      if (operation != null) operation.inPartitionCutover = false;
    }
  }

  void _requireReplacementCurrent() {
    final operation = _replacementOperation;
    if (operation != null && !operation.isCurrent()) {
      throw const _StaleAuthReplacement();
    }
  }

  Future<SyncAuthResult> _runAccountReplacement(
    Future<SyncAuthResult> Function() action,
  ) async {
    if (_disposed) return SyncAuthResult.failure('Sign-in service retired');
    final lease = _accountReplacementCoordinator.tryBeginAccountReplacement();
    if (lease == null) return _accountReplacementAlreadyInFlight();
    final operation = _AuthReplacementOperation(
      this,
      lease,
      readSession: () => _supabase.auth.currentSession,
    );
    final priorState = _currentState;
    _activeReplacement = operation;
    final observation =
        (_accountReplacementAuthEvents ?? _supabase.auth.onAuthStateChange)
            .listen(
              operation.observe,
              onError: (Object error, StackTrace stackTrace) {
                final diagnostic = syncAuthenticationFailure(error);
                AppLogger.instance.event(
                  diagnostic.outcome == LogOutcome.timedOut
                      ? LogEvents.syncAuthObservationTimedOut
                      : LogEvents.syncAuthObservationDegraded,
                  fields: {
                    ...diagnostic.fields,
                    'operation': LogValue.token(
                      'account_replacement_observation',
                    ),
                    'operationId': LogValue.count(identityHashCode(operation)),
                  },
                );
                if (diagnostic.outcome != LogOutcome.degraded &&
                    diagnostic.outcome != LogOutcome.timedOut) {
                  operation.cancel();
                }
              },
            );
    try {
      return await runZoned(
        action,
        zoneValues: {_replacementZoneKey: operation},
      );
      // log-hygiene: ignore stale outcome is reported through SyncAuthResult.failure
    } on _StaleAuthReplacement {
      return SyncAuthResult.failure(
        'Sign-in session was replaced',
        errorCode: AppErrorCode.syncAuthCancelled,
      );
    } finally {
      // Retire cancellation observers after all admitted provider/profile/
      // partition continuations have actually joined. A successful operation
      // must not retain its waiter forever through an uncompleted future.
      try {
        await operation.joinOwnedRemoteEffects();
      } finally {
        try {
          // This finalizer runs outside the action's zone. Keep its explicit
          // original authority through the synchronous state publication;
          // cancelling/clearing first would make _updateState accept a foreign
          // session after the old profile or callback finally settles.
          if (_currentState == SyncAuthState.loading &&
              operation.canSettleLoadingState()) {
            final retained = _AuthReplacementOperation._same(
              _supabase.auth.currentSession,
              operation._initialSession,
            );
            _updateState(
              operation.ownedCallbackFailed
                  ? SyncAuthState.error
                  : retained
                  ? (priorState == SyncAuthState.loading
                        ? SyncAuthState.error
                        : priorState)
                  : SyncAuthState.error,
            );
          }
        } finally {
          operation.cancel();
          if (identical(_activeReplacement, operation)) {
            _activeReplacement = null;
          }
          try {
            await observation.cancel();
          } finally {
            lease.release();
            operation._settlement.complete();
          }
        }
      }
    }
  }

  Future<AuthDepartureLease?> _beginAuthDeparture() =>
      _authDepartureService.beginAuthDeparture();

  void _finishAuthDeparture(AuthDepartureLease? transition) =>
      _authDepartureService.finishAuthDeparture(transition);

  Future<void>? _handOffAttachmentDeparture(
    CloudAccountEvidence evidence,
    Future<void> Function(AuthDepartureLease) work,
  ) {
    if (evidence is! _AuthSessionEvidence) return null;
    final operation = evidence.attachmentOperation;
    if (operation == null) return null;
    final lease = _accountReplacementCoordinator.tryBeginAttachmentDeparture(
      () {
        if (!evidence.isCurrent()) return false;
        operation.handOffToAuthDeparture();
        evidence.attachmentOperation = null;
        return true;
      },
    );
    if (lease == null) return Future<void>.value();
    return operation.outsideTransfer(() async {
      try {
        if (evidence.isCurrent()) await work(lease);
      } finally {
        _finishAuthDeparture(lease);
      }
    });
  }

  Future<void> _signOutDepartingSession(SignOutScope scope) =>
      _authDepartureService.signOutDepartingSession(scope);

  Future<void> prepareForAuthDeparture([AuthDepartureLease? lease]) =>
      _authDepartureService.prepareForAuthDeparture(lease);

  Future<AuthDepartureResumeHandle?> _prepareForReversibleAuthDeparture() =>
      _authDepartureService.prepareForReversibleAuthDeparture();

  Future<void> _resumeAuthDepartureIfIdentityRetained(
    String? departingUserId,
    AuthDepartureResumeHandle? resumeHandle,
  ) => _authDepartureService.resumeAuthDepartureIfIdentityRetained(
    departingUserId,
    resumeHandle,
  );

  SyncAuthResult _accountReplacementAlreadyInFlight() {
    AppLogger.instance.event(
      LogEvents.syncAuthenticationBlocked,
      fields: {
        'stage': LogValue.token('account_lock'),
        'reason': LogValue.token('authentication_in_progress'),
        'errorRuntimeType': LogValue.errorType(
          StateError('Account replacement in progress'),
        ),
        'errorCode': LogValue.errorCode(AppErrorCode.syncAuthInProgress),
      },
    );
    return SyncAuthResult.failure(
      'Another sign-in attempt is already running',
      errorCode: AppErrorCode.syncAuthInProgress,
    );
  }

  /// Initialize GoogleSignIn singleton (required before any sign-in operations)
  Future<void> _ensureGoogleSignInInitialized() async {
    if (_googleSignInReady) return;

    try {
      await _googleSignInInitialization.ensureInitialized();
      _googleSignInReady = true;
      AppLogger.instance.event(
        LogEvents.syncAuthInitializationOk,
        fields: {
          'provider': LogValue.token('google'),
          'clientConfigured': LogValue.flag(
            GoogleSignInInitialization.iosClientIdForCurrentPlatform != null,
          ),
        },
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncAuthInitializationFailed,
        fields: {'provider': LogValue.token('google')},
        error: e,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  void _onAuthStreamError(Object error, StackTrace stackTrace) {
    final diagnostic = syncAuthenticationFailure(error);
    AppLogger.instance.event(
      diagnostic.authenticationEvent,
      fields: {'flow': LogValue.token('auth_callback'), ...diagnostic.fields},
    );
    // GoTrue retains the session and retries transient refresh failures. An
    // observation error is not proof that local auth or an active prompt failed.
    if (diagnostic.outcome == LogOutcome.degraded ||
        diagnostic.outcome == LogOutcome.timedOut) {
      return;
    }
    _activeReplacement?.cancel();
    _updateState(SyncAuthState.error);
  }

  FailureDiagnostic _reportAuthenticationFailure(
    Object error, {
    required String flow,
    required Duration elapsed,
    String? stage,
  }) {
    final diagnostic = syncAuthenticationFailure(
      error is _StaleAuthReplacement
          ? const AsyncOperationCancelledException('authentication_replaced')
          : error,
    );
    AppLogger.instance.event(
      diagnostic.authenticationEvent,
      fields: {
        ...authenticationFlowFields(flow),
        'operationId': LogValue.count(identityHashCode(_replacementOperation)),
        if (stage != null) 'stage': LogValue.token(stage),
        ...diagnostic.fields,
        'elapsedMs': LogValue.elapsed(elapsed),
      },
    );
    return diagnostic;
  }

  void _onAuthStateChange(AuthState state) {
    if (state.session != null) {
      _lastAuthenticatedSession = state.session;
      // Interactive sign-in publishes only after profile and partition proof.
      if (_activeReplacement == null) _updateState(SyncAuthState.authenticated);
      _deviceSessionMonitor.startPolling();
    } else {
      final departingSession = _lastAuthenticatedSession;
      _lastAuthenticatedSession = null;
      _deviceSessionMonitor.resetAfterSignOut();
      if (_activeReplacement == null) {
        _updateState(SyncAuthState.unauthenticated);
      }
      if (state.event == AuthChangeEvent.signedOut &&
          state.signOutReason == SignOutReason.sessionExpired) {
        // GoTrue removes its session first; only typed revocation erases.
        unawaited(
          _sessionTokenController.handleExpiredSession(
            departingSession,
            departingUserId:
                departingSession?.user.id ?? _ownershipGuard.identity.userId,
          ),
        );
      }
    }
  }

  void _updateState(SyncAuthState state) {
    if (_disposed || !(_replacementOperation?.canPublishState() ?? true)) {
      return;
    }
    _currentState = state;
    if (!_authStateController.isClosed) {
      _authStateController.add(state);
    }
  }

  /// Get current authenticated user
  User? get currentUser => _supabase.auth.currentUser;

  /// Captures read-only session authority for anonymous setup before derivation.
  /// An auth event permanently invalidates it, including a return to A after B.
  AuthAnonymousSetupAuthority captureAnonymousSetupAuthority() =>
      AuthAnonymousSetupAuthority._(_AuthSessionEvidence(this));

  /// Check if user is authenticated
  bool get isAuthenticated => currentUser != null;

  /// Local deletion intent remains authoritative while the server retires Auth.
  bool get isAccountDeletionPending =>
      _accountDeletionService.isAccountDeletionPending;

  /// Get user email
  String? get userEmail => currentUser?.email;

  /// Get user ID
  String? get userId => currentUser?.id;

  String _emailForLog(String email) {
    final atIndex = email.lastIndexOf('@');
    if (atIndex <= 0 || atIndex == email.length - 1) {
      return '[redacted-email]';
    }
    return '***@${email.substring(atIndex + 1).toLowerCase()}';
  }

  /// Refresh expiring credentials and verify device-session liveness.
  Future<bool> ensureValidToken() => _sessionTokenController.ensureValidToken();

  /// Recover locally from permanent revocation of the captured session.
  Future<void> handleRevokedSession({
    String? departingUserId,
    String? departingAccessToken,
  }) => _sessionTokenController.handleRevokedSession(
    departingUserId: departingUserId,
    departingAccessToken: departingAccessToken,
  );

  Future<void> _runTokenRevocationTransition({
    required bool Function() matchesDeparting,
    required Future<void> Function({required bool Function() isCurrent}) action,
  }) async {
    final evidence = _AuthSessionEvidence(this);
    try {
      if (!matchesDeparting()) return;
      evidence.expectSignedOut();
      bool isCurrent() => evidence.isCurrent() && matchesDeparting();

      final replacement = _replacementOperation;
      if (replacement != null && replacement.lease.isActive) {
        // Re-entry cannot queue behind the callback's own exclusive token.
        replacement.cancel();
        await runZoned(
          () => action(
            isCurrent: () => replacement.lease.isActive && isCurrent(),
          ),
          zoneValues: {_replacementZoneKey: null},
        );
        return;
      }
      final transition = await _beginAuthDeparture();
      try {
        if (_disposed) return;
        await action(isCurrent: isCurrent);
      } finally {
        _finishAuthDeparture(transition);
      }
    } finally {
      await evidence.close();
    }
  }

  /// Check if a zone/platform error is an unrecoverable auth error.
  ///
  /// Called from [main.dart] error handlers where Riverpod is not
  /// accessible. Returns true if the error should be handled as a
  /// token revocation instead of reported as a crash.
  static bool isUnrecoverableAuthError(Object error) {
    return SessionTokenController.isRefreshTokenRevoked(error);
  }

  /// Check if a zone/platform error is a transient network error
  /// from the Supabase auth client (e.g., DNS failure during
  /// automatic token refresh while offline).
  ///
  /// These are expected when the device has no connectivity and
  /// should NOT be reported to Sentry — only logged locally.
  static bool isTransientAuthNetworkError(Object error) {
    final s = error.toString();
    if (!s.contains('AuthRetryableFetchException')) return false;
    return s.contains('SocketException') ||
        s.contains('host lookup') ||
        s.contains('ClientException') ||
        s.contains('connection abort') ||
        s.contains('Connection reset') ||
        s.contains('Connection refused') ||
        s.contains('Network is unreachable') ||
        s.contains('timed out');
  }

  /// Clear the broken session from the zone error handler.
  ///
  /// Uses the Supabase singleton directly since Riverpod providers
  /// are not accessible from zone/platform error callbacks.
  static Future<void> handleZoneAuthError() async {
    try {
      AppLogger.instance.event(
        LogEvents.syncAuthSessionBlocked,
        fields: {'trigger': LogValue.token('zone_error')},
      );
      await backendClient().auth.signOut(scope: SignOutScope.local);
      AppLogger.instance.event(
        LogEvents.syncAuthSessionOk,
        fields: {'trigger': LogValue.token('zone_error')},
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncAuthSessionFailed,
        fields: {'trigger': LogValue.token('zone_error')},
        error: e,
        localErrorDetail: true,
      );
    }
  }

  /// Check if current user has an anonymous account
  ///
  /// Anonymous accounts use synthetic emails with the domain @configured anonymous domain
  bool get isAnonymousAccount {
    final email = currentUser?.email;
    if (email == null) return false;
    return email.endsWith(
      '@${BackendBuildProfile.selected.anonymousEmailDomain}',
    );
  }

  /// Stable [AppErrorCode] for the provider auth failures the UI can say
  /// something specific about. Keyed off the server's own code, never off
  /// `runtimeType` or the (unlocalized, provider-worded) message.
  /// Sign up with email and password.
  ///
  /// The server owns the email-confirmation policy and this method honours
  /// whatever it returns, with no assumption about the Supabase dashboard:
  ///
  /// * signup returned a session — confirmation is disabled server-side, so
  ///   the user is already signed in and the normal post-sign-in setup runs.
  ///   No second credential call is made.
  /// * signup returned a user without a session — confirmation is enabled.
  ///   No password sign-in is attempted (it would only fail with
  ///   `email_not_confirmed`); the caller gets
  ///   [SyncSignUpConfirmation.confirmationRequired] to render a
  ///   "check your inbox, then sign in" state.
  /// * signup returned a user with an empty `identities` list — Supabase's
  ///   ambiguous reply for an address that is already registered. Reported
  ///   as [SyncSignUpConfirmation.ambiguousExistingAccount] so the copy can
  ///   stay neutral and not disclose account existence.
  Future<SyncAuthResult> signUpWithEmail({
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
            'flow': LogValue.token('email_sign_up'),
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
        final response = await _supabase.auth.signUp(
          email: email,
          password: password,
        );

        AppLogger.instance.event(
          LogEvents.syncAuthenticationTrace,
          fields: {
            'flow': LogValue.token('email_sign_up'),
            'hasUser': LogValue.flag(response.user != null),
            'hasSession': LogValue.flag(response.session != null),
            'stage': LogValue.token('provider_response'),
          },
        );

        if (response.user == null) {
          AppLogger.instance.event(
            LogEvents.syncAuthenticationBlocked,
            fields: {
              'flow': LogValue.token('email_sign_up'),
              'reason': LogValue.token('missing_user'),
              'errorCode': LogValue.errorCode(
                AppErrorCode.syncAuthProviderResponseInvalid,
              ),
            },
          );
          _updateState(SyncAuthState.unauthenticated);
          return SyncAuthResult.failure(
            'Sign up failed - no user returned',
            errorCode: AppErrorCode.syncAuthProviderResponseInvalid,
          );
        }

        // No session means the server requires confirmation. Honour that:
        // signing in with the password here would only earn an
        // `email_not_confirmed` rejection and a generic error message.
        if (response.session == null) {
          final identities = response.user!.identities;
          final alreadyRegisteredAmbiguous =
              identities != null && identities.isEmpty;
          AppLogger.instance.event(
            LogEvents.syncAuthenticationBlocked,
            fields: {
              'flow': LogValue.token('email_sign_up'),
              'reason': LogValue.token(
                alreadyRegisteredAmbiguous
                    ? 'confirmation_required_ambiguous'
                    : 'confirmation_required',
              ),
            },
          );
          _updateState(SyncAuthState.unauthenticated);
          return SyncAuthResult.signUpConfirmationRequired(
            email: email,
            alreadyRegisteredAmbiguous: alreadyRegisteredAmbiguous,
          );
        }

        stage = 'profile_adoption';
        return await _completeAuthenticatedSignIn(
          response.user!,
          session: response.session!,
          flow: 'Email sign up',
        );
        // log-hygiene: ignore _reportAuthenticationFailure emits the terminal event with code, stage and duration.
      } on AuthException catch (e) {
        final diagnostic = _reportAuthenticationFailure(
          e,
          flow: 'email_sign_up',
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
          flow: 'email_sign_up',
          elapsed: stopwatch.elapsed,
          stage: stage,
        );
        _updateState(SyncAuthState.error);
        return SyncAuthResult.failure(
          'Sign up failed: $e',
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

  /// Sign in with email and password.
  Future<SyncAuthResult> signInWithEmail({
    required String email,
    required String password,
  }) => _signInService.signInWithEmail(email: email, password: password);

  bool get isGoogleSignInAvailable => _signInService.isGoogleSignInAvailable;

  Future<SyncAuthResult> signInWithGoogle() =>
      _signInService.signInWithGoogle();

  Future<SyncAuthResult> signInWithApple() => _signInService.signInWithApple();

  Future<SyncAuthResult> _completeAuthenticatedSignIn(
    User user, {
    required Session session,
    required String flow,
    bool preservePriorOnRefusal = false,
  }) => _signInService.completeAuthenticatedSignIn(
    user,
    session: session,
    flow: flow,
    preservePriorOnRefusal: preservePriorOnRefusal,
  );

  SyncAuthResult _missingLinuxCallbackOwner() =>
      _signInService.missingCallbackOwner();

  Future<_SyncProfileStatus> _classifySyncProfile(
    Map<String, dynamic>? profile, {
    Future<bool>? resetPendingFuture,
  }) => _cloudAccountState.classifySyncProfile(
    profile,
    resetPendingFuture: resetPendingFuture,
  );

  /// Sign out from this device only.
  ///
  /// Once GoTrue removed the session, the departing account's erase is
  /// pending; it runs as soon as the partition is ready on another identity,
  /// whichever switch gets there. A failed erase stays pending. Retry, with
  /// nobody signed in, only finishes the switch to Guest and that erase.
  Future<void> signOut() async {
    final transition = await _beginAuthDeparture();
    var erasing = false;
    DepartedSyncCleanup? cleanup;
    try {
      try {
        if (_supabase.auth.currentUser == null &&
            _departedAccountErasure.hasPending) {
          final switched = await _activateLocalDataIdentity(null);
          erasing = true;
          await _departedAccountErasure.settleAll(switchedAway: switched);
          erasing = false;
          if (!switched) {
            throw StateError('Local account partition switch failed');
          }
          _updateState(SyncAuthState.unauthenticated);
          AppLogger.instance.event(
            LogEvents.syncAuthSessionOk,
            fields: {
              'scope': LogValue.token('device'),
              'stage': LogValue.token('departed_erasure'),
            },
          );
          return;
        }
        final departing = _departingLocalDataIdentity();
        await prepareForAuthDeparture(transition);
        // Only sign out from Google on mobile platforms where it's available
        if (!(_useDesktopGoogleSignIn ?? isDesktopPlatform) &&
            _googleSignIn.supported) {
          try {
            await _ensureGoogleSignInInitialized();
            await _googleSignIn.disconnect();
          } catch (e) {
            // Ignore Google sign out errors (user might have signed in via email)
            AppLogger.instance.event(
              LogEvents.syncAuthenticationTrace,
              fields: {
                'provider': LogValue.token('google'),
                'stage': LogValue.token('disconnect'),
              },
              error: e,
            );
          }
        }
        cleanup = _beginSyncCleanup(
          _supabase.auth.currentSession,
          () => true,
          'device',
        );
        await _signOutDepartingSession(SignOutScope.local);
        // The session is gone: A's erase is pending before the switch, so a
        // failed switch leaves it for the partition Retry.
        if (departing.isAuthenticated) {
          _departedAccountErasure.record(
            DepartedAccountErasure.explicitSignOut(departing),
          );
        }
        final switched = await cleanup.activate(
          () => _activateLocalDataIdentity(null),
        );
        erasing = true;
        try {
          await _departedAccountErasure.settle(
            departing,
            switchedAway: switched,
          );
          erasing = false;
        } finally {
          if (switched) {
            await _eraseSyncSlots(cleanup, () => _clearLocalSyncData());
          } else {
            final held = cleanup;
            if (held.defer(
              () => _eraseSyncSlots(held, () => _clearLocalSyncData()),
            )) {
              cleanup = null; // the deferred cleanup closes itself
            }
          }
        }
        if (!switched) {
          throw StateError('Local account partition switch failed');
        }
        _updateState(SyncAuthState.unauthenticated);
        AppLogger.instance.event(
          LogEvents.syncAuthSessionOk,
          fields: {'scope': LogValue.token('device')},
        );
      } catch (e, stackTrace) {
        AppLogger.instance.event(
          failureIsTimedOut(e)
              ? LogEvents.syncAuthenticationTimedOut
              : LogEvents.syncAuthSessionFailed,
          fields: {
            'scope': LogValue.token('device'),
            if (erasing) 'stage': LogValue.token('departed_erasure'),
            ...failureReasonFields(
              e,
              fallbackCode: AppErrorCode.syncAuthUnexpectedException,
            ),
          },
          error: e,
          stackTrace: stackTrace,
          localErrorDetail: true,
        );
        rethrow;
      }
    } finally {
      cleanup?.close();
      _finishAuthDeparture(transition);
    }
  }

  static Future<void> resumeRemoteAccountDeletionForIntent(
    SupabaseClient client,
    LocalDataAccountErasureIntent intent, {
    bool retryHermesCleanup = false,
  }) async {
    await AccountDeletionService.resumeRemoteAccountDeletionForIntent(
      client,
      intent,
      retryHermesCleanup: retryHermesCleanup,
    );
  }

  static Future<void> deleteRemoteAccountForIntent(
    SupabaseClient client,
    LocalDataAccountErasureIntent intent, {
    FunctionsClient? capabilityClient,
    bool retryHermesCleanup = false,
  }) async {
    await AccountDeletionService.deleteRemoteAccountForIntent(
      client,
      intent,
      capabilityClient: capabilityClient,
      retryHermesCleanup: retryHermesCleanup,
    );
  }

  /// Permanently delete the current user's account.
  ///
  /// Starts or resumes the durable `delete-user` saga, then runs complete
  /// outgoing local erasure inside the serialized partition cutover only after
  /// the server confirms terminal completion. Guest is not activated until
  /// both remote deletion and the outgoing local erasure have succeeded.
  Future<SyncAuthResult> deleteAccount() =>
      _accountDeletionService.deleteAccount();

  /// Pins deferred privacy work to the exact session, including auth-event history.
  SyncAccountOperationAuthority captureAccountOperationAuthority() =>
      _AuthSessionEvidence(this);

  /// Sign out from ALL devices globally
  /// Only while the optional originating authority is current.
  ///
  /// Once GoTrue removed this device's session and the partition left the
  /// departing account, that account's device keys and E2E records are
  /// erased, even if another session appeared meanwhile. The authority still
  /// guards the sync-key clean-up and the newer session's state.
  Future<void> signOutAllDevices({
    SyncAccountOperationAuthority? authority,
  }) async {
    final transition = await _beginAuthDeparture();
    final ownedEvidence = authority == null ? _AuthSessionEvidence(this) : null;
    authority ??= ownedEvidence;
    var erasing = false;
    DepartedSyncCleanup? cleanup;
    try {
      authority?.requireCurrent();
      try {
        final departingAccount = _departingLocalDataIdentity();
        await prepareForAuthDeparture(transition);
        authority?.requireCurrent();
        if (!(_useDesktopGoogleSignIn ?? isDesktopPlatform) &&
            _googleSignIn.supported) {
          try {
            await _ensureGoogleSignInInitialized();
            authority?.requireCurrent();
            await _googleSignIn.disconnect();
          } catch (e) {
            AppLogger.instance.event(
              LogEvents.syncAuthenticationTrace,
              fields: {
                'provider': LogValue.token('google'),
                'stage': LogValue.token('disconnect'),
              },
              error: e,
            );
          }
        }
        authority?.requireCurrent();
        final departing = _supabase.auth.currentSession;
        if (departing != null) {
          // Unlike GoTrue.signOut, this confirms revocation without removing
          // the local session when the server refuses or cannot be reached.
          await _boundedAuthWrite(
            () => _supabase.auth.admin.signOut(
              departing.accessToken,
              scope: SignOutScope.global,
            ),
            operationName: 'global_revocation',
          );
        }
        cleanup = _beginSyncCleanup(
          departing,
          () => authority?.isCurrent() ?? true,
          'global',
        );
        authority?.requireCurrent();
        if (!identical(departing, _supabase.auth.currentSession)) {
          throw const _StaleAuthReplacement();
        }
        if (authority is _AuthSessionEvidence) authority.expectSignedOut();
        await _signOutDepartingSession(SignOutScope.local);
        // The session is gone: A's erase is pending, independent of the
        // authority. It runs once the partition is ready elsewhere, even if
        // a newer session's switch gets there instead of ours.
        if (departingAccount.isAuthenticated) {
          _departedAccountErasure.record(
            DepartedAccountErasure.signOutEverywhere(departingAccount),
          );
        }
        Future<bool> activate() =>
            _activateLocalDataIdentity(null, isCurrent: authority?.isCurrent);
        final switched =
            (authority?.isCurrent() ?? true) &&
            await cleanup.activate(activate);
        erasing = true;
        try {
          await _departedAccountErasure.settle(
            departingAccount,
            switchedAway: switched,
          );
          erasing = false;
          authority?.requireCurrent();
          if (!switched) {
            throw StateError('Local account partition switch failed');
          }
        } finally {
          if (switched) {
            await _eraseSyncSlots(
              cleanup,
              () => _clearLocalSyncData(isCurrent: authority?.isCurrent),
            );
          }
        }
        _requireReplacementCurrent();
        authority?.requireCurrent();
        _updateState(SyncAuthState.unauthenticated);
        AppLogger.instance.event(
          LogEvents.syncAuthSessionOk,
          fields: {'scope': LogValue.token('global')},
        );
      } catch (e, stackTrace) {
        AppLogger.instance.event(
          failureIsTimedOut(e)
              ? LogEvents.syncAuthenticationTimedOut
              : LogEvents.syncAuthSessionFailed,
          fields: {
            'scope': LogValue.token('global'),
            if (erasing) 'stage': LogValue.token('departed_erasure'),
            ...failureReasonFields(
              e,
              fallbackCode: AppErrorCode.syncAuthUnexpectedException,
            ),
          },
          error: e,
          stackTrace: stackTrace,
          localErrorDetail: true,
        );
        rethrow;
      }
    } finally {
      cleanup?.close();
      _finishAuthDeparture(transition);
      await ownedEvidence?.close();
    }
  }

  /// The account an explicit sign-out departs: this facade's partition, if it
  /// belongs to the signed-in user. Guest, or a stale facade, departs nothing.
  LocalDataIdentity _departingLocalDataIdentity() {
    final identity = _secureStorage.localDataIdentity;
    final userId = _supabase.auth.currentUser?.id;
    if (!identity.isAuthenticated || identity.userId != userId) {
      return const LocalDataIdentity.guest();
    }
    return identity;
  }

  DepartedSyncCleanup _beginSyncCleanup(
    Session? session,
    bool Function() guard,
    String scope,
  ) {
    final identity = _secureStorage.localDataIdentity;
    return DepartedSyncCleanup(
      identity.isGuest ? null : _departedAccountErasure.partitionSource,
      identity,
      identity.isGuest ||
          (session?.user.id == identity.userId &&
              identical(session, _supabase.auth.currentSession)),
      () => (_replacementOperation?.isCurrent() ?? true) && guard(),
      scope,
    );
  }

  static const _keyMaterialV2 = 'sync_key_material_v2';
  static const _keyLegacyDerived = 'sync_derived_key';
  static const _keyLegacySalt = 'sync_key_salt';

  Future<void> _eraseSyncSlots(
    DepartedSyncCleanup cleanup,
    Future<void> Function() clearMetadata,
  ) => cleanup.erase(
    _secureStorage,
    (step) => serializeSyncKeyMaterialMutation(_secureStorage, step),
    () async {
      await clearMetadata();
      checkSyncStorageDelete(_secureStorage);
      await _secureStorage.delete(_keyMaterialV2);
      checkSyncStorageDelete(_secureStorage);
      await _secureStorage.delete(_keyLegacyDerived);
      checkSyncStorageDelete(_secureStorage);
      await _secureStorage.delete(_keyLegacySalt);
    },
  );

  Future<void> _clearDepartingKey({bool Function()? isCurrent}) async {
    await serializeSyncKeyMaterialMutation(_secureStorage, () async {
      for (final key in [
        'sync_key_material_v2',
        'sync_derived_key',
        'sync_key_salt',
      ]) {
        _requireReplacementCurrent();
        if (!(isCurrent?.call() ?? true)) throw const _StaleAuthReplacement();
        await _secureStorage.delete(key);
      }
    });
  }

  /// Clear sync metadata in this service's immutable storage namespace.
  Future<void> _clearLocalSyncData({bool Function()? isCurrent}) async {
    final joined = checkSyncStorageDelete(_secureStorage);
    bool current() => isCurrent?.call() ?? true;

    Future<void> clear() => _clearJoinedSyncMetadata(isCurrent: current);

    if (joined) return clear(); // Explicit cleanup already holds the namespace.
    await serializeSyncKeyMaterialMutation(_secureStorage, clear);
  }

  void _requireSyncCleanupCurrent(bool Function() isCurrent) {
    if (checkSyncStorageDelete(_secureStorage)) return;
    _requireReplacementCurrent();
    if (!isCurrent()) throw const _StaleAuthReplacement();
  }

  Future<void> _clearJoinedSyncMetadata({
    required bool Function() isCurrent,
    Future<void> Function()? checkSnapshot,
  }) async {
    void check() => _requireSyncCleanupCurrent(isCurrent);

    for (final key in [
      _keySyncEnabled,
      _keyEncryptionSalt,
      _keyPendingEncryptionIdentity,
    ]) {
      check();
      if (checkSnapshot != null) await checkSnapshot();
      check();
      // The scoped backend veto excludes the existing departure permit check
      // itself, which SecureStorageService evaluates first.
      final departed = checkSyncStorageDelete(_secureStorage);
      await withSyncStorageDeleteVeto(_secureStorage, () {
        if (departed) return;
        _requireReplacementCurrent();
        if (!isCurrent()) throw const _StaleAuthReplacement();
      }, () => _secureStorage.delete(key));
    }
    check();
  }

  Future<void> _clearDeletedAccountSyncData() async {
    await _clearLocalSyncData();
    await _syncPreferences.clearAttachmentSyncEnabled();
  }

  static const _keyResetGeneration = 'sync_reset_generation';
  static const _keyPendingRemoteWipe = 'sync_pending_remote_wipe';

  /// Last error message for UI feedback
  String? _lastError;
  String? get lastError => _lastError;
  Future<({int generation, String nonce, bool blobCleanupPending})?>
  _readPendingRemoteWipe() => _cloudAccountState.readPendingRemoteWipe();

  Future<bool> ownsPendingResetGeneration([int? generation]) =>
      _cloudAccountState.ownsPendingResetGeneration(generation);

  Future<void> _writePendingRemoteWipe({
    required int generation,
    required String nonce,
    required bool blobCleanupPending,
  }) => _cloudAccountState.writePendingRemoteWipe(
    generation: generation,
    nonce: nonce,
    blobCleanupPending: blobCleanupPending,
  );

  Future<bool> _completePendingBlobCleanup(
    String userId,
    ({int generation, String nonce, bool blobCleanupPending}) pending, {
    SyncAccountOperationAuthority? authority,
    Future<void> Function()? checkSnapshot,
  }) => _remoteDataWiper.completePendingBlobCleanup(
    userId,
    pending,
    authority: authority,
    checkSnapshot: checkSnapshot,
  );

  Future<int?> getStoredResetGeneration() =>
      _cloudAccountState.getStoredResetGeneration();

  Future<SyncCloudAccountState> getCloudAccountState({
    bool allowSameIdentityTransition = false,
  }) => _cloudAccountState.getCloudAccountState(
    allowSameIdentityTransition: allowSameIdentityTransition,
  );

  /// [getCloudAccountState] with the authority of the session it was read
  /// under; the caller closes that authority.
  Future<CloudAccountRead> readCloudAccountState({
    bool allowSameIdentityTransition = false,
  }) => _cloudAccountState.readCloudAccountState(
    allowSameIdentityTransition: allowSameIdentityTransition,
  );

  /// Verifies the active server generation before ordinary sync work.
  Future<bool> ensureCurrentResetGeneration({
    bool signOutOnMismatch = true,
    bool allowSameIdentityTransition = false,
  }) => _cloudAccountState.ensureCurrentResetGeneration(
    signOutOnMismatch: signOutOnMismatch,
    allowSameIdentityTransition: allowSameIdentityTransition,
  );

  /// Reads a replacement identity without adopting its generation.
  Future<SyncGenerationReauthenticationIdentity>
  readGenerationReauthenticationIdentity() =>
      _cloudAccountState.readGenerationReauthenticationIdentity();

  /// Adopts a previously verified replacement identity after cloud-wins.
  ///
  /// The profile and local starting generation are rechecked so a second reset
  /// cannot be silently accepted while the choice dialog is open.
  Future<void> adoptGenerationReauthenticationIdentity(
    SyncGenerationReauthenticationIdentity identity,
  ) => _adoptReconciliationIdentity(identity, resumingMaintenance: false);

  SyncGenerationMaintenanceAuthority captureGenerationMaintenanceAuthority() {
    _ownershipGuard.requireOwnedAuthenticatedPartition();
    return SyncGenerationMaintenanceAuthority._(_supabase);
  }

  /// Replays only the durable user choice owned by closed-partition maintenance.
  /// A partially completed secure-store phase may already carry the target.
  /// Revalidates the recorded cloud choice while the controller owns the
  /// drained graph, before any destructive discard or local adoption.
  Future<void> validateGenerationReconciliationIdentity(
    SyncGenerationReauthenticationIdentity identity,
  ) => _adoptReconciliationIdentity(
    identity,
    resumingMaintenance: true,
    validateOnly: true,
  );

  Future<void> resumeGenerationReconciliationIdentity(
    SyncGenerationReauthenticationIdentity identity,
  ) => _adoptReconciliationIdentity(identity, resumingMaintenance: true);

  /// Reads the authoritative salt without adopting a replacement identity.
  Future<Uint8List?> getStoredSalt() =>
      _encryptionIdentityStore.getStoredSalt();

  /// Captures the exact journal and reset revision before key derivation.
  Future<SyncEncryptionIdentityOperation>
  captureEncryptionIdentityOperation() =>
      _encryptionIdentityStore.captureOperation(_AuthSessionEvidence(this));

  /// Atomically persists the encryption salt and passphrase verifier.
  Future<String?> storeEncryptionIdentity({
    required Uint8List salt,
    required String verifierCiphertext,
    required String verifierNonce,
    SyncEncryptionIdentityOperation? operation,
  }) async {
    if (operation == null && currentUser == null) {
      const error = 'Cannot store encryption identity - not logged in';
      AppLogger.instance.event(
        LogEvents.syncEncryptionIdentityBlocked,
        fields: {'reason': LogValue.token('not_authenticated')},
      );
      _lastError = error;
      return error;
    }
    final captured = operation ?? await captureEncryptionIdentityOperation();
    try {
      return await _encryptionIdentityStore.storeEncryptionIdentity(
        operation: captured,
        salt: salt,
        verifierCiphertext: verifierCiphertext,
        verifierNonce: verifierNonce,
      );
    } finally {
      if (operation == null) await captured.close();
    }
  }

  Future<({Uint8List salt, String verifierCiphertext, String verifierNonce})?>
  getPendingEncryptionIdentity({SyncEncryptionIdentityOperation? operation}) =>
      _encryptionIdentityStore.getPendingEncryptionIdentity(
        operation: operation,
      );

  Future<String?> retryPendingEncryptionIdentity({
    SyncEncryptionIdentityOperation? operation,
  }) async {
    if (operation == null && currentUser == null) {
      return 'Cannot retry encryption identity - not logged in';
    }
    final captured = operation ?? await captureEncryptionIdentityOperation();
    try {
      return await _encryptionIdentityStore.retryPendingEncryptionIdentity(
        captured,
      );
    } finally {
      if (operation == null) await captured.close();
    }
  }

  /// Persist the passphrase verifier on the user's profile.
  Future<String?> storeVerifier({
    required String ciphertext,
    required String nonce,
  }) => _encryptionIdentityStore.storeVerifier(
    ciphertext: ciphertext,
    nonce: nonce,
  );

  /// Read the passphrase verifier from the user's profile, if present.
  Future<({String ciphertext, String nonce})?> getVerifier() =>
      _encryptionIdentityStore.getVerifier();

  /// Exact device consent for unlock resolution and diagnostics, without a guard.
  Future<String?> readSyncEnabledRaw() => _syncPreferences.readSyncEnabledRaw();

  /// Check if sync is enabled for this device
  Future<bool> isSyncEnabled() => _syncPreferences.isSyncEnabled();

  /// Set device sync consent. For account-reset activation, [ownRollback]
  /// receives the compensation that restores prior consent if activation fails.
  Future<void> setSyncEnabled(
    bool enabled, {
    void Function(Future<void> Function())? ownRollback,
  }) {
    if (ownRollback == null) return _syncPreferences.setSyncEnabled(enabled);
    if (!enabled) throw ArgumentError.value(enabled, 'enabled');
    return _syncPreferences.enableForResetActivation(ownRollback);
  }

  /// Get attachment sync enabled state (per-device setting)
  Future<bool> getAttachmentSyncEnabled() =>
      _syncPreferences.getAttachmentSyncEnabled();

  /// Set attachment sync enabled state (per-device setting)
  Future<void> setAttachmentSyncEnabled(bool enabled) =>
      _syncPreferences.setAttachmentSyncEnabled(enabled);

  /// Mark sync as ready (authenticated + encryption set up)
  void markReady() {
    _updateState(SyncAuthState.ready);
  }

  /// Keep the authenticated session but revoke sync-ready state.
  void markEncryptionNotReady() {
    _updateState(
      currentUser == null
          ? SyncAuthState.unauthenticated
          : SyncAuthState.authenticated,
    );
  }

  /// Sends a reset request, preserving typed errors so the UI can explain retry
  /// without claiming an unconfirmed email was sent.
  Future<bool> sendPasswordResetEmail(String email) async {
    if (_ownedAuthCallbacks != null || _authCallbackStorage != null) {
      return _sendOwnedPasswordResetEmail(email);
    }
    if (_useLoopbackAuth) {
      _missingLinuxCallbackOwner();
      return false;
    }
    try {
      await _supabase.auth.resetPasswordForEmail(
        email,
        redirectTo: DeepLinkService.passwordResetCallbackUrl,
      );
      return true;
      // log-hygiene: ignore _reportPasswordResetFailure emits a categorical structured reset outcome.
    } catch (error, stackTrace) {
      _reportPasswordResetFailure('send_request', error);
      _throwActionablePasswordResetFailure(error, stackTrace);
      return false;
    }
  }

  /// Dispatches or resumes a fresh reset. The owner must fence sync transfers
  /// before calling this entry. The released UI remains paused.
  Future<SyncResetDispatchResult> dispatchFreshReset() =>
      _remoteDataWiper.dispatchFreshReset();

  /// Wipe all user sync data from the server
  ///
  /// WARNING: This is irreversible! All synced data will be permanently deleted:
  /// - All conversations and their encrypted content
  /// - All messages and their encrypted content
  /// - All attachments
  /// - User encryption salt (will need new passphrase on re-setup)
  ///
  /// The user's account remains intact, but all sync data is removed.
  /// This is useful for:
  /// - Privacy: completely remove all data from server
  /// - Fresh start: clear everything and start syncing from scratch
  /// - Account cleanup: before deleting account
  Future<WipeRemoteResult> wipeAllRemoteData({
    bool forIdentityReset = false,
    String? expectedUserId,
  }) => _remoteDataWiper.wipeAllRemoteData(
    forIdentityReset: forIdentityReset,
    expectedUserId: expectedUserId,
  );

  // ============================================================
  // Cloud Data & Retry Limit Methods
  // ============================================================

  /// Checks for active cloud conversations.
  Future<bool> hasCloudData() => inventory.hasCloudData(
    supabase: _supabase,
    currentUser: () => currentUser,
    ownershipGuard: _ownershipGuard,
    ensureCurrentResetGeneration: ensureCurrentResetGeneration,
  );

  /// Checks all remote sync tables, including tombstones, and profile content.
  Future<bool> hasAnyRemoteSyncRows() => inventory.hasAnyRemoteSyncRows(
    supabase: _supabase,
    currentUser: () => currentUser,
    ownershipGuard: _ownershipGuard,
    ensureCurrentResetGeneration: ensureCurrentResetGeneration,
    boundedAuthRead: _boundedAuthRead,
    readBudget: () => _policyBudget(_timeouts.read, _fastInventoryCeiling),
    diagnosticLogger: _diagnosticLogger,
  );

  /// Check whether the active cloud profile is valid.
  Future<bool> isCloudAccountValid() =>
      _cloudAccountState.isCloudAccountValid();

  /// Clears local sync state and logs out after an authoritative cloud wipe.
  /// With [authority] from [readCloudAccountState], only the session that
  /// read the wipe is signed out; a changed session is refused with
  /// [SyncAuthContextChanged].
  Future<void> handleCloudAccountWiped({
    SyncAccountOperationAuthority? authority,
  }) => _cloudAccountState.handleCloudAccountWiped(authority: authority);

  Future<void> _handleCloudAccountWipedWithinTransition({
    CloudAccountEvidence? evidence,
  }) => _cloudAccountState.handleCloudAccountWipedWithinTransition(
    evidence: evidence,
  );

  Future<CloudDataStats> getCloudDataStats() =>
      _cloudAccountState.getCloudDataStats();

  /// Registers this session's capability and reads the server rollout gate.
  Future<bool> isArgon2idSyncWriteEnabled() =>
      _ciphertextMigrationGate.isArgon2idSyncWriteEnabled();

  /// Registers this authenticated session before protected sync reads.
  Future<bool> bootstrapCiphertextSession() =>
      _ciphertextMigrationGate.bootstrapCiphertextSession();

  /// Acquires or resumes this session's account-scoped ciphertext migration.
  Future<SyncCiphertextMigrationDisposition>
  beginArgon2idSyncCiphertextMigration() =>
      _ciphertextMigrationGate.beginArgon2idSyncCiphertextMigration();

  /// Acquires or resumes the independent account-scoped AAD/v3 migration.
  Future<SyncCiphertextMigrationDisposition>
  beginAadSyncCiphertextMigration() =>
      _ciphertextMigrationGate.beginAadSyncCiphertextMigration();

  /// Atomically replaces profile ciphertext and advances the server epoch.
  Future<void> completeArgon2idSyncCiphertextMigration({
    required String verifierCiphertext,
    required String verifierNonce,
    required Map<String, dynamic> profileCiphertexts,
    required String profileUpdatedAt,
    required int legacyBlobCount,
  }) => _ciphertextMigrationGate.completeArgon2idSyncCiphertextMigration(
    verifierCiphertext: verifierCiphertext,
    verifierNonce: verifierNonce,
    profileCiphertexts: profileCiphertexts,
    profileUpdatedAt: profileUpdatedAt,
    legacyBlobCount: legacyBlobCount,
  );

  /// Atomically replaces every profile ciphertext and commits epoch 3.
  Future<void> completeAadSyncCiphertextMigration({
    required String verifierCiphertext,
    required String verifierNonce,
    required Map<String, dynamic> profileCiphertexts,
    required String profileUpdatedAt,
    required int legacyBlobCount,
  }) => _ciphertextMigrationGate.completeAadSyncCiphertextMigration(
    verifierCiphertext: verifierCiphertext,
    verifierNonce: verifierNonce,
    profileCiphertexts: profileCiphertexts,
    profileUpdatedAt: profileUpdatedAt,
    legacyBlobCount: legacyBlobCount,
  );

  /// Maximum allowed failed decryption attempts before lockout
  static const int maxDecryptionAttempts =
      DecryptionLockout.maxDecryptionAttempts;

  /// Get the current number of failed decryption attempts
  Future<int> getFailedDecryptionAttempts() =>
      _decryptionLockout.getFailedDecryptionAttempts();

  /// Increment failed decryption attempts counter.
  /// Returns the server-clamped count.
  Future<int> incrementFailedDecryptionAttempts() =>
      _decryptionLockout.incrementFailedDecryptionAttempts();

  /// Reset failed decryption attempts counter (call after successful decryption)
  Future<void> resetFailedDecryptionAttempts() =>
      _decryptionLockout.resetFailedDecryptionAttempts();

  /// Check if user is locked out from decryption attempts
  Future<bool> isLockedOut() => _decryptionLockout.isLockedOut();

  /// Dispose resources.
  ///
  /// Cancels the Supabase auth-state subscription BEFORE closing the
  /// outgoing controller so a late upstream event can't land on a closed
  /// sink (which would throw StateError). Safe to call multiple times.
  Future<void> dispose() async {
    _disposed = true;
    final replacement = _activeReplacement;
    if (replacement != null && !replacement.inPartitionCutover) {
      replacement.cancel();
    }
    _deviceSessionMonitor.dispose();
    if (replacement != null &&
        replacement.ownsCallback &&
        !replacement.inPartitionCutover) {
      await replacement._settlement.future;
    }
    await _authStateSub?.cancel();
    _authStateSub = null;
    await _authStateController.close();
  }
}

/// Statistics about cloud sync data
class CloudDataStats {
  final int conversationCount;
  final int messageCount;

  CloudDataStats({required this.conversationCount, required this.messageCount});

  bool get hasData => conversationCount > 0 || messageCount > 0;
}

/// Result of wiping remote sync data
class WipeRemoteResult {
  final bool success;
  final String? error;
  final String? errorCode;
  final bool outcomeUnknown;
  final int conversationsDeleted;
  final int messagesDeleted;
  final int attachmentsDeleted;

  WipeRemoteResult({
    required this.success,
    this.error,
    this.errorCode,
    this.outcomeUnknown = false,
    this.conversationsDeleted = 0,
    this.messagesDeleted = 0,
    this.attachmentsDeleted = 0,
  });
}

/// Root-owned auth continuation, independent of partition work admission.
final class _AuthReplacementOperation implements SyncSignInOperation {
  _AuthReplacementOperation(this.owner, this.lease, {required this.readSession})
    : _initialSession = readSession();

  final SyncAuthService owner;
  final AuthAccountReplacementLease lease;
  final Session? Function() readSession;
  final Session? _initialSession;
  @override
  final clock = Stopwatch()..start();
  Session? _session;
  Session? _providerCandidate;
  bool _providerResponsePending = false;
  bool _bound = false;
  bool _cancelled = false;
  final _cancellation = Completer<void>();
  @override
  Future<void> get cancellation => _cancellation.future;
  final _settlement = Completer<void>();
  bool _expectingSignedOut = false;
  bool inPartitionCutover = false;
  bool ownsCallback = false;
  bool partitionCutoverAttempted = false;
  bool Function()? callbackFence;
  bool _foreignCallbackSession = false;
  bool _ownedRollbackStarted = false;
  bool _ownedRollbackProved = false;
  bool ownedCallbackEffectsJoined = false;
  bool ownedCallbackFailed = false;
  bool Function()? callbackOriginStateFence;
  final _ownedRemoteEffects = <Future<void>>{};

  Future<void> joinOwnedRemoteEffects() async {
    while (_ownedRemoteEffects.isNotEmpty) {
      await Future.wait(_ownedRemoteEffects.toList(growable: false));
    }
  }

  @override
  bool isCurrent() {
    if (_cancelled || !lease.isActive || callbackFence?.call() == false) {
      return false;
    }
    final current = readSession();
    if (!_bound) {
      return _same(current, _initialSession) ||
          (_providerResponsePending &&
              _providerCandidate != null &&
              _same(current, _providerCandidate));
    }
    return _same(current, _session);
  }

  void observe(AuthState state) {
    final incoming = state.session;
    // A deliberate rollback is a known transition under the original lease.
    // It does not revive adoption, nor erase any earlier foreign/ABA evidence.
    if (ownsCallback &&
        _ownedRollbackStarted &&
        !_foreignCallbackSession &&
        state.event != AuthChangeEvent.tokenRefreshed &&
        _same(incoming, _initialSession)) {
      cancel();
      return;
    }
    // Cancellation before token dispatch still observes ownership loss. A
    // later return to the original bytes cannot borrow loading-state cleanup.
    if (ownsCallback &&
        !_providerResponsePending &&
        !_same(incoming, _initialSession)) {
      _foreignCallbackSession = true;
      cancel();
    }
    if (ownsCallback && state.event == AuthChangeEvent.tokenRefreshed) {
      _foreignCallbackSession = true;
      cancel();
    }
    if (_cancelled) {
      // Cancellation retires adoption, but keeps evidence while a real owned
      // exchange settles. A foreign A-to-B-to-A cannot inherit rollback.
      if (ownsCallback && _providerResponsePending) {
        if (incoming != null && !_same(incoming, _initialSession)) {
          if (_providerCandidate != null &&
              !_same(incoming, _providerCandidate)) {
            _foreignCallbackSession = true;
          }
          _providerCandidate ??= incoming;
        } else if (incoming == null && _providerCandidate != null) {
          _foreignCallbackSession = true;
        }
      }
      return;
    }
    if (!_bound) {
      if (!_providerResponsePending) {
        if (!_same(incoming, _initialSession)) cancel();
      } else if (incoming != null) {
        if (_providerCandidate != null &&
            !_same(incoming, _providerCandidate)) {
          if (ownsCallback) _foreignCallbackSession = true;
          cancel();
        }
        _providerCandidate ??= incoming;
      } else {
        cancel();
      }
      return;
    }
    if (_expectingSignedOut && incoming == null) return;
    if (incoming?.user.id != _session?.user.id ||
        incoming?.accessToken != _session?.accessToken) {
      if (ownsCallback) _foreignCallbackSession = true;
      cancel();
    }
  }

  static bool _same(Session? a, Session? b) =>
      a?.user.id == b?.user.id && a?.accessToken == b?.accessToken;

  bool canPublishState() =>
      isCurrent() && (_bound || _same(readSession(), _initialSession));

  // UI settlement is separate from session adoption: a known joined refusal
  // can restore the original state after cancellation, but never grant auth.
  bool canSettleLoadingState() {
    if (owner._disposed || !lease.isActive) return false;
    if (canPublishState()) return true;
    if (!ownsCallback ||
        !ownedCallbackEffectsJoined ||
        _foreignCallbackSession ||
        callbackOriginStateFence?.call() == false ||
        !_same(readSession(), _initialSession)) {
      return false;
    }
    // No token/partition adoption was dispatched in the unbound branch. A
    // dispatched candidate needs the explicit completed rollback proof and
    // its original partition fence, never a same-user comparison alone.
    // A joined failed callback may show an error while its claimed journal
    // remains quarantined. This grants no session or authenticated-state proof.
    return ownedCallbackFailed ||
        (_ownedRollbackProved && callbackOriginStateFence?.call() == true) ||
        (!_providerResponsePending && !_bound);
  }

  /// Cancels only the wait before dispatching native UI. Future.any observes
  /// both results, including a late SDK failure after cancellation wins.
  /// Provider responses and destructive cutovers must settle under their lease.
  @override
  Future<void> awaitPrePromptInitialization(Future<void> initialization) async {
    if (!isCurrent()) cancel();
    await Future.any<void>([
      initialization,
      _cancellation.future.then((_) => throw const _StaleAuthReplacement()),
    ]);
    if (!isCurrent()) throw const _StaleAuthReplacement();
  }

  @override
  void beginProviderResponse() {
    if (!isCurrent()) throw const _StaleAuthReplacement();
    _providerResponsePending = true;
  }

  @override
  void expectSignedOut() => _expectingSignedOut = true;

  @override
  void bindSession(Session session) {
    if (_bound ||
        _cancelled ||
        !lease.isActive ||
        callbackFence?.call() == false ||
        _foreignCallbackSession ||
        (ownsCallback &&
            jsonEncode(readSession()?.toJson()) !=
                jsonEncode(session.toJson())) ||
        (_providerCandidate != null && !_same(session, _providerCandidate))) {
      throw const _StaleAuthReplacement();
    }
    _bound = true;
    _session = session;
  }

  @override
  void bindSignedOut(Session departing) {
    if (_session?.accessToken != departing.accessToken ||
        readSession() != null) {
      throw const _StaleAuthReplacement();
    }
    _session = null;
    _expectingSignedOut = false;
  }

  @override
  void cancel() {
    _cancelled = true;
    if (!_cancellation.isCompleted) _cancellation.complete();
  }
}

/// Shared type identity for the account-state collaborator's existing fences.
typedef CloudAccountStaleReplacement = _StaleAuthReplacement;

final class _StaleAuthReplacement extends SyncAuthContextChanged {
  const _StaleAuthReplacement();
}

/// Anonymous setup lost its captured session before an auth dispatch.
final class AuthAnonymousSetupContextChanged implements Exception {
  const AuthAnonymousSetupContextChanged();

  @override
  String toString() => 'Anonymous setup context changed';
}

/// Opaque read authority; no session, credential, or token leaves the facade.
final class AuthAnonymousSetupAuthority {
  AuthAnonymousSetupAuthority._(this._evidence);
  final _AuthSessionEvidence _evidence;
  bool _closed = false;
  Future<void>? _closing;

  /// Safe after service disposal, permanent auth-event invalidation, or close.
  bool get isCurrent => !_closed && _evidence.isCurrent();

  /// Refuses setup before it can dispatch auth under obsolete session intent.
  void requireCurrent() {
    if (!isCurrent) throw const AuthAnonymousSetupContextChanged();
  }

  /// Releases this listener once. Dispatched effects stay with auth replacement.
  Future<void> close() {
    _closed = true;
    return _closing ??= _evidence.close();
  }
}

/// Queued account authority. A mismatching auth event retires it permanently.
abstract interface class SyncAccountOperationAuthority {
  bool isCurrent();
  void requireCurrent();
  Future<void> close();
}

/// A cloud account state together with the session it was read under.
final class CloudAccountRead {
  const CloudAccountRead(this.state, this.authority);

  final SyncCloudAccountState state;

  /// Current only while the session that produced [state] is. Whoever
  /// receives the read closes it.
  final SyncAccountOperationAuthority authority;
}

CaptureMalformedIdentity captureMalformedIdentity(SyncAuthService auth) =>
    auth._encryptionIdentityStore.captureMalformedPendingIdentity;

final class _AuthSessionEvidence extends AuthSessionEvidence
    implements CloudAccountEvidence {
  _AuthSessionEvidence(this._owner, {this.attachmentOperation})
    : super(
        session: _owner._supabase.auth.currentSession,
        authEvents: _owner._supabase.auth.onAuthStateChange,
        isDisposed: () => _owner._disposed,
      ) {
    final (:events, :onData, :onError, :attach, match: _, current: _) =
        currentSessionMatcher;
    // log-hygiene: ignore AuthSessionEvidence reports the observation failure.
    attach(events.listen(onData, onError: onError));
  }

  final SyncAuthService _owner;
  AttachmentSyncOperation? attachmentOperation;

  @override
  bool isCurrent() {
    final match = currentSessionMatcher.match();
    return attachmentOperation?.isCurrent != false &&
        match != null &&
        match(_owner._supabase.auth.currentSession);
  }

  @override
  bool isSessionCurrent() {
    final match = currentSessionMatcher.match();
    return match != null && match(_owner._supabase.auth.currentSession);
  }

  @override
  void requireCurrent() {
    if (!isCurrent()) throw const _StaleAuthReplacement();
  }
}
