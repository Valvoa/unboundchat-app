// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io' show WebSocketException;

import '../../core/errors/exceptions.dart';
import 'failure_diagnosis.dart';
import '../../core/utils/log_ref.dart';
import '../../core/utils/sensitive_data_redactor.dart';

final class _NormalizedToken {
  const _NormalizedToken(this.encoded);

  final String encoded;

  String toJson() => encoded;

  @override
  String toString() => encoded;
}

/// The compile-time boundary for every structured log field value.
///
/// A bare [String] is intentionally not assignable to this extension type and
/// the unnamed constructor is private, so callers must choose a typed
/// constructor that applies the field's privacy and encoding policy. Runtime
/// sanitization cannot provide that boundary: the permitted diagnostic
/// charset `[A-Za-z0-9_.-]` is a superset of every API-key alphabet in use, so
/// values such as `sk-proj-...`, `AIza...`, and `ghp_...` can survive a
/// normalizer unchanged. Sanitization remains a backstop; the type system
/// prevents arbitrary text from entering structured fields in the first place.
extension type const LogValue._(Object _value) {
  /// The value written to logs.
  String get encoded => switch (_value) {
    final _NormalizedToken token => token.encoded,
    final String value => value,
    _ => throw StateError('Invalid diagnostic field representation'),
  };

  /// Rejects tool spellings that changed during token encoding.
  String encodedForField(String key) =>
      key == 'tool' && _value is _NormalizedToken ? 'unknown_tool' : encoded;

  /// Bounded antecedent event IDs encoded by AppEventTrail.
  factory LogValue.eventTrail(String value) => LogValue._(
    RegExp(r'^[A-Za-z0-9_.+-]{1,1024}$').hasMatch(value)
        ? value
        : 'invalid_token',
  );

  /// A non-negative aggregate count.
  factory LogValue.count(int value) {
    return LogValue._('${value < 0 ? 0 : value}');
  }

  /// A signed integer, such as a delta.
  factory LogValue.number(int value) {
    return LogValue._('$value');
  }

  /// A boolean flag encoded as `true` or `false`.
  factory LogValue.flag(bool value) {
    return LogValue._('$value');
  }

  /// A duration encoded in whole milliseconds.
  factory LogValue.elapsed(Duration value) {
    return LogValue._('${value.inMilliseconds}');
  }

  /// A ratio encoded to three decimal places.
  factory LogValue.ratio(double value) {
    return LogValue._(value.toStringAsFixed(3));
  }

  /// An enum member encoded as a bounded diagnostic token (`timedOut` →
  /// `timed_out`, the spelling every existing dashboard and query uses).
  factory LogValue.name(Enum value) =>
      LogValue._(LogValue.token(value.name).encoded);

  /// An allowlisted runtime error type, or `ApplicationError`.
  ///
  /// Weak in release builds, by measurement — do not build a diagnosis on it.
  /// `--obfuscate` renames roughly half of [supportErrorTypes]: against the
  /// 1.5.82 map, `TimeoutException` reports as `Fb`, `SocketException` as
  /// `Nr`, `DioException` as `sW` and `HttpException` as `fp`, so all four
  /// fall off the allowlist and collapse to `ApplicationError`. Only the
  /// names the compiler happens to preserve (`FormatException`, `StateError`,
  /// `ArgumentError`, `FileSystemException`) survive a release build.
  ///
  /// The stable signal is the event id, whose outcome is a source literal:
  /// prefer an event such as `sync.push.timed_out` over reading `errorType`.
  /// Prefer declared error categories when classifying failures.
  factory LogValue.errorType(Object? error) {
    if (error == null) return const LogValue._('none');
    final type = error.runtimeType.toString();
    return LogValue._(
      supportErrorTypes.contains(type) ? type : 'ApplicationError',
    );
  }

  /// A prevalidated, privacy-safe identifier reference.
  factory LogValue.ref(LogRef ref) {
    return LogValue._(ref.token);
  }

  /// An identifier-shaped token (`[A-Za-z0-9_.-]{1,64}`), encoded in the
  /// established lower snake case (`appleSignIn` → `apple_sign_in`) so
  /// telemetry keeps one spelling. Anything else becomes `invalid_token`.
  ///
  /// Never normalize prose into a token: that preserves its private content.
  /// Callers use source literals, enum names, or reviewed fixed vocabularies.
  factory LogValue.token(String value) {
    // Reviewed measurement buckets have mathematical characters. Keep their
    // exact spelling; arbitrary tokens still pass the normal redaction boundary.
    if (const {
      '<1s',
      '1-2s',
      '2-4s',
      '4-8s',
      '>8s',
      '<1k',
      '1-4k',
      '4-16k',
      '>16k',
      '2+',
    }.contains(value)) {
      return LogValue._(value);
    }
    final match = _diagnosticToken.firstMatch(value);
    final encoded =
        match != null &&
            match.end == value.length &&
            SensitiveDataRedactor.redact(value) == value
        ? _boundedToken(enumToken(value.replaceAll(RegExp(r'[.\-]'), '_')))
        : 'invalid_token';
    // Keep ordinary fields string-backed. Only a changed token needs to
    // carry spelling information to the logging boundary.
    return LogValue._(
      encoded != value && encoded != 'invalid_token'
          ? _NormalizedToken(encoded)
          : encoded,
    );
  }

  /// A public model catalog id supplied by the content-free fault contract.
  factory LogValue.modelId(String value) {
    final safe = RegExp(r'^[~A-Za-z0-9][A-Za-z0-9_./:+~-]{0,159}$');
    final match = safe.firstMatch(value);
    return LogValue._(
      match != null &&
              match.end == value.length &&
              SensitiveDataRedactor.redact(value) == value
          ? value
          : 'unknown',
    );
  }

  /// A caller-supplied error code redacted and bounded without changing the
  /// historical error-code alphabet or case.
  factory LogValue.errorCode(String value) {
    return LogValue._(recoveryErrorCode(value));
  }
}

final _diagnosticToken = RegExp(r'^[A-Za-z0-9_.\-]{1,64}$');

String _boundedToken(String token) =>
    token.length > 64 ? token.substring(0, 64) : token;

/// A throttle context and declared code can together exceed the token bound.
/// Validate both complete identifiers before preserving the historical prefix.
LogValue throttleBucketValue(String signature) {
  final match = RegExp(
    r'^[a-z][a-z0-9_]{0,63}:[a-z][a-z0-9_]{0,63}$',
  ).firstMatch(signature);
  if (match == null ||
      match.end != signature.length ||
      SensitiveDataRedactor.redact(signature) != signature) {
    return LogValue.token('invalid_token');
  }
  return LogValue.token(_boundedToken(signature.replaceAll(':', '_')));
}

