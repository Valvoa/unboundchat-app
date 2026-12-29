// SPDX-License-Identifier: MIT
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/log_fields.dart';
import '../../domain/models/connector_models.dart';

const connectorMetadataCursorKind = 'metadata';
const connectorMetadataSyncDefaultPageSize = 25;
const connectorMetadataSyncMaxPageSize = 50;
const connectorMetadataSyncDefaultMaxPagesPerJob = 2;
const connectorMetadataSyncMaxPagesPerJob = 5;

// Exact provider spellings admitted to diagnostics. The Google error mapper
// classifies errors separately using case-insensitive comparisons.
const _knownProviderReasons = {
  'accessNotConfigured',
  'SERVICE_DISABLED',
  'insufficientPermissions',
  'forbidden',
  'PERMISSION_DENIED',
  'rateLimitExceeded',
  'userRateLimitExceeded',
  'quotaexceeded',
  'dailylimitexceeded',
};

enum ConnectorMetadataSyncTrigger {
  manual,
  backgroundHook;

  String get storageValue {
    return switch (this) {
      ConnectorMetadataSyncTrigger.manual => 'manual',
      ConnectorMetadataSyncTrigger.backgroundHook => 'background_hook',
    };
  }
}

enum ConnectorMetadataSyncErrorType {
  notConnected,
  scopeMissing,
  authUnavailable,
  transientNetwork,
  rateLimited,

  /// HTTP 403 with accessNotConfigured/SERVICE_DISABLED: the Google API is
  /// not enabled on the app's Cloud project. Reconnecting cannot fix this.
  apiDisabled,

  /// Token-level HTTP 403 (insufficientPermissions/forbidden/
  /// PERMISSION_DENIED): the granted token lacks access; reconnecting and
  /// re-granting usually fixes it. Storage value is deliberately NOT
  /// `permission_denied`, which already means the in-app agent permission
  /// layer in the failure taxonomy.
  permissionDenied,
  providerError,
  validation,
  cancelled,
  accountDisconnected,
  unknown;

  String get storageValue {
    return switch (this) {
      ConnectorMetadataSyncErrorType.notConnected => 'not_connected',
      ConnectorMetadataSyncErrorType.scopeMissing => 'scope_missing',
      ConnectorMetadataSyncErrorType.authUnavailable => 'auth_unavailable',
      ConnectorMetadataSyncErrorType.transientNetwork => 'transient_network',
      ConnectorMetadataSyncErrorType.rateLimited => 'rate_limited',
      ConnectorMetadataSyncErrorType.apiDisabled => 'api_disabled',
      ConnectorMetadataSyncErrorType.permissionDenied =>
        'provider_permission_denied',
      ConnectorMetadataSyncErrorType.providerError => 'provider_error',
      ConnectorMetadataSyncErrorType.validation => 'validation_error',
      ConnectorMetadataSyncErrorType.cancelled => 'cancelled',
      ConnectorMetadataSyncErrorType.accountDisconnected =>
        'account_disconnected',
      ConnectorMetadataSyncErrorType.unknown => 'unknown',
    };
  }
}

