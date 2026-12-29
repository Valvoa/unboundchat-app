// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const authBrowserFallbackDegraded = LogEvent(
  LogSubsystem.auth,
  'browser_fallback',
  LogOutcome.degraded,
  category: LogCategory.auth,
);
const authBrowserFallbackObserved = LogEvent(
  LogSubsystem.auth,
  'browser_fallback',
  LogOutcome.observed,
  category: LogCategory.auth,
);
const authBrowserFallbackCopyOk = LogEvent(
  LogSubsystem.auth,
  'browser_fallback_copy',
  LogOutcome.ok,
  category: LogCategory.auth,
);
const authBrowserFallbackCopyFailed = LogEvent(
  LogSubsystem.auth,
  'browser_fallback_copy',
  LogOutcome.failed,
  category: LogCategory.auth,
);

const authGoogleSignInDegraded = LogEvent(
  LogSubsystem.auth,
  'google_sign_in',
  LogOutcome.degraded,
  category: LogCategory.auth,
);
const authGoogleSignInBlocked = LogEvent(
  LogSubsystem.auth,
  'google_sign_in',
  LogOutcome.blocked,
  category: LogCategory.auth,
);
const authConnectorActionStarted = LogEvent(
  LogSubsystem.auth,
  'connector_action',
  LogOutcome.started,
  category: LogCategory.auth,
);
const authConnectorActionOk = LogEvent(
  LogSubsystem.auth,
  'connector_action',
  LogOutcome.ok,
  category: LogCategory.auth,
);
const authConnectorActionCancelled = LogEvent(
  LogSubsystem.auth,
  'connector_action',
  LogOutcome.cancelled,
  category: LogCategory.auth,
);
const authConnectorActionFailed = LogEvent(
  LogSubsystem.auth,
  'connector_action',
  LogOutcome.failed,
  category: LogCategory.auth,
);
const authSignOutFailed = LogEvent(
  LogSubsystem.auth,
  'sign_out',
  LogOutcome.failed,
  category: LogCategory.auth,
);
const authChatGptOperationFailed = LogEvent(
  LogSubsystem.auth,
  'chatgpt_operation',
  LogOutcome.failed,
  category: LogCategory.auth,
);
const authGoogleSignInFailed = LogEvent(
  LogSubsystem.auth,
  'google_sign_in',
  LogOutcome.failed,
  category: LogCategory.auth,
);
const authGoogleSignInTimedOut = LogEvent(
  LogSubsystem.auth,
  'google_sign_in',
  LogOutcome.timedOut,
  category: LogCategory.auth,
);
const authGoogleSignInCancelled = LogEvent(
  LogSubsystem.auth,
  'google_sign_in',
  LogOutcome.cancelled,
  category: LogCategory.auth,
);
const authAppleSignInFailed = LogEvent(
  LogSubsystem.auth,
  'apple_sign_in',
  LogOutcome.failed,
  category: LogCategory.auth,
);
const authEmailAuthenticationTimedOut = LogEvent(
  LogSubsystem.auth,
  'email_authentication',
  LogOutcome.timedOut,
  category: LogCategory.auth,
);
const authEmailAuthenticationCancelled = LogEvent(
  LogSubsystem.auth,
  'email_authentication',
  LogOutcome.cancelled,
  category: LogCategory.auth,
);
const authEmailAuthenticationDegraded = LogEvent(
  LogSubsystem.auth,
  'email_authentication',
  LogOutcome.degraded,
  category: LogCategory.auth,
);
const authEmailAuthenticationBlocked = LogEvent(
  LogSubsystem.auth,
  'email_authentication',
  LogOutcome.blocked,
  category: LogCategory.auth,
);
const authEmailAuthenticationFailed = LogEvent(
  LogSubsystem.auth,
  'email_authentication',
  LogOutcome.failed,
  category: LogCategory.auth,
);
const authAnonymousAccountCreationTimedOut = LogEvent(
  LogSubsystem.auth,
  'anonymous_account_creation',
  LogOutcome.timedOut,
  category: LogCategory.auth,
);
const authAnonymousAccountCreationCancelled = LogEvent(
  LogSubsystem.auth,
  'anonymous_account_creation',
  LogOutcome.cancelled,
  category: LogCategory.auth,
);
const authAnonymousAccountCreationBlocked = LogEvent(
  LogSubsystem.auth,
  'anonymous_account_creation',
  LogOutcome.blocked,
  category: LogCategory.auth,
);
const authAnonymousAccountCreationDegraded = LogEvent(
  LogSubsystem.auth,
  'anonymous_account_creation',
  LogOutcome.degraded,
  category: LogCategory.auth,
);
const authAnonymousAccountCreationFailed = LogEvent(
  LogSubsystem.auth,
  'anonymous_account_creation',
  LogOutcome.failed,
  category: LogCategory.auth,
);
const authRecoveryPhraseAccountNotFound = LogEvent(
  LogSubsystem.auth,
  'recovery_phrase_account_lookup',
  LogOutcome.failed,
  category: LogCategory.auth,
);
const authAccountRecoveryFailed = LogEvent(
  LogSubsystem.auth,
  'account_recovery',
  LogOutcome.failed,
  category: LogCategory.auth,
);
const authBiometricAuthenticationFailed = LogEvent(
  LogSubsystem.auth,
  'biometric_authentication',
  LogOutcome.failed,
  category: LogCategory.auth,
);
const authAccountDeletionFailed = LogEvent(
  LogSubsystem.auth,
  'account_deletion',
  LogOutcome.failed,
  category: LogCategory.auth,
);
const authFreeTierDeviceIdDegraded = LogEvent(
  LogSubsystem.auth,
  'free_tier_device_id',
  LogOutcome.degraded,
  category: LogCategory.auth,
);
const authFreeTierDeviceIdFailed = LogEvent(
  LogSubsystem.auth,
  'free_tier_device_id',
  LogOutcome.failed,
  category: LogCategory.auth,
);
const authFreeTierAdmissionTrace = LogEvent(
  LogSubsystem.auth,
  'free_tier_admission',
  LogOutcome.trace,
  category: LogCategory.auth,
);
const authFreeTierAdmissionDegraded = LogEvent(
  LogSubsystem.auth,
  'free_tier_admission',
  LogOutcome.degraded,
  category: LogCategory.auth,
);
const authFreeTierAdmissionTimedOut = LogEvent(
  LogSubsystem.auth,
  'free_tier_admission',
  LogOutcome.timedOut,
  category: LogCategory.auth,
);
const authFreeTierStatusTrace = LogEvent(
  LogSubsystem.auth,
  'free_tier_status',
  LogOutcome.trace,
  category: LogCategory.auth,
);
const authFreeTierStatusFailed = LogEvent(
  LogSubsystem.auth,
  'free_tier_status',
  LogOutcome.failed,
  category: LogCategory.auth,
);
const authFreeTierStatusTimedOut = LogEvent(
  LogSubsystem.auth,
  'free_tier_status',
  LogOutcome.timedOut,
  category: LogCategory.auth,
);
const authFreeTierRetryDegraded = LogEvent(
  LogSubsystem.auth,
  'free_tier_retry',
  LogOutcome.degraded,
  category: LogCategory.auth,
);
const authFreeTierRetryStarted = LogEvent(
  LogSubsystem.auth,
  'free_tier_retry',
  LogOutcome.started,
  category: LogCategory.auth,
);
const authFreeTierModelsOk = LogEvent(
  LogSubsystem.auth,
  'free_tier_models',
  LogOutcome.ok,
  category: LogCategory.auth,
);
const authFreeTierModelsFailed = LogEvent(
  LogSubsystem.auth,
  'free_tier_models',
  LogOutcome.failed,
  category: LogCategory.auth,
);
const authRecoveryPhraseGenerationObserved = LogEvent(
  LogSubsystem.auth,
  'recovery_phrase_generation',
  LogOutcome.observed,
  category: LogCategory.auth,
);
const authRecoveryPhraseConfirmationObserved = LogEvent(
  LogSubsystem.auth,
  'recovery_phrase_confirmation',
  LogOutcome.observed,
  category: LogCategory.auth,
);
const authAnonymousCredentialsObserved = LogEvent(
  LogSubsystem.auth,
  'anonymous_credentials',
  LogOutcome.observed,
  category: LogCategory.auth,
);
const authAnonymousCredentialsTrace = LogEvent(
  LogSubsystem.auth,
  'anonymous_credentials',
  LogOutcome.trace,
  category: LogCategory.auth,
);
const authAnonymousCredentialsFailed = LogEvent(
  LogSubsystem.auth,
  'anonymous_credentials',
  LogOutcome.failed,
  category: LogCategory.auth,
);
const authAnonymousCreationStateObserved = LogEvent(
  LogSubsystem.auth,
  'anonymous_creation_state',
  LogOutcome.observed,
  category: LogCategory.auth,
);
const authApiProviderConfigurationObserved = LogEvent(
  LogSubsystem.auth,
  'api_provider_configuration',
  LogOutcome.observed,
  category: LogCategory.auth,
);
const authApiProviderConfigurationTrace = LogEvent(
  LogSubsystem.auth,
  'api_provider_configuration',
  LogOutcome.trace,
  category: LogCategory.auth,
);
const authSessionRecoveryDegraded = LogEvent(
  LogSubsystem.auth,
  'session_recovery',
  LogOutcome.degraded,
  category: LogCategory.general,
);
const authSessionRecoveryBlocked = LogEvent(
  LogSubsystem.auth,
  'session_recovery',
  LogOutcome.blocked,
  category: LogCategory.general,
);
const authAnonymousConfirmationBlocked = LogEvent(
  LogSubsystem.auth,
  'anonymous_confirmation',
  LogOutcome.blocked,
  category: LogCategory.auth,
);