/// Bounded context and occurrence count for a throttled diagnostic bucket.
Map<String, LogValue> errorThrottleBucketFields({
  required String signature,
  required int count,
}) => {
  'bucket': throttleBucketValue(signature),
  'count': LogValue.count(count),
};

/// Stable server identifiers are separate from the app's failure taxonomy.
Map<String, LogValue> serverErrorFields(Object error) => {
  if (failureServerCode(error) case final code?)
    'serverCode': LogValue.errorCode(code),
};

/// Typed diagnosis shared by reporting boundaries. The fallback is a source
/// literal owned by the caller, never an exception message or runtime name.
Map<String, LogValue> failureReasonFields(
  Object error, {
  required String fallbackCode,
}) {
  final diagnosis = diagnoseFailure(error, fallbackCode: fallbackCode);
  return {
    'reason': LogValue.token(diagnosis.reason),
    ...serverErrorFields(error),
    if (error is LoggableError) ...error.fields,
    'errorRuntimeType': LogValue.errorType(error),
    'errorCode': LogValue.errorCode(diagnosis.code),
  };
}

/// Sync boundaries retain typed diagnoses and locate otherwise generic state
/// errors. Only fixed SDK closure signatures are recognized from messages;
/// arbitrary exception text never becomes a field or a code.
Map<String, LogValue> syncCycleFailureFields(
  Object error, {
  required String stateCode,
  String fallbackCode = 'unknown_sync',
}) {
  final fields = failureReasonFields(error, fallbackCode: fallbackCode);
  if (diagnoseFailure(error, fallbackCode: fallbackCode).code ==
      AppErrorCode.operationInvalidState) {
    fields['errorCode'] = LogValue.errorCode(
      failureIsClosedDatabase(error)
          ? AppErrorCode.syncDatabaseClosed
          : stateCode,
    );
    fields['phase'] = LogValue.token(switch (stateCode) {
      AppErrorCode.syncBootstrapStateInvalid => 'ciphertext_bootstrap',
      AppErrorCode.syncEncryptionStateInvalid => 'encryption',
      AppErrorCode.syncPreparationStateInvalid => 'preparation',
      AppErrorCode.syncPushStateInvalid => 'push',
      AppErrorCode.syncPullStateInvalid => 'pull',
      AppErrorCode.syncAttachmentStateInvalid => 'attachments',
      AppErrorCode.syncFinalizeStateInvalid => 'finalize',
      AppErrorCode.syncSchedulerStateInvalid => 'scheduler',
      AppErrorCode.syncSettingsStateInvalid => 'settings',
      _ => 'unclassified',
    });
  }
  return fields;
}

/// The fixed sync queue operations that report `sync.queue_access.failed`.
enum SyncQueueAccess {
  enqueue,
  getPending,
  getAllPending,
  getFailed,
  markCompleted,
  markFailed,
  markNetworkFailed,
  getWaitingCount,
  updateSyncId,
  removeEntity,
  getStats,
  getPendingCount,
}

/// Sync queue access is local SQLite work. A closed connection keeps the shared
/// sync code, and a SQLite failure adds only its numeric result code: SQL text
/// and bound values never leave the exception.
Map<String, LogValue> syncQueueAccessFailureFields(
  Object error, {
  required SyncQueueAccess action,
}) {
  final fields = failureReasonFields(
    error,
    fallbackCode: AppErrorCode.syncQueueDatabaseFailed,
  );
  final resultCode = sqliteResultCode(error);
  if (failureIsClosedDatabase(error)) {
    fields['reason'] = LogValue.token('database_closed');
    fields['errorCode'] = LogValue.errorCode(AppErrorCode.syncDatabaseClosed);
  } else if (resultCode != null) {
    fields['errorCode'] = LogValue.errorCode(
      resultCode == 5 || resultCode == 6
          ? AppErrorCode.syncQueueDatabaseBusy
          : AppErrorCode.syncQueueDatabaseFailed,
    );
    fields['sqliteResultCode'] = LogValue.number(resultCode);
  }
  return {'action': LogValue.name(action), ...fields};
}

/// SQL messages and bound arguments can contain private trace JSON. Only
/// numeric SQLite result codes belong in the exported diagnosis.
Map<String, LogValue> traceWriteFailureFields(
  Object error, {
  required String phase,
  required int recordCount,
  String? stage,
  int? sqliteResultCode,
  int? sqliteExtendedResultCode,
}) => {
  ...failureReasonFields(
    error,
    fallbackCode: AppErrorCode.agentTraceWriteFailed,
  ),
  'phase': LogValue.token(phase),
  'recordCount': LogValue.count(recordCount),
  if (stage != null) 'stage': LogValue.token(stage),
  if (sqliteResultCode != null) ...{
    'reason': LogValue.token(switch (sqliteResultCode) {
      5 || 6 => 'sqlite_busy',
      8 => 'sqlite_read_only',
      10 => 'sqlite_io_error',
      11 || 26 => 'sqlite_corrupt',
      13 => 'sqlite_full',
      19 => 'sqlite_constraint',
      _ => 'sqlite_error',
    }),
    'errorCode': LogValue.errorCode(AppErrorCode.agentTraceSqlFailed),
    'sqliteResultCode': LogValue.number(sqliteResultCode),
  },
  if (sqliteExtendedResultCode != null)
    'sqliteExtendedResultCode': LogValue.number(sqliteExtendedResultCode),
};

/// Auth result failures do not necessarily throw. Keep the visible error
/// boundary useful without ever retaining the result's provider message.
Map<String, LogValue> authFailureFields(
  Object error, {
  String? errorCode,
  required Duration elapsed,
}) {
  final code =
      errorCode ??
      (error is LoggableError ? error.errorCode : AppErrorCode.authFailed);
  return {
    'reason': LogValue.token(switch (code) {
      AppErrorCode.authEmailNotConfirmed => 'email_not_confirmed',
      AppErrorCode.syncAuthLaunchTimedOut => 'browser_launch_timed_out',
      AppErrorCode.syncAuthCallbackTimedOut => 'callback_timed_out',
      AppErrorCode.syncAuthLaunchFailed => 'browser_launch_failed',
      AppErrorCode.syncAuthCancelled => 'cancelled',
      AppErrorCode.syncAuthInProgress => 'authentication_in_progress',
      AppErrorCode.syncAuthListenerFailed => 'callback_unavailable',
      AppErrorCode.syncAuthNetworkUnavailable => 'network_unavailable',
      AppErrorCode.syncAuthServiceUnavailable => 'auth_service_unavailable',
      AppErrorCode.syncAuthOutcomeUnknown => 'deadline_exceeded',
      AppErrorCode.syncGoogleInterrupted => 'provider_interrupted',
      AppErrorCode.authFailed => 'authentication_failed',
      _ => code,
    }),
    'errorRuntimeType': LogValue.errorType(error),
    'errorCode': LogValue.errorCode(code),
    'elapsedMs': LogValue.elapsed(elapsed),
  };
}

