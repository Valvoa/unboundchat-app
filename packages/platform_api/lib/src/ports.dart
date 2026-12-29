// SPDX-License-Identifier: MIT
import 'result.dart';
import 'google_sign_in.dart';

/// A storefront entry; opaque ids must be passed back unchanged.
final class PurchaseProduct {
  /// Describes a vendor-free catalog item.
  const PurchaseProduct({
    required this.id,
    required this.title,
    required this.price,
  });

  /// Opaque purchase selection id, scoped to the current catalog.
  final String id;

  /// Store-localized title, for display only.
  final String title;

  /// Store-localized price, for display only.
  final String price;
}

/// A store entitlement snapshot; this never grants hosted spending rights.
final class EntitlementSnapshot {
  /// Copies the active entitlement identifiers.
  EntitlementSnapshot(Iterable<String> activeIds)
    : activeIds = Set.unmodifiable(activeIds);

  /// Store-defined ids. The host reconciles them with its account generation.
  final Set<String> activeIds;
}

/// Store billing, separate from local features and hosted service authority.
abstract interface class PurchasesPort {
  /// Whether billing UI belongs in this distribution.
  bool get supported;

  /// Configures the store for the current account before any other operation.
  Future<PlatformResult<void>> initialize({
    required String apiKey,
    required String accountId,
  });

  /// Fetches the current offering without exposing SDK product objects.
  Future<PlatformResult<List<PurchaseProduct>>> catalog();

  /// Buys a selection from the current catalog.
  Future<PlatformResult<EntitlementSnapshot>> purchase(String productId);

  /// Restores store transactions; does not imply hosted service access.
  Future<PlatformResult<EntitlementSnapshot>> restore();

  /// Clears the departed account and catalog before joining store logout.
  Future<PlatformResult<void>> disconnect();
}

/// Reads store rights independently of local capability policy.
abstract interface class EntitlementPort {
  /// Whether this distribution has store entitlements.
  bool get supported;

  /// Reads rights for the account configured on [PurchasesPort].
  Future<PlatformResult<EntitlementSnapshot>> current();
}

/// Store update state, independent of the Play plugin's enums.
final class StoreUpdate {
  /// Describes an available update and permitted installation flows.
  const StoreUpdate({
    required this.available,
    required this.flexibleAllowed,
    required this.immediateAllowed,
    required this.downloaded,
    this.versionCode,
    this.priority = 0,
    this.inProgress = false,
    this.availabilityKnown = true,
    this.operationStatusKnown = true,
    this.lease,
    this.operation,
  });

  /// Whether a newer version is available.
  final bool available;

  /// Whether the store permits background download.
  final bool flexibleAllowed;

  /// Whether the store permits foreground installation.
  final bool immediateAllowed;

  /// Whether a prior flexible download is ready to install.
  final bool downloaded;

  /// Available store build code, when known.
  final int? versionCode;

  /// Store urgency; high-priority updates use the foreground flow.
  final int priority;

  /// Whether a developer-triggered installation must be resumed.
  final bool inProgress;

  /// False means the store could not establish availability.
  final bool availabilityKnown;

  /// Whether the snapshot confirmed the device work attached to this check.
  final bool operationStatusKnown;

  /// Single-use native selection for this specific SDK response.
  final String? lease;

  /// Device work observed alongside the available selection.
  final StoreUpdateOperation? operation;
}

/// The state of app-owned or adopted device work.
enum StoreUpdatePhase {
  consentPending,
  downloading,
  immediate,
  downloaded,
  completing,
  installing,
  installed,
  declined,
  failed,
}

/// An operation survives caller deadlines and foreground host replacement.
final class StoreUpdateOperation {
  /// Connects device work to subsequent status and mutation commands.
  const StoreUpdateOperation({
    required this.id,
    required this.immediate,
    required this.phase,
    this.versionCode,
    this.completionAttempt = 0,
    this.completionFailed = false,
  });

  /// Content-free native operation identifier.
  final String id;

  /// Whether this operation owns an immediate Play flow.
  final bool immediate;

  /// Last authoritative operation state.
  final StoreUpdatePhase phase;

  /// Target build observed by Play.
  final int? versionCode;

  /// Native Restart attempt number for this operation.
  final int completionAttempt;

  /// The current Restart attempt settled with a definitive failure.
  final bool completionFailed;
}

/// A completed native flow result, separate from an uncertain transport error.
enum StoreUpdateOutcome {
  /// The requested flow completed successfully.
  success,

  /// The user declined the store's prompt.
  declined,

