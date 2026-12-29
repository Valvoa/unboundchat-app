// SPDX-License-Identifier: MIT
import '../../core/errors/exceptions.dart';
import '../logging/failure_diagnosis.dart';
import '../logging/log_fields.dart';

/// Only provider or relay codes determine a known rejection. Timeouts stay unknown.
enum ByocFailure {
  invalidToken,
  permissionMissing,
  insufficientQuota,
  agentLimitReached,
  locationUnavailable,
  rateLimited,
  unknown,
  confirmationRequired,
  stateConflict,
}

/// Fixed refusal sub-codes distinguish local fences without logging inputs.
enum ByocConflict {
  bootstrapMissing('bootstrap_missing', AppErrorCode.byocBootstrapMissing),
  bootstrapProfileInvalid(
    'bootstrap_profile_invalid',
    AppErrorCode.byocBootstrapProfileInvalid,
  ),
  bootstrapRetiredAfterGrant(
    'bootstrap_retired_after_grant',
    AppErrorCode.byocBootstrapRetiredAfterGrant,
  ),
  bootstrapRetiredAfterPrepare(
    'bootstrap_retired_after_prepare',
    AppErrorCode.byocBootstrapRetiredAfterPrepare,
  ),
  bootstrapRetiredAfterReserve(
    'bootstrap_retired_after_reserve',
    AppErrorCode.byocBootstrapRetiredAfterReserve,
  ),
  bootstrapRouteInvalid(
    'bootstrap_route_invalid',
    AppErrorCode.byocBootstrapRouteInvalid,
  ),
  bootstrapShapeInvalid(
    'bootstrap_shape_invalid',
    AppErrorCode.byocBootstrapShapeInvalid,
  ),
  firewallAmbiguous('firewall_ambiguous', AppErrorCode.byocFirewallAmbiguous),
  firewallIdentityMismatch(
    'firewall_identity_mismatch',
    AppErrorCode.byocFirewallIdentityMismatch,
  ),
  grantResponseInvalid(
    'grant_response_invalid',
    AppErrorCode.byocGrantResponseInvalid,
  ),
  journalBusy('journal_busy', AppErrorCode.byocJournalBusy),
  journalFirewallIdInvalid(
    'journal_firewall_id_invalid',
    AppErrorCode.byocJournalFirewallIdInvalid,
  ),
  journalLockRequired(
    'journal_lock_required',
    AppErrorCode.byocJournalLockRequired,
  ),
  journalMissing('journal_missing', AppErrorCode.byocJournalMissing),
  journalOrphanedWrite(
    'journal_orphaned_write',
    AppErrorCode.byocJournalOrphanedWrite,
  ),
  journalOversized('journal_oversized', AppErrorCode.byocJournalOversized),
  journalResourceIdInvalid(
    'journal_resource_id_invalid',
    AppErrorCode.byocJournalResourceIdInvalid,
  ),
  journalStateInvalid(
    'journal_state_invalid',
    AppErrorCode.byocJournalStateInvalid,
  ),
  journalUnreadable('journal_unreadable', AppErrorCode.byocJournalUnreadable),
  journalVersionUnsupported(
    'journal_version_unsupported',
    AppErrorCode.byocJournalVersionUnsupported,
  ),
  mailboxRetiredAfterRequest(
    'mailbox_retired_after_request',
    AppErrorCode.byocMailboxRetiredAfterRequest,
  ),
  mailboxRetiredBeforeRequest(
    'mailbox_retired_before_request',
    AppErrorCode.byocMailboxRetiredBeforeRequest,
  ),
  manualPartitionRetired(
    'manual_partition_retired',
    AppErrorCode.byocManualPartitionRetired,
  ),
  manualRetiredAfterGrant(
    'manual_retired_after_grant',
    AppErrorCode.byocManualRetiredAfterGrant,
  ),
  manualRetiredAfterPrepare(
    'manual_retired_after_prepare',
    AppErrorCode.byocManualRetiredAfterPrepare,
  ),
  manualRetiredAfterReserve(
    'manual_retired_after_reserve',
    AppErrorCode.byocManualRetiredAfterReserve,
  ),
  operationAlreadyPlanned(
    'operation_already_planned',
    AppErrorCode.byocOperationAlreadyPlanned,
  ),
  operationIdInvalid(
    'operation_id_invalid',
    AppErrorCode.byocOperationIdInvalid,
  ),
  pairingOfferMismatch(
    'pairing_offer_mismatch',
    AppErrorCode.byocPairingOfferMismatch,
  ),
  pairingReceiptMismatch(
    'pairing_receipt_mismatch',
    AppErrorCode.byocPairingReceiptMismatch,
  ),
  pairingTargetMismatch(
    'pairing_target_mismatch',
    AppErrorCode.byocPairingTargetMismatch,
  ),
  pairingWaitRetired(
    'pairing_wait_retired',
    AppErrorCode.byocPairingWaitRetired,
  ),
  pairingWindowInvalid(
    'pairing_window_invalid',
    AppErrorCode.byocPairingWindowInvalid,
  ),
  planValueInvalid('plan_value_invalid', AppErrorCode.byocPlanValueInvalid),
  providerMismatch('provider_mismatch', AppErrorCode.byocProviderMismatch),
  releaseOriginMissing(
    'release_origin_missing',
    AppErrorCode.byocReleaseOriginMissing,
  ),
  reserveResponseInvalid(
    'reserve_response_invalid',
    AppErrorCode.byocReserveResponseInvalid,
  ),
  resourceIdInvalid('resource_id_invalid', AppErrorCode.byocResourceIdInvalid),
  serverAmbiguous('server_ambiguous', AppErrorCode.byocServerAmbiguous),
  serverIdentityMismatch(
    'server_identity_mismatch',
    AppErrorCode.byocServerIdentityMismatch,
  );