/// Auth completion also uses these fixed labels in user-facing failures.
/// Preserve their established diagnostic codes without normalizing prose.
Map<String, LogValue> authenticationFlowFields(String flow) => {
  'flow': LogValue.token(switch (flow) {
    'Email sign up' => 'email_sign_up',
    'Email sign in' => 'email_sign_in',
    'Desktop Google sign in' => 'desktop_google_sign_in',
    'Google sign in' => 'google_sign_in',
    'Apple sign in' => 'apple_sign_in',
    'Password recovery' => 'password_recovery',
    _ => flow,
  }),
};

/// Content-free context for an asynchronous failure, including late settlement.
/// Source and operation must be source literals, never runtime input.
Map<String, LogValue> asyncFailureFields(
  Object error, {
  required String source,
  required String operation,
  required String category,
  String? lifecycleState,
}) => {
  if (error is LoggableError) ...error.fields,
  if (lifecycleState != null) 'lifecycleState': LogValue.token(lifecycleState),
  'origin': LogValue.token(source),
  'name': LogValue.token(operation),
  'failureCategory': LogValue.errorType(error),
  'errorCode': LogValue.errorCode(stableDiagnosticErrorCode(error, category)),
  if (category == 'api')
    ...failureReasonFields(error, fallbackCode: AppErrorCode.apiUnclassified),
};

/// Preserve authenticated refusal context through callers' existing log events.
Map<String, LogValue> connectorRefusalFields(Object error) =>
    error is LoggableError &&
        error.errorCode == AppErrorCode.hermesConnectorRefused
    ? {...error.fields, 'errorCode': LogValue.errorCode(error.errorCode)}
    : const {};

/// Names why a mailbox WebSocket upgrade failed, from the HTTP status only.
/// The exception message holds the URI with binding and endpoint, so it is
/// never read. Other errors add no field.
Map<String, LogValue> mailboxUpgradeFields(Object error) =>
    error is WebSocketException
    ? {
        'upgradeStatus': LogValue.token(switch (error.httpStatusCode) {
          null => 'no_status',
          400 => 'http_400',
          401 => 'http_401',
          403 => 'http_403',
          410 => 'http_410',
          429 => 'http_429',
          503 => 'http_503',
          >= 400 && < 500 => 'other_4xx',
          >= 500 && < 600 => 'other_5xx',
          _ => 'not_upgraded',
        }),
      }
    : const {};

/// True when the relay answered the upgrade with an HTTP error status, the
/// `http_*`/`other_*` buckets of [mailboxUpgradeFields]. A 101 with bad
/// headers (`not_upgraded`) or no status (`no_status`) is not a refusal.
bool mailboxUpgradeRefused(Object error) =>
    error is WebSocketException &&
    switch (error.httpStatusCode) {
      final status? => status >= 400 && status < 600,
      null => false,
    };

/// Reporting boundaries use the same classification for fields and outcome.
/// These helpers leave the older async timeout contract unchanged.
bool diagnosedFailureIsTimedOut(Object error) => failureIsTimedOut(error);

bool diagnosedFailureIsCancelled(Object error) => failureIsCancelled(error);

/// Provider adapters can carry a deadline as a declared code instead of a
/// TimeoutException. Preserve that unknown outcome at asynchronous boundaries.
bool asyncFailureIsTimeout(Object error) =>
    error is TimeoutException ||
    (error is LoggableError &&
        const {
          AppErrorCode.providerTimeout,
          AppErrorCode.agentBrowserTimedOut,
          AppErrorCode.agentCronTimedOut,
          AppErrorCode.tabCloseTimedOut,
          AppErrorCode.tabDialogTimedOut,
        }.contains(error.errorCode));

// Preserve the established recovery-stage spelling for these legacy callers.
String _recoveryStageToken(String stage) {
  const databaseReplacementStages = {
    'waitingForWorkAdmission',
    'cancellingChatStreaming',
    'cancellingAgentRuns',
    'quiescingBackups',
    'waitingForExports',
    'quiescingSync',
    'preparingReplacement',
    'closingDatabase',
    'installingDatabase',
    'rebuildingProviders',
    'finalizingRestore',
    'recoveringPreviousDatabase',
  };
  const importStages = {
    'validatingSource',
    'creatingRecoverySnapshot',
    'inspectingRecoverySnapshot',
    'verifyingEmptyTarget',
    'creatingPortableStage',
    'openingPortableStage',
    'preparingAttachmentFiles',
    'preparingAgentFiles',
    'preparingProjectFiles',
    'disablingImportedSync',
    'validatingPortableStage',
    'recheckingTarget',
    'preservingBuiltInPrompts',
    'validatingPreparedDatabase',
    'creatingTargetRollback',
    'copyingOwnedFiles',
    'preparingBackupCarryover',
    'applyingBackupCarryover',
    'rollingBackBackupCarryover',
    'committingBackupCarryover',
    'markingSyncConfirmation',
    'replacingDatabaseFile',
    'persistingCompletion',
  };
  if (databaseReplacementStages.contains(stage) ||
      importStages.contains(stage)) {
    return enumToken(stage);
  }
  if (stage.startsWith('cutover_') &&
      databaseReplacementStages.contains(stage.substring(8))) {
    return enumToken(stage);
  }
  return stage;
}

Map<String, LogValue> recoveryCheckpointFields({
  required Enum operation,
  required String stage,
  required Enum status,
  required Duration elapsed,
  int? count,
  Object? error,
  String? errorCode,
}) {
  final resolvedErrorCode =
      errorCode ??
      (error == null ? null : stableDiagnosticErrorCode(error, 'recovery'));
  return {
    'operation': LogValue.token(enumToken(operation.name)),
    'stage': LogValue.token(_recoveryStageToken(stage)),
    'status': LogValue.name(status),
    'elapsedMs': LogValue.elapsed(elapsed),
    if (count != null) 'count': LogValue.count(count),
    if (resolvedErrorCode != null)
      'errorCode': LogValue.errorCode(resolvedErrorCode),
    if (error != null) 'errorRuntimeType': LogValue.errorType(error),
  };
}