/// Every event declared in this library, in declaration order.
const authEvents = <LogEvent>[
  authBrowserFallbackDegraded,
  authBrowserFallbackObserved,
  authBrowserFallbackCopyOk,
  authBrowserFallbackCopyFailed,
  authGoogleSignInDegraded,
  authGoogleSignInBlocked,

  authConnectorActionStarted,
  authConnectorActionOk,
  authConnectorActionCancelled,
  authConnectorActionFailed,
  authSignOutFailed,
  authChatGptOperationFailed,
  authGoogleSignInFailed,
  authGoogleSignInTimedOut,
  authGoogleSignInCancelled,
  authAppleSignInFailed,
  authEmailAuthenticationTimedOut,
  authEmailAuthenticationCancelled,
  authEmailAuthenticationDegraded,
  authEmailAuthenticationBlocked,
  authEmailAuthenticationFailed,
  authAnonymousAccountCreationTimedOut,
  authAnonymousAccountCreationCancelled,
  authAnonymousAccountCreationBlocked,
  authAnonymousAccountCreationDegraded,
  authAnonymousAccountCreationFailed,
  authRecoveryPhraseAccountNotFound,
  authAccountRecoveryFailed,
  authBiometricAuthenticationFailed,
  authAccountDeletionFailed,
  authFreeTierDeviceIdDegraded,
  authFreeTierDeviceIdFailed,
  authFreeTierAdmissionTrace,
  authFreeTierAdmissionDegraded,
  authFreeTierAdmissionTimedOut,
  authFreeTierStatusTrace,
  authFreeTierStatusFailed,
  authFreeTierStatusTimedOut,
  authFreeTierRetryDegraded,
  authFreeTierRetryStarted,
  authFreeTierModelsOk,
  authFreeTierModelsFailed,
  authRecoveryPhraseGenerationObserved,
  authRecoveryPhraseConfirmationObserved,
  authAnonymousCredentialsObserved,
  authAnonymousCredentialsTrace,
  authAnonymousCredentialsFailed,
  authAnonymousCreationStateObserved,
  authApiProviderConfigurationObserved,
  authApiProviderConfigurationTrace,
  authSessionRecoveryDegraded,
  authSessionRecoveryBlocked,
  authAnonymousConfirmationBlocked,
];