final class ConnectorMetadataSyncException
    with LoggableError
    implements Exception {
  const ConnectorMetadataSyncException(this.type, {this.status, this.reason});

  final ConnectorMetadataSyncErrorType type;

  /// Sanitized provider HTTP status (e.g. 403, 429) — never body text.
  final int? status;

  /// Google error `reason` enum token (e.g. accessNotConfigured). Callers
  /// must pass values through [sanitizeConnectorErrorReason] — never message
  /// content.
  final String? reason;

  @override
  String get errorCode => switch (type) {
    ConnectorMetadataSyncErrorType.notConnected =>
      AppErrorCode.connectorMetadataSyncNotConnected,
    ConnectorMetadataSyncErrorType.scopeMissing =>
      AppErrorCode.connectorMetadataSyncScopeMissing,
    ConnectorMetadataSyncErrorType.authUnavailable =>
      AppErrorCode.connectorMetadataSyncAuthUnavailable,
    ConnectorMetadataSyncErrorType.transientNetwork =>
      AppErrorCode.connectorMetadataSyncTransientNetwork,
    ConnectorMetadataSyncErrorType.rateLimited =>
      AppErrorCode.connectorMetadataSyncRateLimited,
    ConnectorMetadataSyncErrorType.apiDisabled =>
      AppErrorCode.connectorMetadataSyncApiDisabled,
    ConnectorMetadataSyncErrorType.permissionDenied =>
      AppErrorCode.connectorMetadataSyncPermissionDenied,
    ConnectorMetadataSyncErrorType.providerError =>
      AppErrorCode.connectorMetadataSyncProviderError,
    ConnectorMetadataSyncErrorType.validation =>
      AppErrorCode.connectorMetadataSyncValidationFailed,
    ConnectorMetadataSyncErrorType.cancelled =>
      AppErrorCode.connectorMetadataSyncCancellationReported,
    ConnectorMetadataSyncErrorType.accountDisconnected =>
      AppErrorCode.connectorMetadataSyncAccountDisconnected,
    ConnectorMetadataSyncErrorType.unknown =>
      AppErrorCode.connectorMetadataSyncFailureUnclassified,
  };

  @override
  Map<String, LogValue> get fields => {
    'metadataSyncType': LogValue.name(type),
    if (status case final status?) 'status': LogValue.number(status),
    if (reason case final reason?)
      'reason': LogValue.token(_knownProviderReasons.lookup(reason) ?? 'other'),
  };

  @override
  String toString() {
    final detail = [
      if (status != null) 'status=$status',
      if (reason != null) 'reason=$reason',
    ].join(', ');
    return 'ConnectorMetadataSyncException(${type.storageValue}'
        '${detail.isEmpty ? '' : ', $detail'})';
  }
}

/// Keeps only enum-like tokens: [A-Za-z0-9_.-], max 64 chars, else null.
String? sanitizeConnectorErrorReason(String? raw) {
  final value = raw?.trim();
  if (value == null || value.isEmpty || value.length > 64) return null;
  if (!RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(value)) return null;
  return value;
}

class ConnectorMetadataSyncCancelled with LoggableError implements Exception {
  const ConnectorMetadataSyncCancelled();

  @override
  String get errorCode => AppErrorCode.connectorMetadataSyncCancelled;

  @override
  String toString() => 'ConnectorMetadataSyncCancelled';
}

class ConnectorMetadataSyncCancellationToken {
  ConnectorMetadataSyncCancellationToken([this._isExternallyCancelled]);

  final bool Function()? _isExternallyCancelled;
  bool _isCancelled = false;

  bool get isCancelled =>
      _isCancelled || (_isExternallyCancelled?.call() ?? false);

  void cancel() {
    _isCancelled = true;
  }

  void throwIfCancelled() {
    if (isCancelled) {
      throw const ConnectorMetadataSyncCancelled();
    }
  }
}

class ConnectorMetadataSyncAccount {
  const ConnectorMetadataSyncAccount({
    required this.id,
    required this.accountUuid,
    required this.providerAccountIdHash,
    required this.provider,
    required this.grantedScopes,
  });

  final int id;
  final String accountUuid;
  final String providerAccountIdHash;
  final ConnectorProviderType provider;
  final List<String> grantedScopes;
}

class ConnectorMetadataPageRequest {
  const ConnectorMetadataPageRequest({
    required this.account,
    required this.itemKind,
    required this.pageSize,
    required this.cancellationToken,
    this.cursorToken,
  });

  final ConnectorMetadataSyncAccount account;
  final ConnectorItemKind itemKind;
  final int pageSize;
  final String? cursorToken;
  final ConnectorMetadataSyncCancellationToken cancellationToken;
}

class ConnectorMetadataPageResult {
  const ConnectorMetadataPageResult({
    required this.items,
    this.nextCursorToken,
  });