Map<String, LogValue> syncCheckpointFields({
  required String stage,
  required Enum status,
  required Duration elapsed,
  int completed = 0,
  int total = 0,
  int failed = 0,
  Object? error,
  String? errorCode,
}) {
  final resolvedErrorCode =
      errorCode ??
      (error == null ? null : stableDiagnosticErrorCode(error, 'sync'));
  return {
    'operation': LogValue.token('attachment_sync'),
    'stage': LogValue.token(stage),
    'status': LogValue.name(status),
    'elapsedMs': LogValue.elapsed(elapsed),
    'completed': LogValue.count(completed),
    'total': LogValue.count(total),
    'failed': LogValue.count(failed),
    if (resolvedErrorCode != null)
      'errorCode': LogValue.errorCode(resolvedErrorCode),
  };
}

const Set<String> supportErrorTypes = {
  'ArgumentError',
  'AssertionError',
  'DioException',
  'Exception',
  'FileSystemException',
  'FlutterError',
  'FormatException',
  'HttpException',
  'IOException',
  'RangeError',
  'SocketException',
  'StateError',
  'TimeoutException',
  'TypeError',
  'UnimplementedError',
  'UnsupportedError',
};

String enumToken(String value) {
  return value
      .replaceAllMapped(
        RegExp(r'([a-z0-9])([A-Z])'),
        (match) => '${match.group(1)}_${match.group(2)}',
      )
      .toLowerCase();
}

String recoveryToken(String value) {
  final normalized = enumToken(
    SensitiveDataRedactor.redact(
      value,
    ).replaceAll(RegExp(r'[^A-Za-z0-9_]'), '_'),
  );
  if (normalized.isEmpty) return 'unknown';
  final end = normalized.length > 64 ? 64 : normalized.length;
  return normalized.substring(0, end).toLowerCase();
}

/// Normalize a caller-supplied error code to a bounded token.
///
/// Redaction runs *before* normalization, and that ordering is the whole
/// point: the permitted charset `[A-Za-z0-9_.-]` is a superset of every
/// API-key alphabet in use, so `sk-proj-...`, `AIza...`, `ghp_...` and bare
/// high-entropy vendor keys all pass the normalizer completely unchanged.
/// Callers pass constants today, which made this latent rather than live —
/// but "no caller does that yet" is not a privacy boundary.
String recoveryErrorCode(String value) {
  final normalized = SensitiveDataRedactor.redact(
    value,
  ).replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');
  if (normalized.isEmpty) return 'unknown_error';
  final end = normalized.length > 80 ? 80 : normalized.length;
  return normalized.substring(0, end);
}

/// Restricts the subscription cohort used by session diagnostics and Sentry.
///
/// The caller supplies the already-computed subscription plan. This function
/// does not infer entitlements; it only collapses unsupported labels before
/// they cross a telemetry boundary.
String planCohortValue(String? plan) {
  return switch (plan) {
    'free' => 'free',
    'trial' => 'trial',
    'pro' || 'promo' || 'pro_monthly' || 'pro_yearly' => 'pro',
    _ => 'unknown',
  };
}

/// Bounded fields for the single terminal startup observation.
Map<String, LogValue> startupTimingFields({
  required Duration logger,
  Map<String, Duration> loggerSteps = const {},
  Duration? firstFrame,
  required Duration independentServices,
  required Duration engagementAnalytics,
  required Duration desktopServices,
  required Duration total,
}) {
  return {
    'loggerMs': LogValue.elapsed(logger),
    if (firstFrame != null) 'firstFrameMs': LogValue.elapsed(firstFrame),
    'independentServicesMs': LogValue.elapsed(independentServices),
    'engagementAnalyticsMs': LogValue.elapsed(engagementAnalytics),
    'desktopServicesMs': LogValue.elapsed(desktopServices),
    'totalMs': LogValue.elapsed(total),
    ...loggerPhaseTimingFields(loggerSteps),
  };
}

/// Privacy-bounded configuration snapshot emitted once per app session.
///
/// Every argument is already a boolean or a fixed application token. The
/// builder deliberately accepts no arbitrary identifiers, paths, endpoints,
/// counts, or content-bearing values.
Map<String, LogValue> settingsSnapshotFields({
  bool sshTargetsConfigured = false,
  bool googleConnectorLinked = false,
  bool mcpServersConfigured = false,
  bool schedulesActive = false,
  bool userSkillsPresent = false,
  bool memoryNotesPresent = false,
  bool browserSignedInSites = false,
  bool tasksOpen = false,
  bool projectsPresent = false,
  required bool syncEnabled,
  required bool appLockEnabled,
  required String appLockMode,
  required bool lockOnBackground,
  required bool analyticsEnabled,
  required bool backupConfigured,
  required bool scheduledBackupEnabled,
  required bool agentNotificationsEnabled,
  required bool agentSemanticMemoryEnabled,
  required String themeMode,
  required bool dynamicColorEnabled,
  required String plan,
}) {
  return {
    'sshTargetsConfigured': LogValue.flag(sshTargetsConfigured),
    'googleConnectorLinked': LogValue.flag(googleConnectorLinked),
    'mcpServersConfigured': LogValue.flag(mcpServersConfigured),
    'schedulesActive': LogValue.flag(schedulesActive),
    'userSkillsPresent': LogValue.flag(userSkillsPresent),
    'memoryNotesPresent': LogValue.flag(memoryNotesPresent),
    'browserSignedInSites': LogValue.flag(browserSignedInSites),
    'tasksOpen': LogValue.flag(tasksOpen),
    'projectsPresent': LogValue.flag(projectsPresent),
    'syncEnabled': LogValue.flag(syncEnabled),
    'appLockEnabled': LogValue.flag(appLockEnabled),
    'appLockMode': LogValue.token(appLockMode),
    'lockOnBackground': LogValue.flag(lockOnBackground),
    'analyticsEnabled': LogValue.flag(analyticsEnabled),
    'backupConfigured': LogValue.flag(backupConfigured),
    'scheduledBackupEnabled': LogValue.flag(scheduledBackupEnabled),
    'agentNotificationsEnabled': LogValue.flag(agentNotificationsEnabled),
    'agentSemanticMemoryEnabled': LogValue.flag(agentSemanticMemoryEnabled),
    'themeMode': LogValue.token(themeMode),
    'dynamicColorEnabled': LogValue.flag(dynamicColorEnabled),
    'plan': LogValue.token(planCohortValue(plan)),
  };
}