  const ByocConflict(this.token, this.errorCode);
  final String token;
  final String errorCode;
}

/// Frozen boot/mailbox refusals; arbitrary relay text never enters diagnostics.
enum BootRelayError {
  idempotencyConflict(
    'idempotency_conflict',
    AppErrorCode.bootIdempotencyConflict,
  ),
  pairExpired('pair_expired', AppErrorCode.bootPairExpired),
  pairUsed('pair_used', AppErrorCode.bootPairUsed),
  quotaExceeded('quota_exceeded', AppErrorCode.bootQuotaExceeded),
  unauthenticated('unauthenticated', AppErrorCode.bootUnauthenticated),
  forbidden('forbidden', AppErrorCode.bootForbidden),
  invalidEnvelope('invalid_envelope', AppErrorCode.bootInvalidEnvelope),
  invalidShape('invalid_shape', AppErrorCode.bootInvalidShape),
  invalidEncoding('invalid_encoding', AppErrorCode.bootInvalidEncoding),
  downgradeRefused('downgrade_refused', AppErrorCode.bootDowngradeRefused),
  limitExceeded('limit_exceeded', AppErrorCode.bootLimitExceeded),
  candidateRejected('candidate_rejected', AppErrorCode.bootCandidateRejected),
  untrustedSigner('untrusted_signer', AppErrorCode.bootUntrustedSigner),
  temporarilyUnavailable(
    'temporarily_unavailable',
    AppErrorCode.bootTemporarilyUnavailable,
  ),
  mailboxDeleted('mailbox_deleted', AppErrorCode.mailboxDeleted),
  staleEpoch('stale_epoch', AppErrorCode.bootStaleEpoch),
  guestAdmissionDisabled(
    'guest_admission_disabled',
    AppErrorCode.guestAdmissionDisabled,
  ),
  bootProofInvalid('boot_proof_invalid', AppErrorCode.bootProofInvalid),
  bootProofReplayed('boot_proof_replayed', AppErrorCode.bootProofReplayed),
  guestQuotaDevice('guest_quota_device', AppErrorCode.guestQuotaDevice),
  guestQuotaNetwork('guest_quota_network', AppErrorCode.guestQuotaNetwork),
  guestQuotaGlobal('guest_quota_global', AppErrorCode.guestQuotaGlobal),
  rateLimited('rate_limited', AppErrorCode.bootRateLimited),
  cloudBindingQuotaExceeded(
    'cloud_binding_quota_exceeded',
    AppErrorCode.bootCloudBindingQuotaExceeded,
  ),
  cloudStorageQuotaExceeded(
    'cloud_storage_quota_exceeded',
    AppErrorCode.bootCloudStorageQuotaExceeded,
  ),
  cloudDeviceQuotaExceeded(
    'cloud_device_quota_exceeded',
    AppErrorCode.bootCloudDeviceQuotaExceeded,
  ),
  cloudPaidRequired('cloud_paid_required', AppErrorCode.bootCloudPaidRequired),
  cloudAuthorityUnavailable(
    'cloud_authority_unavailable',
    AppErrorCode.bootCloudAuthorityUnavailable,
  ),
  cloudIdentityConflict(
    'cloud_identity_conflict',
    AppErrorCode.bootCloudIdentityConflict,
  ),
  cloudHistoryCapacityExceeded(
    'cloud_history_capacity_exceeded',
    AppErrorCode.bootCloudHistoryCapacityExceeded,
  ),
  other('other', null),
  unparseable('unparseable', AppErrorCode.bootResponseInvalid);