  /// The store explicitly reported a failed flow.
  failed,
}

/// Store-owned update UI; unsupported distributions make no Play requests.
abstract interface class UpdatePort {
  /// Whether the host should offer an in-app store update.
  bool get supported;

  /// Checks store state before starting a flow.
  Future<PlatformResult<StoreUpdate>> check();

  /// Starts the store's foreground or flexible flow.
  Future<PlatformResult<StoreUpdateOutcome>> start({required bool immediate});

  /// Completes an already downloaded flexible update.
  Future<PlatformResult<void>> complete();
}

/// Outcome of reading Play status, with any process-owned work still known.
final class StoreUpdateReconciliation {
  /// [status] describes the read, independently of the cached [operation].
  const StoreUpdateReconciliation({required this.status, this.operation});

  /// Outcome of the source read.
  final PlatformStatus status;

  /// Cached or freshly confirmed native work, if known.
  final StoreUpdateOperation? operation;
}

/// Lease-based update commands supported by the Play distribution.
abstract interface class LeasedUpdatePort implements UpdatePort {
  /// Consumes [lease] and starts the selected consent flow.
  Future<PlatformResult<StoreUpdateOperation>> launch(
    String lease, {
    required bool immediate,
  });

  /// Reads explicit device status or continues the named immediate operation.
  Future<PlatformResult<StoreUpdateReconciliation>> reconcile({
    String? continuation,
  });

  /// Requests completion of the specified downloaded operation.
  Future<PlatformResult<StoreUpdateOperation>> restart(String operation);

  /// Waits for a bounded change to a flexible download.
  Future<PlatformResult<StoreUpdateOperation?>> observe(String operation);
}

/// Google account identity and short-lived token; never log these fields.
final class GoogleIdentity {
  /// Holds the SDK-free authentication result.
  const GoogleIdentity({required this.id, required this.email, this.idToken});

  /// Provider account identifier used for ownership checks.
  final String id;

  /// Account email for account UI, never telemetry.
  final String email;

  /// Short-lived identity token, for immediate authentication only.
  final String? idToken;
}

/// Optional native Google authentication. Browser OAuth is a separate policy.
abstract interface class GoogleAuthPort {
  /// Native calls for the host's existing account and authorization owners.
  GoogleSignInPort get native;

  /// Whether native Google UI should be shown.
  bool get supported;

  /// Initializes the singleton once using deployment-owned client ids.
  Future<PlatformResult<void>> initialize({
    String? clientId,
    String? serverClientId,
  });

  /// Prompts for an account; cancellation is distinct from failure.
  Future<PlatformResult<GoogleIdentity>> authenticate();

  /// Tries a saved provider session without prompting; null means signed out.
  Future<PlatformResult<GoogleIdentity?>> restore();

  /// Authorizes scopes only for the exact expected signed-in account.
  Future<PlatformResult<String>> accessToken({
    required String expectedAccountId,
    required List<String> scopes,
    required bool promptIfNecessary,
  });

  /// Revokes provider authorization and clears retained identity.
  Future<PlatformResult<void>> disconnect();
}

/// Push transport namespace. An installation id is not a legacy FCM token.
enum PushProvider {
  /// Firebase Installation ID used by the existing Play gateway contract.
  firebaseInstallation,

  /// Native Apple push token.
  apns,

  /// FOSS distributor endpoint and WebPush keys, encoded as a private credential.
  unifiedPush,
}

/// Private delivery credential. Never log or put it in diagnostics.
final class PushRegistration {
  /// Holds a credential in its explicit transport namespace.
  const PushRegistration({required this.provider, required this.credential});

  /// The transport that interprets the credential.
  final PushProvider provider;

  /// Opaque token, installation id or endpoint; never human-readable content.
  final String credential;
}

/// Token acquisition only; the host owns gateway registration and revocation.
abstract interface class PushPort {
  /// Whether a native receiver is available in this distribution/platform.
  bool get supported;

  /// Reads a private delivery credential, or explicitly reports unavailable.
  Future<PlatformResult<PushRegistration>> current();

  /// Emits rotation/unregistration outcomes. The host retains account fences.
  Stream<PlatformResult<PushRegistration>> get changes;
}

/// Push transports with an explicit, account-fenced departure operation.
abstract interface class PushLifecyclePort implements PushPort {
  /// Supplies translated setup guidance from the visible host.
  void setUnavailableMessage(String message);

  /// Stops reception before the next account can acquire a registration.
  Future<void> disconnect();
}