/// Field-name registry for storage migration and restore diagnostics.
abstract final class LogFields {
  static const producerCode = 'producerCode';
  static const failureReason = 'failureReason';
  static const retryExhausted = 'retryExhausted';
  static const fromVersion = 'fromVersion';
  static const toVersion = 'toVersion';
  static const step = 'step';
  static const rowCount = 'rowCount';
  static const tableCount = 'tableCount';
  static const check = 'check';
  static const repaired = 'repaired';
  static const expectedVersion = 'expectedVersion';
  static const actualVersion = 'actualVersion';
  static const tableName = 'tableName';
  static const errorRuntimeType = 'errorRuntimeType';
  static const errorDetail = 'detail';
  static const String operation = 'operation';
  static const String method = 'method';
  static const String host = 'host';
  static const String path = 'path';
  static const String statusCode = 'statusCode';
  static const String elapsedMs = 'elapsedMs';
  static const String dioType = 'dioType';
  static const String provider = 'provider';
  static const String modelId = 'modelId';
  static const String errorCode = 'errorCode';
  static const String entityType = 'entityType';
  static const String retryCount = 'retryCount';
  static const taskName = 'taskName';
  static const phase = 'phase';
  static const isolateErrorType = 'isolateErrorType';
  static const message = 'message';
  static const occurredAtEpochMs = 'occurredAtEpochMs';
  static const parseFailureReason = 'parseFailureReason';
}

Map<String, LogValue> migrationBoundaryFields({
  required int fromVersion,
  required int toVersion,
  required int step,
  Object? error,
}) {
  return {
    LogFields.fromVersion: LogValue.number(fromVersion),
    LogFields.toVersion: LogValue.number(toVersion),
    LogFields.step: LogValue.number(step),
    if (error != null) LogFields.errorRuntimeType: LogValue.errorType(error),
    if (error != null)
      LogFields.errorCode: LogValue.errorCode(
        stableDiagnosticErrorCode(error, 'storage'),
      ),
  };
}

/// Fields for a schema drift finding from the post-migration self-test.
///
/// [check] names what was wrong (`missing_table`, `missing_column`) and
/// [tableName] is a fixed identifier from our own schema, never user data.
Map<String, LogValue> migrationRepairFields({
  required int fromVersion,
  required int toVersion,
  required String tableName,
  required String check,
  required bool repaired,
}) {
  return {
    LogFields.fromVersion: LogValue.number(fromVersion),
    LogFields.toVersion: LogValue.number(toVersion),
    LogFields.tableName: LogValue.token(tableName),
    LogFields.check: LogValue.token(check),
    LogFields.repaired: LogValue.flag(repaired),
  };
}

Map<String, LogValue> migrationProgressFields({
  required int fromVersion,
  required int toVersion,
  required String step,
  int? rowCount,
  int? tableCount,
}) {
  return {
    LogFields.fromVersion: LogValue.number(fromVersion),
    LogFields.toVersion: LogValue.number(toVersion),
    LogFields.step: LogValue.token(step),
    if (rowCount != null) LogFields.rowCount: LogValue.count(rowCount),
    if (tableCount != null) LogFields.tableCount: LogValue.count(tableCount),
  };
}

Map<String, LogValue> restoreValidationFields({
  required String check,
  required int expectedVersion,
  required int actualVersion,
  String? tableName,
  Object? error,
}) {
  return {
    LogFields.check: LogValue.token(check),
    LogFields.expectedVersion: LogValue.number(expectedVersion),
    LogFields.actualVersion: LogValue.number(actualVersion),
    if (tableName != null) LogFields.tableName: LogValue.token(tableName),
    if (error != null) LogFields.errorRuntimeType: LogValue.errorType(error),
    if (error != null)
      LogFields.errorCode: LogValue.errorCode(
        stableDiagnosticErrorCode(error, 'storage'),
      ),
  };
}

Map<String, LogValue> apiRequestFailureFields({
  required String method,
  required String host,
  required String path,
  required int? statusCode,
  required Duration elapsed,
  required Enum dioExceptionType,
}) {
  return {
    LogFields.operation: LogValue.token('http_request'),
    LogFields.method: LogValue.token(method),
    // The interceptor supplies TelemetryBreadcrumbNormalizer's fixed labels,
    // never a raw hostname or URL path.
    LogFields.host: LogValue.token(host),
    LogFields.path: LogValue.token(path),
    if (statusCode != null) LogFields.statusCode: LogValue.number(statusCode),
    LogFields.elapsedMs: LogValue.elapsed(elapsed),
    LogFields.dioType: LogValue.token(enumToken(dioExceptionType.name)),
  };
}

Map<String, LogValue> apiProviderFailureFields({
  required String operation,
  required String provider,
  required String errorCode,
  String? modelId,
  int? statusCode,
  Enum? dioExceptionType,
}) {
  return {
    LogFields.operation: LogValue.token(operation),
    LogFields.provider: LogValue.token(provider),
    if (modelId != null) LogFields.modelId: LogValue.modelId(modelId),
    if (statusCode != null) LogFields.statusCode: LogValue.number(statusCode),
    if (dioExceptionType != null)
      LogFields.dioType: LogValue.token(enumToken(dioExceptionType.name)),
    LogFields.errorCode: LogValue.errorCode(errorCode),
  };
}

Map<String, LogValue> backupIsolateErrorFields({
  required String taskName,
  required String phase,
  required String errorCode,
  required String errorRuntimeType,
  required DateTime occurredAt,
}) => {
  LogFields.taskName: LogValue.token(taskName),
  LogFields.phase: LogValue.token(phase),
  LogFields.isolateErrorType: LogValue.errorCode(errorCode),
  LogFields.errorRuntimeType: LogValue.token(
    supportErrorTypes.contains(errorRuntimeType)
        ? errorRuntimeType
        : 'ApplicationError',
  ),
  'errorCode': LogValue.errorCode(errorCode),
  'messageOmitted': LogValue.flag(true),
  LogFields.occurredAtEpochMs: LogValue.number(
    occurredAt.millisecondsSinceEpoch,
  ),
};

Map<String, LogValue> backupIsolateJournalFailureFields({
  required Enum reason,
}) => {LogFields.parseFailureReason: LogValue.token(enumToken(reason.name))};