  const BootRelayError(this.token, this.errorCode);
  final String token;
  final String? errorCode;

  static BootRelayError fromCode(Object? code) => values.firstWhere(
    (value) => value != unparseable && value.token == code,
    orElse: () => other,
  );
}

/// Safe to log: neither provider response text nor request data is retained.
final class ByocException with LoggableError implements Exception {
  const ByocException(
    this.failure, {
    this.timedOut = false,
    this.httpStatus,
    this.providerCode,
    this.relayError,
    this.diagnosis,
    this.conflict,
    this.fromBootRelay = false,
  });

  const ByocException.conflict(ByocConflict conflict)
    : this(ByocFailure.stateConflict, conflict: conflict);

  final ByocConflict? conflict;
  final ByocFailure failure;
  final bool fromBootRelay;
  final bool timedOut;
  final int? httpStatus;
  final String? providerCode;
  final BootRelayError? relayError;
  // Retain only the typed transport diagnosis, never Dio request/response data.
  final FailureDiagnosis? diagnosis;

  String get reason {
    if (timedOut) return 'deadline_unknown';
    if (failure == ByocFailure.stateConflict && conflict != null) {
      return conflict!.token;
    }
    if (failure != ByocFailure.unknown) return errorCode;
    if (diagnosis != null) return diagnosis!.reason;
    if (relayError == BootRelayError.unparseable) return 'response_unparseable';
    if (relayError != null && relayError != BootRelayError.other) {
      return relayError!.token;
    }
    return switch (httpStatus ?? 0) {
      401 || 403 => 'http_auth_rejected',
      429 => 'http_rate_limited',
      >= 500 => 'http_server_error',
      >= 400 => 'http_request_rejected',
      _ => errorCode,
    };
  }

  @override
  Map<String, LogValue> get fields => {
    'reason': LogValue.token(reason),
    if (relayError != null) 'relayError': LogValue.token(relayError!.token),
  };

  @override
  String get errorCode => timedOut
      ? AppErrorCode.providerTimeout
      : switch (failure) {
          ByocFailure.invalidToken => AppErrorCode.byocInvalidToken,
          ByocFailure.permissionMissing => AppErrorCode.byocPermissionMissing,
          ByocFailure.insufficientQuota => AppErrorCode.byocInsufficientQuota,
          ByocFailure.agentLimitReached =>
            relayError?.errorCode ?? AppErrorCode.bootQuotaExceeded,
          ByocFailure.locationUnavailable =>
            AppErrorCode.byocLocationUnavailable,
          ByocFailure.rateLimited => AppErrorCode.byocRateLimited,
          ByocFailure.unknown =>
            diagnosis?.code ??
                relayError?.errorCode ??
                switch (httpStatus ?? 0) {
                  401 || 403 => AppErrorCode.providerAuthenticationFailed,
                  429 => AppErrorCode.byocRateLimited,
                  >= 500 => AppErrorCode.providerServiceUnavailable,
                  >= 400 => AppErrorCode.providerInvalidRequest,
                  _ => AppErrorCode.byocUnknown,
                },
          ByocFailure.confirmationRequired =>
            AppErrorCode.byocConfirmationRequired,
          ByocFailure.stateConflict =>
            conflict?.errorCode ?? AppErrorCode.byocStateConflict,
        };