  final List<ConnectorMetadataSyncItem> items;
  final String? nextCursorToken;
}

class ConnectorMetadataSyncItem {
  const ConnectorMetadataSyncItem({
    required this.kind,
    required this.providerItemId,
    this.parentProviderItemId,
    this.threadProviderItemId,
    this.title,
    this.mimeType,
    this.providerCreatedAt,
    this.providerUpdatedAt,
    this.snippet,
    this.stableHashSource,
    this.versionToken,
    this.isDeleted = false,
    this.deletedAt,
    this.metadata,
  });

  final ConnectorItemKind kind;
  final String providerItemId;
  final String? parentProviderItemId;
  final String? threadProviderItemId;
  final String? title;
  final String? mimeType;
  final DateTime? providerCreatedAt;
  final DateTime? providerUpdatedAt;
  final String? snippet;
  final String? stableHashSource;
  final String? versionToken;
  final bool isDeleted;
  final DateTime? deletedAt;
  final Map<String, dynamic>? metadata;
}

abstract interface class ConnectorMetadataProviderClient {
  ConnectorProviderType get provider;

  Set<ConnectorItemKind> get supportedItemKinds;

  Future<ConnectorMetadataPageResult> fetchMetadataPage(
    ConnectorMetadataPageRequest request,
  );
}

class ConnectorMetadataSyncRequest {
  const ConnectorMetadataSyncRequest({
    this.trigger = ConnectorMetadataSyncTrigger.manual,
    this.providers,
    this.accountId,
    this.pageSize = connectorMetadataSyncDefaultPageSize,
    this.maxPagesPerJob = connectorMetadataSyncDefaultMaxPagesPerJob,
    this.ignoreBackoff = false,
  });

  final ConnectorMetadataSyncTrigger trigger;
  final Set<ConnectorProviderType>? providers;
  final int? accountId;
  final int pageSize;
  final int maxPagesPerJob;
  final bool ignoreBackoff;
}

enum ConnectorMetadataSyncJobStatus {
  completed,
  failed,
  skippedBackoff,
  cancelled,
}

class ConnectorMetadataSyncJobSummary {
  const ConnectorMetadataSyncJobSummary({
    required this.provider,
    required this.itemKind,
    required this.status,
    required this.itemsUpserted,
    required this.pagesFetched,
    required this.duration,
    this.errorType,
  });

  final ConnectorProviderType provider;
  final ConnectorItemKind itemKind;
  final ConnectorMetadataSyncJobStatus status;
  final int itemsUpserted;
  final int pagesFetched;
  final Duration duration;
  final String? errorType;
}

class ConnectorMetadataSyncResult {
  const ConnectorMetadataSyncResult({
    required this.trigger,
    required this.jobs,
    required this.duration,
    this.alreadyRunning = false,
  });

  final ConnectorMetadataSyncTrigger trigger;
  final List<ConnectorMetadataSyncJobSummary> jobs;
  final Duration duration;
  final bool alreadyRunning;

  int get totalJobs => jobs.length;

  int get completedJobs => jobs
      .where((job) => job.status == ConnectorMetadataSyncJobStatus.completed)
      .length;

  int get failedJobs => jobs
      .where((job) => job.status == ConnectorMetadataSyncJobStatus.failed)
      .length;

  int get skippedBackoffJobs => jobs
      .where(
        (job) => job.status == ConnectorMetadataSyncJobStatus.skippedBackoff,
      )
      .length;

  int get cancelledJobs => jobs
      .where((job) => job.status == ConnectorMetadataSyncJobStatus.cancelled)
      .length;

  int get itemsUpserted =>
      jobs.fold(0, (total, job) => total + job.itemsUpserted);

  int get pagesFetched =>
      jobs.fold(0, (total, job) => total + job.pagesFetched);

  bool get success => !alreadyRunning && failedJobs == 0 && cancelledJobs == 0;
}