/// Describes structure only. No scalar argument value crosses this boundary.
/// Chunks obey the logger's 80-character field limit; the whole shape is 512.
Map<String, LogValue> toolArgumentRejectionFields({
  LogValue tool = const LogValue._('unknown_tool'),
  required String rejectionCode,
  required Object? arguments,
  required int rawLength,
  Map? schema,
  bool malformedJson = false,
}) {
  final shape = <String>{};
  var keys = 0;
  var structureTruncated = false;
  void add(String path, Object? value) =>
      shape.add('$path.${_jsonType(value)}');
  void object(Map value, String prefix) {
    structureTruncated |= value.length > 32;
    final entries = value.entries.take(32).toList()
      ..sort((a, b) => _shapeKey(a.key).compareTo(_shapeKey(b.key)));
    for (final entry in entries) {
      if (++keys > 32) break;
      add('$prefix${_shapeKey(entry.key)}', entry.value);
    }
  }

  if (arguments is Map) {
    structureTruncated |= arguments.length > 32;
    final entries = arguments.entries.take(32).toList()
      ..sort((a, b) => _shapeKey(a.key).compareTo(_shapeKey(b.key)));
    for (final entry in entries) {
      if (++keys > 32) break;
      final key = _shapeKey(entry.key);
      add(key, entry.value);
      final value = entry.value;
      if (value is Map) object(value, '$key.');
      if (value is List) {
        structureTruncated |= value.length > 32;
        for (final item in value.take(32)) {
          add('$key.item', item);
          if (item is Map) object(item, '$key.item.');
        }
      }
    }
  } else if (arguments is List) {
    structureTruncated |= arguments.length > 32;
    for (final item in arguments.take(32)) {
      add('item', item);
      if (item is Map) object(item, 'item.');
    }
  }
  final fingerprint = (shape.toList()..sort()).join('-');
  var end = fingerprint.length.clamp(0, 512);
  if (end < fingerprint.length) {
    final boundary = fingerprint.lastIndexOf('-', end);
    if (boundary > 0) end = boundary;
  }
  final bounded = fingerprint.substring(0, end);
  final missing = <String>{};
  String? offending;
  var visited = 0;
  void inspect(Map definition, Object? value, String path, int depth) {
    if (++visited > 64 || depth > 8) return;
    final alternatives = definition['anyOf'] ?? definition['oneOf'];
    if (alternatives is List && alternatives.isNotEmpty) {
      final candidates = alternatives.whereType<Map>().take(16).toList();
      // Pick a declared discriminator when available, otherwise describe the
      // first shape. Values are inspected only; none enter the log fields.
      final selected = candidates.where((candidate) {
        final properties = candidate['properties'];
        return value is Map &&
            properties is Map &&
            properties.entries.any(
              (entry) =>
                  entry.value is Map &&
                  (entry.value as Map)['enum'] is List &&
                  ((entry.value as Map)['enum'] as List).contains(
                    value[entry.key],
                  ),
            );
      }).firstOrNull;
      if (candidates.isNotEmpty) {
        inspect(selected ?? candidates.first, value, path, depth + 1);
      }
      return;
    }
    final type = definition['type'];
    final matches = switch (type) {
      'boolean' => value is bool,
      'integer' => value is int,
      'number' => value is num,
      'object' => value is Map,
      'array' => value is List,
      'string' => value is String,
      'null' => value == null,
      _ => true,
    };
    if (!matches) {
      offending ??= path;
      return;
    }
    if (value is num) {
      for (final key in [
        'minimum',
        'maximum',
        'exclusiveMinimum',
        'exclusiveMaximum',
      ]) {
        final bound = definition[key];
        if (bound is num &&
            switch (key) {
              'minimum' => value < bound,
              'maximum' => value > bound,
              'exclusiveMinimum' => value <= bound,
              _ => value >= bound,
            }) {
          offending ??= path;
        }
      }
    }
    final choices = definition['enum'];
    if (choices is List && !choices.contains(value)) offending ??= path;
    if (value is String || value is List) {
      final size = value is String ? value.length : (value as List).length;
      final minimum = definition[value is String ? 'minLength' : 'minItems'];
      final maximum = definition[value is String ? 'maxLength' : 'maxItems'];
      if (minimum is int && size < minimum ||
          maximum is int && size > maximum) {
        offending ??= path;
      }
    }
    if (value is Map) {
      final required = definition['required'];
      if (required is List) {
        for (final key in required.take(32)) {
          if (!value.containsKey(key)) {
            final field = '$path.${_shapeKey(key)}';
            missing.add(field);
            offending ??= field;
          }
        }
      }
      final properties = definition['properties'];
      for (final entry in value.entries.take(32)) {
        final child = properties is Map ? properties[entry.key] : null;
        final field = '$path.${_shapeKey(entry.key)}';
        if (child is Map) {
          inspect(child, entry.value, field, depth + 1);
        } else if (definition['additionalProperties'] == false) {
          offending ??= field;
        }
      }
    } else if (value is List && definition['items'] is Map) {
      for (final item in value.take(32)) {
        inspect(definition['items'] as Map, item, '$path.item', depth + 1);
      }
    }
  }

  if (schema != null) inspect(schema, arguments, 'root', 0);
  String clip(String value) => value.substring(0, value.length.clamp(0, 80));
  final missingText = (missing.toList()..sort()).join('-');
  return {
    'tool': tool,
    'errorCode': LogValue.errorCode(rejectionCode),
    'rootType': LogValue.token(
      malformedJson ? 'malformed' : _jsonType(arguments),
    ),
    'rawLength': LogValue.count(rawLength),
    'missingRequired': LogValue._(
      clip(missingText.isEmpty ? 'none' : missingText),
    ),
    'offendingPath': LogValue._(clip(offending ?? 'root')),
    'shapeTruncated': LogValue.flag(
      fingerprint.length > 512 ||
          keys > 32 ||
          structureTruncated ||
          missingText.length > 80 ||
          (offending?.length ?? 0) > 80,
    ),
    if (bounded.isEmpty) 'shape0': const LogValue._('empty'),
    for (var start = 0; start < bounded.length; start += 80)
      'shape${start ~/ 80}': LogValue._(
        bounded.substring(start, (start + 80).clamp(0, bounded.length)),
      ),
  };
}