  @override
  String toString() => errorCode;
}

/// Cloud accounts are owned and billed by the user.
enum ByocProvider { hetzner, digitalOcean }

/// A region offered by a provider, with its current availability.
final class CloudLocation {
  const CloudLocation(this.id, this.name, {this.available = true});
  final String id;
  final String name;
  final bool available;
}

/// An API price quote; Hetzner quotes are gross (tax included), DO quotes USD.
final class CloudPrice {
  const CloudPrice({
    required this.hourly,
    required this.monthly,
    required this.currency,
    this.location,
    this.monthlyIpv4 = '0',
  });
  final String hourly;
  final String monthly;
  final String currency;
  final String? location;
  final String monthlyIpv4;
}

/// Hardware, architecture and prices are kept together to avoid wrong quotes.
final class CloudServerType {
  const CloudServerType({
    required this.id,
    required this.cores,
    required this.memoryGb,
    required this.architecture,
    required this.prices,
    required this.locations,
    this.available = true,
    this.sharedCpu = true,
  });
  final String id;
  final int cores;
  final double memoryGb;
  final String architecture;
  final List<CloudPrice> prices;
  final List<String> locations;
  final bool sharedCpu;
  final bool available;
}

/// Public system image. Image usage is included in the server price.
final class CloudImage {
  const CloudImage(this.id, this.name, this.architecture);
  final String id;
  final String name;
  final String architecture;
}

/// Provider boot state is separate from connector readiness.
enum CloudServerStatus { starting, running, stopped, unknown }

/// A minimal receipt. No IP address, root password or API token is retained.
final class CloudServer {
  const CloudServer(this.id, this.status, {this.actionId});
  final String id;
  final CloudServerStatus status;
  final String? actionId;
}

/// The operation id is saved before making any paid request.
final class CloudCreateRequest {
  const CloudCreateRequest({
    required this.operationId,
    required this.location,
    required this.serverType,
    required this.image,
    required this.userData,
    required this.firewallId,
  });
  final String operationId;
  final String location;
  final String serverType;
  final String image;
  final String userData;
  final String firewallId;
}

/// Only fixed generated names are used for recovery; user names are display data.
String resourceName(String operationId) {
  if (!RegExp(r'^[a-z0-9]{16,48}$').hasMatch(operationId)) {
    throw const ByocException.conflict(ByocConflict.operationIdInvalid);
  }
  return 'unbound-$operationId';
}

/// Phone-to-provider boundary. Every token is passed per call, never saved here.
abstract interface class CloudProviderClient {
  ByocProvider get provider;
  int get userDataLimit;
  Future<List<CloudLocation>> listLocations(String token);
  Future<List<CloudServerType>> listServerTypes(String token);
  Future<List<CloudImage>> listImages(String token);
  Future<String?> findFirewall(String token, String operationId);
  Future<String> createFirewall(String token, String operationId);
  Future<CloudServer?> findServer(String token, String operationId);
  Future<CloudServer> createServer(String token, CloudCreateRequest request);
  Future<CloudServer?> readServer(String token, String serverId);
  Future<CloudServer> waitUntilRunning(String token, CloudServer server);
  Future<void> deleteServer(String token, String serverId);
  Future<void> deleteFirewall(String token, String firewallId);
  Future<void> deleteOperationMetadata(String token, String operationId);
}

/// Account retirement cancels network work but cannot cancel admitted storage.
abstract interface class RetirableCloudProviderClient
    implements CloudProviderClient {
  void retire();
}

/// The backend adapter may emit this only for an authenticated bootstrap report.
/// Stage and code are allowlisted by the presentation controller before display.
final class ByocBootstrapException with LoggableError implements Exception {
  const ByocBootstrapException(this.stage, this.code);
  final String stage;
  final String code;
  bool get timedOut => code == 'timed_out';
  @override
  String get errorCode => timedOut
      ? AppErrorCode.byocBootstrapTimedOut
      : AppErrorCode.byocBootstrapFailed;
  @override
  Map<String, LogValue> get fields => const {};
  @override
  String toString() => errorCode;
}