// These fixed diagnostic vocabularies deliberately do not trust argument keys,
// supplied schemas (including remote tools), or identifier syntax. Extend them
// only with reviewed, source-declared names; dynamic names remain `other`.
const _toolDiagnosticProperties = {
  'absorbed_into',
  'action',
  'activate',
  'after',
  'already_collected',
  'amount',
  'annotate',
  'arguments',
  'around_message_id',
  'aspect_ratio',
  'at',
  'attributes',
  'backend',
  'background',
  'before',
  'body',
  'calls',
  'case_sensitive',
  'category',
  'char_limit',
  'checked',
  'choices',
  'clear',
  'code',
  'command',
  'config',
  'confirmation_token',
  'content',
  'content_base64',
  'context',
  'context_chars',
  'context_from',
  'continuation',
  'continuity',
  'count',
  'cursor',
  'detail',
  'dialog_id',
  'direction',
  'doc',
  'draft_id',
  'enabled_toolsets',
  'encoding',
  'evaluation_previous_goal',
  'evidence_ids',
  'exclude_session_ids',
  'expect_name',
  'fallback_backend',
  'file_content',
  'file_glob',
  'file_path',
  'flag',
  'full',
  'goal',
  'id',
  'image_url',
  'images',
  'input',
  'instructions',
  'interactive_only',
  'job_id',
  'key',
  'limit',
  'max_chars',
  'max_results',
  'memory',
  'merge',
  'message',
  'mode',
  'multi_select',
  'name',
  'names',
  'new_string',
  'new_text',
  'next_goal',
  'no_agent',
  'offset',
  'old_string',
  'old_text',
  'operations',
  'order',
  'output_mode',
  'output_path',
  'output_schema',
  'page_id',
  'parent',
  'path',
  'pattern',
  'paused',
  'paused_reason',
  'prompt',
  'prompt_text',
  'queries',
  'query',
  'question',
  'questions',
  'ref',
  'ref_gone',
  'reference_image_urls',
  'region',
  'reminder_id',
  'repeat',
  'replace_all',
  'role',
  'role_filter',
  'schedule',
  'scope_ref',
  'script',
  'session_id',
  'since_rev',
  'skills',
  'sort',
  'source',
  'status',
  'subagent_id',
  'submit',
  'tab_id',
  'target',
  'task',
  'tasks',
  'text',
  'timeout',
  'timeout_ms',
  'timeout_seconds',
  'title',
  'todos',
  'upscale',
  'url',
  'url_contains',
  'urls',
  'values',
  'window',
  'workdir',
  'x',
  'y',
};

String _shapeKey(Object? key) =>
    _toolDiagnosticProperties.contains(key) ? key as String : 'other';

String _jsonType(Object? value) => switch (value) {
  Map() => 'object',
  List() => 'array',
  String() => 'string',
  num() => 'number',
  bool() => 'bool',
  _ => 'null',
};

/// A declared code when available, otherwise a stable subsystem fallback.
/// Category comes from source-declared log events, never exception text.
String stableDiagnosticErrorCode(Object error, String category) =>
    switch (error) {
      LoggableError(:final errorCode) => errorCode,
      // SDK types keep their names in obfuscated builds, and a timeout is
      // the most useful single fact a code can carry.
      TimeoutException() => 'timeout',
      _ => unknownDiagnosticErrorCode(category),
    };

/// Classifies errors for session statistics.
String sessionStatsErrorBucket(Object? error) {
  if (error == null) return 'unknown';
  if (error is LoggableError) return error.errorCode;

  final errorStr = error.toString().toLowerCase();
  if (errorStr.contains('timeout')) return 'timeout';
  if (errorStr.contains('network') ||
      errorStr.contains('socket') ||
      errorStr.contains('connection')) {
    return 'network';
  }
  if (errorStr.contains('401') ||
      errorStr.contains('auth') ||
      errorStr.contains('api key')) {
    return 'auth';
  }
  if (errorStr.contains('429') || errorStr.contains('rate limit')) {
    return 'rate_limit';
  }
  if (errorStr.contains('context') && errorStr.contains('length')) {
    return 'context_length';
  }
  if (errorStr.contains('content') && errorStr.contains('policy')) {
    return 'content_policy';
  }
  if (errorStr.contains('500') || errorStr.contains('503')) {
    return 'server_error';
  }
  return 'other';
}

/// Fixed fallbacks stay readable when release identifiers are obfuscated.
String unknownDiagnosticErrorCode(String category) => switch (category) {
  'agent' => 'unknown_agent',
  'api' => 'unknown_api',
  'auth' => 'unknown_auth',
  'backup' => 'unknown_backup',
  'chat' => 'unknown_chat',
  'model' => 'unknown_model',
  'performance' => 'unknown_performance',
  'recovery' => 'unknown_recovery',
  'storage' => 'unknown_storage',
  'sync' => 'unknown_sync',
  'tools' => 'unknown_tools',
  'ui' => 'unknown_ui',
  _ => 'unknown_general',
};

/// Local exports need a stable code too; AppLogger supplies errorType from its
/// error argument. Preserve a typed cause when the failing layer has one.
Map<String, LogValue> asyncReadFailureFields(Object error) => {
  'errorCode': LogValue.errorCode(
    error is LoggableError ? error.errorCode : AppErrorCode.asyncReadFailed,
  ),
};

/// Download receipts carry only a policy token, correlation and aggregate counts.
Map<String, LogValue> downloadSaveFields({
  required int operationId,
  required String? mode,
  required Duration elapsed,
  required int byteCount,
}) => {
  'operationId': LogValue.count(operationId),
  if (mode != null) 'mode': LogValue.token(mode),
  'elapsedMs': LogValue.elapsed(elapsed),
  'byteCount': LogValue.count(byteCount),
};

/// Preserve version evidence as numbers; platform metadata is not token prose.
Map<String, LogValue> appVersionFields(
  String version, {
  String prefix = 'version',
}) {
  final components = version.split('+');
  final parts = components.first.split('.');
  return {
    if (components.length > 1)
      '${prefix}Build': LogValue.count(int.tryParse(components[1]) ?? 0),
    '${prefix}Major': LogValue.count(int.tryParse(parts.first) ?? 0),
    '${prefix}Minor': LogValue.count(
      parts.length > 1 ? int.tryParse(parts[1]) ?? 0 : 0,
    ),
    '${prefix}Patch': LogValue.count(
      parts.length > 2 ? int.tryParse(parts[2]) ?? 0 : 0,
    ),
  };
}

/// The result is unknown until a pinned owner-signed successor is verified.
Map<String, LogValue> pairingReconciliationFailureFields(
  Object error, {
  required String? binding,
  required String? invitationId,
  required LogValue reason,
}) => {
  'operation': LogValue.token('trusted_add'),
  'stage': LogValue.token('trusted_add'),
  'state': LogValue.token('reconciliation_unknown'),
  'gateway': LogValue.ref(LogRef.gateway(binding)),
  if (invitationId != null)
    'invitationId': LogValue.ref(LogRef.opaque(invitationId)),
  'errorRuntimeType': LogValue.errorType(error),
  'errorCode': LogValue.errorCode(AppErrorCode.e2ePairingOutcomeUnknown),
  'reason': reason,
};

/// Links card answer boundaries without recording labels, bodies or answer text.
/// Option IDs are an explicit protocol vocabulary, never arbitrary agent text.
Map<String, LogValue> hermesPromptAnswerFields({
  String? promptId,
  String? promptVersion,
  String? optionId,
  String? answerId,
  int? localMessageId,
  Duration? elapsed,
}) => {
  'stage': LogValue.token('answer'),
  'transport': LogValue.token('card'),
  if (promptId != null)
    'prompt': LogValue.ref(
      LogRef.opaque(promptId.replaceAll('.', ''), minLength: 14),
    ),
  if (promptVersion != null)
    'promptVersion': LogValue.ref(LogRef.opaque(promptVersion)),
  if (answerId != null) 'answer': LogValue.ref(LogRef.opaque(answerId)),
  if (localMessageId != null) 'localMessageId': LogValue.count(localMessageId),
  if (elapsed != null) 'durationMs': LogValue.elapsed(elapsed),
  if (optionId != null)
    'option': LogValue.token(switch (optionId) {
      'once' => 'once',
      'session' => 'session',
      'always' => 'always',
      'deny' => 'deny',
      'cancel' => 'cancel',
      'c0' => 'c0',
      'c1' => 'c1',
      'c2' => 'c2',
      'c3' => 'c3',
      'other' => 'other',
      _ => 'unrecognized',
    }),
};

/// Device-profile diagnostics contain outcomes only, never OS names or labels.
Map<String, LogValue> deviceProfileFailureFields(Object error, String stage) =>
    {
      'stage': LogValue.token(switch (stage) {
        'local' => 'local',
        'set' => 'set',
        'load' => 'load',
        'connect' => 'connect',
        'unsupported' => 'unsupported',
        _ => 'unknown',
      }),
      'errorRuntimeType': LogValue.errorType(error),
      'errorCode': LogValue.errorCode(
        error is TimeoutException
            ? AppErrorCode.providerTimeout
            : AppErrorCode.asyncReadFailed,
      ),
    };

/// Durations only: no file paths, contents, settings values or plugin results.
Map<String, LogValue> loggerStorageTimingFields(
  Map<String, Duration> phases,
  Duration total,
) => {
  for (final key in const [
    'directory',
    'fileOpen',
    'permissions',
    'versionRoll',
    'sizeRotation',
    'settings',
  ])
    if (phases[key] case final elapsed?) '${key}Ms': LogValue.elapsed(elapsed),
  'totalMs': LogValue.elapsed(total),
};

/// Separate startup owners; logger admission excludes auth and recovery.
Map<String, LogValue> loggerPhaseTimingFields(Map<String, Duration> steps) => {
  if (steps['logger'] case final elapsed?)
    'loggerAdmissionMs': LogValue.elapsed(elapsed),
  if (steps['preferences'] case final elapsed?)
    'loggerPreferencesMs': LogValue.elapsed(elapsed),
  if (steps['service_providers'] case final elapsed?)
    'loggerProvidersMs': LogValue.elapsed(elapsed),
  if (steps['keyring'] case final elapsed?)
    'loggerKeyringMs': LogValue.elapsed(elapsed),
  if (steps['retired_home_preference'] case final elapsed?)
    'loggerRetiredHomeMs': LogValue.elapsed(elapsed),
  if (steps['auth_restore'] case final elapsed?)
    'authRestoreMs': LogValue.elapsed(elapsed),
  if (steps['local_data'] case final elapsed?)
    'localDataRecoveryMs': LogValue.elapsed(elapsed),
  if (steps['auth_callbacks'] case final elapsed?)
    'authCallbacksMs': LogValue.elapsed(elapsed),
};

/// Content-free route and model identity for a definite model refusal.
Map<String, LogValue> modelRefusalFields({
  required String modelId,
  required bool freeTier,
  required String reasonDetail,
}) => {
  'model': LogValue.modelId(modelId),
  'accessMode': freeTier ? LogValue.token('free') : LogValue.token('own_key'),
  'reasonDetail': switch (reasonDetail) {
    'not_in_catalog' => LogValue.token('not_in_catalog'),
    'upstream_not_found' => LogValue.token('upstream_not_found'),
    'model_not_found' => LogValue.token('model_not_found'),
    _ => LogValue.token('unspecified'),
  },
};

/// Exact measurement vocabulary shared by local and remote log validation.
bool isFirstTokenField(String key, String value) => switch (key) {
  'route' => {'plain', 'agent'}.contains(value),
  'provider' => {
    'free',
    'openrouter',
    'openai',
    'google',
    'chatgpt',
    'self_hosted',
  }.contains(value),
  'firstTokenMs' => {'<1s', '1-2s', '2-4s', '4-8s', '>8s'}.contains(value),
  'promptTokens' => {'<1k', '1-4k', '4-16k', '>16k'}.contains(value),
  'toolCalls' => {'0', '1', '2+'}.contains(value),
  _ => false,
};

const agentSnapshotFlags = {
  'sshTargetsConfigured',
  'googleConnectorLinked',
  'mcpServersConfigured',
  'schedulesActive',
  'userSkillsPresent',
  'memoryNotesPresent',
  'browserSignedInSites',
  'tasksOpen',
  'projectsPresent',
};
const settingsSnapshotKeys = {
  ...agentSnapshotFlags,
  'syncEnabled',
  'appLockEnabled',
  'appLockMode',
  'lockOnBackground',
  'analyticsEnabled',
  'backupConfigured',
  'scheduledBackupEnabled',
  'agentNotificationsEnabled',
  'agentSemanticMemoryEnabled',
  'themeMode',
  'dynamicColorEnabled',
  'plan',
  'trail',
};

bool isSettingsSnapshotFields(Map<String, dynamic> fields) =>
    fields.length <= settingsSnapshotKeys.length &&
    fields.keys.every(settingsSnapshotKeys.contains) &&
    fields.entries.every(
      (entry) =>
          !agentSnapshotFlags.contains(entry.key) ||
          entry.value == 'true' ||
          entry.value == 'false' ||
          entry.value is bool,
    );
