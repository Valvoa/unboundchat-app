// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:drift/native.dart' show SqliteException;
import 'package:drift/isolate.dart' show DriftRemoteException;

import '../../../core/errors/exceptions.dart';
import '../../../core/utils/sensitive_data_redactor.dart';
import '../../../features/agent/domain/agent_capability.dart';
import 'agent_tool_fault.dart';
import '../../privacy/ai_transfer_client_admission.dart';
import 'agent_trace.dart';

/// Stable cause facts. Raw cause text belongs only in the private trace.
class AgentFault {
  /// Creates classified cause facts.
  const AgentFault(
    this.code,
    this.stage,
    this.origin,
    this.message, {
    this.policyDenied = false,
    this.unknownEffect = false,
    this.producerCode,
    this.failureReason,
    this.retryExhausted = false,
  });

  /// Content-free fault code.
  final String code;

  /// Execution stage.
  final AgentFaultStage stage;

  /// Stable location, optionally including a schema field name.
  final String origin;

  /// Private cause, never sent to the fault sink or logger.
  final String message;

  /// A policy rather than the user refused the request.
  final bool policyDenied;

  /// Execution may still have an effect.
  final bool unknownEffect;

  /// Original producer cause from a fixed diagnostic vocabulary.
  final String? producerCode;

  /// Bounded detail when the shared code groups more specific failures.
  final String? failureReason;

  /// The producer exhausted its per-turn retry allowance.
  final bool retryExhausted;

  /// A deadline is an unknown outcome even for tools returning an error.
  bool get timedOut =>
      stage == AgentFaultStage.timeout ||
      const {
        AgentFaultCode.timeout,
        AgentFaultCode.codeTimeout,
        AgentFaultCode.browserActionTimeout,
        AppErrorCode.browserNativeActionTimeout,
      }.contains(code);
}

/// Classifies typed exceptions and structured results without release type names.
abstract final class AgentFaultClassifier {
  /// Maps an exception while retaining its private cause.
  /// A caller's known [fallbackCode] precedes generic exception-type codes,
  /// but never replaces a recognized cause (including storage sub-reasons).
  static AgentFault exception(
    Object error, {
    String origin = 'tool.execute',
    String? fallbackCode,
  }) {
    // Background Drift connections relay the typed native cause. Classify
    // that cause so disk/permission recovery survives the isolate boundary.
    if (error is DriftRemoteException) {
      return exception(
        error.remoteCause,
        origin: origin,
        fallbackCode: fallbackCode,
      );
    }
    if (error is AiTransferAdmissionException) {
      return AgentFault(
        AgentFaultCode.permissionDenied,
        AgentFaultStage.permission,
        'tool.privacy_policy',
        error.toString(),
        policyDenied: true,
      );
    }
    if (error is DioException) {
      if (error.type == DioExceptionType.cancel) {
        return _fault(AgentFaultCode.cancelled, error, origin);
      }
      if (const {
        DioExceptionType.connectionTimeout,
        DioExceptionType.sendTimeout,
        DioExceptionType.receiveTimeout,
      }.contains(error.type)) {
        return _fault(AgentFaultCode.timeout, error, origin);
      }
      if (error.type == DioExceptionType.badCertificate) {
        return _fault(AgentFaultCode.tlsFailed, error, origin);
      }
      final status = error.response?.statusCode;
      if (status != null && status >= 400) {
        return _fault(httpCode(status), error, origin);
      }
      if (error.error case final Object cause) {
        return exception(cause, origin: origin, fallbackCode: fallbackCode);
      }
      if (error.type == DioExceptionType.connectionError) {
        return _fault(AgentFaultCode.networkUnreachable, error, origin);
      }
      return _fault(
        fallbackCode ?? AgentFaultCode.transportCauseMissing,
        error,
        origin,
      );
    }
    if (error is FileSystemException) {
      // Android uses bionic/POSIX errno. Never infer causes from OS prose or
      // paths: permissions alone cannot distinguish scoped storage from SAF.
      final reason = Platform.isWindows
          ? switch (error.osError?.errorCode) {
              39 || 112 => 'disk_full',
              5 => 'access_denied',
              2 || 3 => 'missing_path',
              32 || 33 => 'file_busy',
              19 => 'read_only',
              123 => 'invalid_path',
              4 => 'handle_limit',
              1117 => 'filesystem_io',
              _ => 'filesystem_error',
            }
          : switch (error.osError?.errorCode) {
              28 || 122 => 'disk_full',
              1 || 13 => 'access_denied',
              2 => 'missing_path',
              16 || 26 => 'file_busy',
              30 => 'read_only',
              20 || 21 => 'invalid_path',
              23 || 24 => 'handle_limit',
              5 => 'filesystem_io',
              _ => 'filesystem_error',
            };
      return _storageFault(reason, error, origin);
    }
    if (error is SqliteException) {
      return _storageFault(
        switch (error.resultCode) {
          3 => 'access_denied',
          5 || 6 => 'sqlite_busy',
          14 => 'sqlite_cannot_open',
          8 => 'read_only',
          10 => 'sqlite_io',
          11 || 26 => 'sqlite_corrupt',
          13 => 'disk_full',
          19 => 'sqlite_constraint',
          _ => 'sqlite_error',
        },
        error,
        origin,
      );
    }
    if (error is LoggableError &&
        error.errorCode == AppErrorCode.browserNativeActionTimeout) {
      return _fault(AppErrorCode.browserNativeActionTimeout, error, origin);
    }
    if (error is TimeoutException) {
      return _fault(AgentFaultCode.timeout, error, origin);
    }
    if (error is AgentCapabilityCancelledException) {
      return _fault(AgentFaultCode.cancelled, error, origin);
    }
    if (error is TlsException) {
      return _fault(AgentFaultCode.tlsFailed, error, origin);
    }
    if (error is SocketException) {
      final dns =
          error.message.toLowerCase().contains('host lookup') ||
          error.message.toLowerCase().contains('name or service not known');
      return _fault(
        dns ? AgentFaultCode.dnsFailed : AgentFaultCode.networkUnreachable,
        error,
        origin,
      );
    }
    if (error is ArgumentError) {
      final field = _field(error.name);
      return AgentFault(
        AgentFaultCode.argumentsInvalid,
        AgentFaultStage.arguments,
        '$origin.arguments.$field',
        '$field: ${error.message}',
      );
    }
    if (error is FormatException || error is TypeError) {
      return AgentFault(
        AgentFaultCode.argumentsInvalid,
        AgentFaultStage.arguments,
        '$origin.arguments',
        error is FormatException ? error.message : 'Invalid argument type',
      );
    }
    if (error is LoggableError) {
      final code = tokenCode(error.errorCode);
      return code == AgentFaultCode.storageFailed
          ? _storageFault(_storageTokenReason(error.errorCode), error, origin)
          : _fault(
              code == AgentFaultCode.unknown
                  ? fallbackCode ?? AgentFaultCode.causeUnmapped
                  : code,
              error,
              origin,
              policy:
                  error.errorCode ==
                  AppErrorCode.providerContentPolicyViolation,
            );
    }
    return _fault(
      fallbackCode ??
          switch (error) {
            StateError() => AgentFaultCode.stateInvalid,
            UnsupportedError() => AgentFaultCode.operationUnsupported,
            Error() => AgentFaultCode.runtimeError,
            Exception() => AgentFaultCode.exceptionUntyped,
            _ => AgentFaultCode.thrownValue,
          },
      error,
      origin,
    );
  }

  /// Maps a status without constructing codes from server text.
  static String httpCode(int status) => switch (status) {
    400 => AgentFaultCode.http400,
    401 => AgentFaultCode.http401,
    403 => AgentFaultCode.http403,
    404 => AgentFaultCode.http404,
    429 => AgentFaultCode.http429,
    >= 500 => AgentFaultCode.http5xx,
    _ => AgentFaultCode.http4xx,
  };

  /// Reads the validator's field paths; values never enter the origin.
  static AgentFault arguments(List<String> problems) {
    final problem = problems.first;
    final missing = problem.endsWith(' is required');
    final field = problem.contains('unknown field:')
        ? 'unknown_field'
        : _argumentPath(problem) ?? 'unknown';
    return AgentFault(
      missing
          ? AgentFaultCode.argumentsMissing
          : AgentFaultCode.argumentsInvalid,
      AgentFaultStage.arguments,
      'kernel.arguments.$field',
      problems.join('; '),
    );
  }

  static String? _argumentPath(String problem) => RegExp(
    r'^\$\.([a-zA-Z_][a-zA-Z0-9_.\[\]]*)',
  ).firstMatch(problem)?.group(1);

  // Keep the existing detail in the private trace and its user-shared export.
  static String _traceOrigin(AgentFault? fault) {
    if (fault == null) return 'tool.result';
    if (fault.origin != 'kernel.arguments.unknown_field') return fault.origin;
    final problem = fault.message.split('; ').first;
    final field =
        _argumentPath(problem) ??
        RegExp(
          r'unknown field: ([a-zA-Z_][a-zA-Z0-9_]*)',
        ).firstMatch(problem)?.group(1) ??
        'unknown';
    return 'kernel.arguments.$field';
  }

  /// Reads structured cause fields before falling back to known legacy tokens.
  static AgentFault? result(
    Map<String, Object?> data, {
    String? error,
    String toolName = '',
    String origin = 'tool.result',
  }) {
    final raw = data['error'];
    final failed =
        error != null ||
        raw != null && raw != false && raw != '' ||
        data['outcome_unknown'] == true ||
        data['cancelled'] == true ||
        const {'error', 'failed'}.contains(data['status']) ||
        const {
          'timed_out',
          'timeout',
          AppErrorCode.outcomeUnknown,
        }.contains(data['error_type']);
    if (!failed) return null;
    final message =
        error ??
        (raw is Map ? raw['message']?.toString() : raw?.toString()) ??
        data['error_type']?.toString() ??
        'Unknown outcome';
    var token =
        data['error_code'] ??
        data['code'] ??
        data['error_type'] ??
        data['failure_category'];
    // Legacy recall results put a fixed token directly in `error`. Accept
    // exact allowlisted tokens only; arbitrary prose stays a missing cause.
    if (token == null &&
        raw is String &&
        tokenCode(raw) != AgentFaultCode.unknown) {
      token = raw;
    }
    final httpStatus =
        data['http_status'] ?? data['status_code'] ?? data['httpStatus'];
    var code = data['cancelled'] == true
        ? AgentFaultCode.cancelled
        : httpStatus is int && httpStatus >= 400
        ? httpCode(httpStatus)
        : tokenCode(token);
    if (code == AgentFaultCode.unknown) {
      code = tokenCode(data['error_type']);
    }
    if (code == AgentFaultCode.unknown) {
      code = tokenCode(data['failure_category']);
    }
    if (toolName == 'execute_code' || toolName == 'v2_execute_code') {
      if (code == AgentFaultCode.timeout) {
        code = AgentFaultCode.codeTimeout;
      } else if (code != AgentFaultCode.cancelled && raw is Map) {
        code =
            const {
              'Unavailable',
              'WorkerError',
              'WorkerStartError',
              'WorkerPolicyError',
            }.contains(raw['name'])
            ? AgentFaultCode.sandboxFailed
            : raw['name'] == 'SyntaxError' || raw['type'] == 'SyntaxError'
            ? AgentFaultCode.codeSyntaxError
            : AgentFaultCode.codeRuntimeError;
      }
    }
    if (code == AgentFaultCode.unknown) {
      if (message.toLowerCase().contains('permission denied')) {
        code = AgentFaultCode.permissionDenied;
      }
    }
    if (code == AgentFaultCode.unknown) {
      code =
          token == null &&
              data['error_type'] == null &&
              data['failure_category'] == null
          ? AgentFaultCode.causeMissing
          : AgentFaultCode.causeUnmapped;
    }
    if (token == 'blocked_url_host') {
      // Reuse the registered host-safety code, retaining the exact policy
      // reason in the content-free origin sent to logs and the fault sink.
      return _fault(code, message, '$origin.blocked_url_host', policy: true);
    }
    if (code == AgentFaultCode.storageFailed) {
      final storageToken = [
        token,
        data['error_type'],
        data['failure_category'],
      ].firstWhere((value) => tokenCode(value) == code);
      return _storageFault(
        _storageTokenReason(storageToken),
        message,
        origin,
        uncertain: data['outcome_unknown'] == true,
      );
    }
    if (token == 'navigation_timeout') {
      return AgentFault(
        code,
        AgentFaultStage.timeout,
        origin,
        message,
        unknownEffect: true,
      );
    }
    return _fault(
      code,
      message,
      origin,
      policy: data['policy_denied'] == true,
      uncertain: data['outcome_unknown'] == true,
      producer: token,
      failureReason: data['failure_reason'],
      retryExhausted: data['retry_exhausted'] == true,
    );
  }

  /// Prefers the kernel's cause before deliberate model-facing substitution.
  static final _capabilityFaults = Expando<AgentFault>();

  static AgentFault? capability(AgentCapabilityResult value, String toolName) {
    return _capabilityFaults[value] ??= _classifyCapability(value, toolName);
  }

  static AgentFault? _classifyCapability(
    AgentCapabilityResult value,
    String toolName,
  ) => value.faultCode == null
      ? result(
          value.data,
          error: value.error,
          toolName: toolName,
          origin: 'kernel.result',
        )
      : AgentFault(
          value.faultCode == AgentFaultCode.unknown
              ? AgentFaultCode.causeUnmapped
              : value.faultCode!,
          AgentFaultStage.values.byName(value.faultStage ?? 'execute'),
          value.errorOrigin ?? 'kernel.execute',
          value.errorCause ?? value.error ?? '',
          policyDenied: value.policyDenied,
          unknownEffect: value.unknownEffect,
          producerCode: AgentToolFaultDiagnostics.producer(
            value.data['error_code'],
          ),
          failureReason: AgentToolFaultDiagnostics.reason(
            value.data['failure_reason'],
          ),
          retryExhausted: value.data['retry_exhausted'] == true,
        );

  /// Maps stable application codes and the kernel's existing taxonomy.
  static String tokenCode(Object? token) => switch (token) {
    AppErrorCode.providerContextLengthExceeded =>
      AgentFaultCode.modelContextOverflow,
    AppErrorCode.providerContentPolicyViolation =>
      AgentFaultCode.permissionDenied,
    AppErrorCode.providerModelNotFound => AgentFaultCode.notFound,
    AppErrorCode.providerFreeTierBusy ||
    AppErrorCode.providerFreeTierClientLimit ||
    AppErrorCode.providerFreeTierNamingLimit => AgentFaultCode.rateLimited,
    AppErrorCode.providerFreeTierAttachmentLimit ||
    // OpenRouter uses this code only for responseTooLarge, not general SSE parsing.
    AppErrorCode.apiSseProtocolViolation => AgentFaultCode.tooLarge,
    AppErrorCode.providerFreeTierBadRequest => AgentFaultCode.argumentsInvalid,
    AppErrorCode.providerFreeTierUnavailable ||
    AppErrorCode.providerApiError ||
    // The exception identifies the provider boundary, but supplies no finer cause.
    AppErrorCode.apiUnclassified => AgentFaultCode.modelProviderError,
    'browser_session_busy' || AppErrorCode.agentBrowserSessionBusy =>
      AppErrorCode.agentBrowserSessionBusy,
    'invalid_session_id' ||
    'browser_session_not_found' ||
    AppErrorCode.agentBrowserSessionNotFound =>
      AppErrorCode.agentBrowserSessionNotFound,
    'browser_page_bridge_unavailable' ||
    AppErrorCode.agentBrowserPageBridgeUnavailable =>
      AppErrorCode.agentBrowserPageBridgeUnavailable,
    AppErrorCode.browserNativeBoundaryUnavailable ||
    AppErrorCode.browserNativeSessionMissing ||
    AppErrorCode.browserNativeInvalidRequest ||
    AppErrorCode.browserNativeQueueFull ||
    AppErrorCode.browserNativeDocumentChanged ||
    AppErrorCode.browserNativeActionUnknown ||
    AppErrorCode.browserNativeReplyInvalid ||
    AppErrorCode.browserNativeCancelled ||
    AppErrorCode.browserNativeActionTimeout ||
    AppErrorCode.browserNativeFailure => token as String,
    // These tokens are produced by the guarded web/PDF/image readers. Keep
    // their structured causes rather than trying to infer them from prose.
    AppErrorCode.webHttpNotFound ||
    AppErrorCode.webPageNotFound => AgentFaultCode.http404,
    AppErrorCode.webHttpForbidden => AgentFaultCode.http403,
    AppErrorCode.webHttpRateLimited => AgentFaultCode.http429,
    AppErrorCode.webHttpServerError => AgentFaultCode.http5xx,
    AppErrorCode.webHttpGone ||
    AppErrorCode.webHttpError => AgentFaultCode.http4xx,
    AppErrorCode.webInvalidUrl ||
    'web_extract_invalid_request' ||
    'pdf_invalid_request' ||
    'pdf_invalid_offset' ||
    'pdf_invalid_page' ||
    AppErrorCode.webRedirectInvalid => AgentFaultCode.argumentsInvalid,
    AppErrorCode.webRedirectPermissionRequired ||
    AppErrorCode.webUrlContainsSecret ||
    AppErrorCode.webHostUnresolvedOrBlocked ||
    AppErrorCode.urlFetchProxyNotAllowed ||
    AppErrorCode.urlFetchConnectionTargetMismatch =>
      AgentFaultCode.permissionDenied,
    AppErrorCode.urlFetchNoPublicAddress => AgentFaultCode.dnsFailed,
    AppErrorCode.webNetworkFailed => AgentFaultCode.networkUnreachable,
    AppErrorCode.webPageTooLarge ||
    AppErrorCode.webPdfTooLarge ||
    'pdf_output_limit' ||
    'image_too_large' => AgentFaultCode.tooLarge,
    AppErrorCode.webUnsupportedContentType ||
    AppErrorCode.webBinaryContent ||
    'pdf_encrypted' ||
    'pdf_unsupported_resource' ||
    'image_unsupported_format' => AgentFaultCode.unsupportedFormat,
    AppErrorCode.webResponseFormatInvalid ||
    AppErrorCode.webParserFailed ||
    AppErrorCode.webPdfInvalidContent ||
    'pdf_invalid_result' ||
    'pdf_malformed' ||
    'pdf_unreadable' => AgentFaultCode.parseFailed,
    'pdf_read_unavailable' => AgentFaultCode.sandboxFailed,
    'pdf_read_timed_out' => AgentFaultCode.timeout,
    AppErrorCode.webExtractCacheUnavailable ||
    'pdf_source_changed' ||
    AppErrorCode.workspaceRevisionConflict ||
    AppErrorCode.workspaceMountUnavailable => AgentFaultCode.storageFailed,
    AppErrorCode.workspacePathInvalid => AgentFaultCode.argumentsInvalid,
    AppErrorCode.workspaceIsDirectory ||
    AppErrorCode.workspaceBinaryFile => AgentFaultCode.unsupportedFormat,
    // Existing bounded domain outcomes with no equivalent in the shared taxonomy.
    // Whitelist literals only: arbitrary tool/server values never become codes.
    'earlier_result_not_retained' ||
    AppErrorCode.webEmptyContent ||
    AppErrorCode.webRedirectLimit ||
    AppErrorCode.outcomeUnknown ||
    AppErrorCode.webCleanupFailed ||
    AppErrorCode.webExtractFailed ||
    'image_fetch_failed' ||
    'image_cleanup_failed' => token as String,
    AgentFaultCode.skillCatalogMismatch ||
    AgentFaultCode.causeMissing ||
    AgentFaultCode.causeUnmapped ||
    AgentFaultCode.transportCauseMissing ||
    AgentFaultCode.stateInvalid ||
    AgentFaultCode.operationUnsupported ||
    AgentFaultCode.exceptionUntyped ||
    AgentFaultCode.runtimeError ||
    AgentFaultCode.thrownValue ||
    AgentFaultCode.traceCauseMissing ||
    AgentFaultCode.budgetExhausted => token as String,
    'arguments_missing' || 'missing_input' => AgentFaultCode.argumentsMissing,
    'invalid_time_bound' ||
    'ssh_target_invalid' ||
    'ssh_arguments_invalid' ||
    'ssh_source_invalid' ||
    'ssh_process_action_invalid' ||
    'browser_invalid_request' ||
    'invalid_arguments' ||
    'arguments_invalid' ||
    'invalid_request' ||
    AppErrorCode.providerInvalidRequest => AgentFaultCode.argumentsInvalid,
    'needs_approval' ||
    'permission_denied' ||
    'permission_not_confirmed' ||
    'capability_execution_scope_missing' ||
    'capability_not_advertised' ||
    'capability_tier_mismatch' => AgentFaultCode.permissionDenied,
    'cancelled' ||
    'canceled' ||
    'user_cancelled' ||
    'interrupted' ||
    AppErrorCode.agentCapabilityCancelled => AgentFaultCode.cancelled,
    'timeout' ||
    'timed_out' ||
    AppErrorCode.webDeadlineExceeded ||
    AppErrorCode.providerTimeout => AgentFaultCode.timeout,
    'network' ||
    'network_unreachable' ||
    'transient_network' ||
    AppErrorCode.mcpUnreachable ||
    AppErrorCode.providerNetworkError => AgentFaultCode.networkUnreachable,
    'dns_failed' || 'dns_lookup_failed' => AgentFaultCode.dnsFailed,
    'tls_failed' => AgentFaultCode.tlsFailed,
    'rate_limited' ||
    'rate_limit' ||
    AppErrorCode.providerRateLimited => AgentFaultCode.rateLimited,
    'session_not_found' ||
    'message_not_found' ||
    'ssh_process_not_found' ||
    'not_found' ||
    'file_not_found' ||
    'item_not_found' ||
    AppErrorCode.workspaceNotFound => AgentFaultCode.notFound,
    'too_large' || AppErrorCode.workspaceTooLarge => AgentFaultCode.tooLarge,
    'blocked_url_host' || AppErrorCode.agentBrowserHostBlockedOrUnresolved =>
      AppErrorCode.agentBrowserHostBlockedOrUnresolved,
    'unsupported_format' ||
    'unsupported_operation' ||
    'unsupported_mime_type' => AgentFaultCode.unsupportedFormat,
    'parse_failed' ||
    AppErrorCode.mcpProtocolError => AgentFaultCode.parseFailed,
    'sandbox_failed' ||
    AppErrorCode.agentRuntimeContextMissing ||
    'runtime_context_missing' => AgentFaultCode.sandboxFailed,
    'code_syntax_error' => AgentFaultCode.codeSyntaxError,
    'code_runtime_error' => AgentFaultCode.codeRuntimeError,
    'code_timeout' => AgentFaultCode.codeTimeout,
    'navigation_failed' ||
    'navigation_timeout' ||
    'browser_navigation_failed' => AgentFaultCode.browserNavigationFailed,
    'action_timeout' ||
    'browser_action_timeout' => AgentFaultCode.browserActionTimeout,
    'element_not_found' ||
    'invalid_element_id' ||
    'stale_ref' ||
    'STALE_REF' ||
    AppErrorCode.tabUnknown ||
    'browser_target_missing' ||
    'target_not_found' ||
    'browser_link_not_found' ||
    'browser_submit_control_not_found' => AgentFaultCode.browserTargetMissing,
    AppErrorCode.providerFreeTierExhausted ||
    AppErrorCode.providerPaymentRequired ||
    'quota_exhausted' => AgentFaultCode.quotaExhausted,
    AppErrorCode.agentSkillRevisionConflict ||
    AppErrorCode.agentSessionSqlFailed ||
    'storage_failed' => AgentFaultCode.storageFailed,
    'http_400' => AgentFaultCode.http400,
    'http_401' ||
    AppErrorCode.providerAuthenticationFailed => AgentFaultCode.http401,
    'http_403' => AgentFaultCode.http403,
    'http_404' => AgentFaultCode.http404,
    'http_429' => AgentFaultCode.http429,
    'http_4xx' => AgentFaultCode.http4xx,
    'http_5xx' ||
    AppErrorCode.providerServiceUnavailable => AgentFaultCode.http5xx,
    _ => AgentFaultCode.unknown,
  };

  // Origin already travels through capability results, tool captures and the
  // content-free fault sink. Keeping the reason there avoids losing it when a
  // public adapter deliberately replaces a tool's private error body.
  static AgentFault _storageFault(
    String reason,
    Object error,
    String origin, {
    bool uncertain = false,
  }) => _fault(
    AgentFaultCode.storageFailed,
    error,
    '$origin.storage.$reason',
    uncertain: uncertain,
  );

  static String _storageTokenReason(Object? token) => switch (token) {
    AppErrorCode.agentSkillRevisionConflict => 'skill_revision_conflict',
    AppErrorCode.workspaceRevisionConflict => 'revision_conflict',
    AppErrorCode.workspaceMountUnavailable => 'mount_unavailable',
    AppErrorCode.webExtractCacheUnavailable => 'cache_unavailable',
    'pdf_source_changed' => 'source_changed',
    AppErrorCode.agentSessionSqlFailed => 'sqlite_error',
    _ => 'unspecified',
  };

  /// Reads only our fixed storage suffixes; tool-controlled prose is refused.
  static String? storageReason(String? origin) {
    final reason = origin?.split('.storage.').last;
    return AgentToolFaultDiagnostics.storageReasons.contains(reason) &&
            (origin?.contains('.storage.') ?? false)
        ? reason
        : null;
  }

  static AgentFault _fault(
    String code,
    Object error,
    String origin, {
    bool policy = false,
    bool uncertain = false,
    Object? producer,
    Object? failureReason,
    bool retryExhausted = false,
  }) => AgentFault(
    code,
    code == AgentFaultCode.permissionDenied ||
            code == AppErrorCode.agentBrowserHostBlockedOrUnresolved
        ? AgentFaultStage.permission
        : const {
            AgentFaultCode.timeout,
            AgentFaultCode.codeTimeout,
            AgentFaultCode.browserActionTimeout,
            AppErrorCode.browserNativeActionTimeout,
          }.contains(code)
        ? AgentFaultStage.timeout
        : AgentFaultStage.execute,
    origin,
    error.toString(),
    producerCode: AgentToolFaultDiagnostics.producer(
      producer ?? (error is LoggableError ? error.errorCode : null),
    ),
    failureReason: AgentToolFaultDiagnostics.reason(failureReason),
    retryExhausted: retryExhausted,
    policyDenied:
        policy || code == AppErrorCode.agentBrowserHostBlockedOrUnresolved,
    unknownEffect:
        uncertain ||
        const {
          AgentFaultCode.timeout,
          AgentFaultCode.codeTimeout,
          AgentFaultCode.browserActionTimeout,
          AppErrorCode.browserNativeActionTimeout,
          AppErrorCode.browserNativeActionUnknown,
          AppErrorCode.browserNativeDocumentChanged,
          AppErrorCode.browserNativeReplyInvalid,
        }.contains(code),
  );

  static String _field(String? name) =>
      name != null && RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]{0,47}$').hasMatch(name)
      ? name
      : 'unknown';
}

/// One call-local capture. Zones keep concurrent and nested causes separate.
class AgentToolCapture {
  /// Starts a public call; the writer owns argument redaction and bounds.
  AgentToolCapture({
    required this.trace,
    required this.callId,
    required this.name,
    required Map<String, Object?> arguments,
    required this.sink,
    this.toolLabel = AgentToolLabel.unknown,
    this.parentCallId,
    this.modelId,
    String? providerId,
  }) : providerId = providerId?.toLowerCase() {
    trace.record(
      AgentTraceKind.toolCall,
      name: name,
      callId: callId,
      parentCallId: parentCallId,
      data: {'arguments': arguments},
    );
  }
  static final _key = Object();

  /// Current public call, including when executing inside the kernel.
  static AgentToolCapture? get current =>
      Zone.current[_key] as AgentToolCapture?;

  /// Trace destination.
  final AgentRunTrace trace;

  /// Public call identity.
  final String callId;

  /// Public tool name.
  final String name;

  /// Enclosing code cell or native batch.
  final String? parentCallId;

  /// Requesting model.
  final String? modelId;

  /// Model provider.
  final String? providerId;

  /// Content-free reporting destination, read when a fault occurs.
  final AgentToolFaultSink Function() sink;

  /// The diagnostic tool label resolved when this call started.
  final AgentToolLabel toolLabel;
  final Stopwatch _clock = Stopwatch()..start();
  AgentFault? _fault;
  int _attempt = 1;
  bool _finished = false;
  final Set<AgentFault> _kernelReports = Set.identity();

  /// The kernel owns the immediate event; this capture owns remote delivery.
  /// Identity is invocation-local, so equal codes never hide a later failure.
  void kernelReported(
    AgentFault fault, {
    required int durationMs,
    int attempt = 1,
  }) {
    if (_finished || !_kernelReports.add(fault)) return;
    if (fault.code == AgentFaultCode.cancelled ||
        fault.code == AgentFaultCode.permissionDenied && !fault.policyDenied) {
      return;
    }
    _report(fault, durationMs: durationMs, attempt: attempt);
  }

  void _report(
    AgentFault fault, {
    required int durationMs,
    required int attempt,
  }) {
    sink().report(
      AgentToolFault(
        toolLabel: toolLabel,
        faultCode: fault.code,
        stage: fault.stage,
        durationMs: durationMs,
        attempt: attempt,
        modelId: modelId,
        providerId: providerId,
        unknownEffect: fault.unknownEffect,
        origin: fault.origin,
        producerCode: fault.producerCode,
        failureReason: fault.failureReason,
        retryExhausted: fault.retryExhausted,
      ),
    );
  }

  /// Length before the public result budget clipped or spilled the body.
  int? originalResultChars;

  /// Whether dispatch began before cancellation.
  bool dispatched = false;

  /// Runs work with this call's private cause context.
  T run<T>(T Function() work) => runZoned(work, zoneValues: {_key: this});

  /// Preserves a cause even when the model gets deliberate generic prose.
  void cause(AgentFault fault, {int attempt = 1}) {
    if (_finished) return;
    _fault = fault.code == AgentFaultCode.unknown
        ? AgentFault(
            AgentFaultCode.causeUnmapped,
            fault.stage,
            fault.origin,
            fault.message,
            policyDenied: fault.policyDenied,
            unknownEffect: fault.unknownEffect,
          )
        : fault;
    _attempt = attempt;
  }

  /// Keeps retry count even when the final attempt succeeds.
  void recordAttempt(int attempt) {
    if (!_finished) {
      _attempt = attempt;
    }
  }

  /// Emits exactly one terminal result and its content-free fault, if needed.
  void finish({
    required AgentTraceStatus status,
    required String result,
    bool unknownEffect = false,
    int? originalChars,
    int? durationMs,
  }) {
    if (_finished) return;
    _finished = true;
    _clock.stop();
    var fault = _fault;
    if (status != AgentTraceStatus.ok && fault == null) {
      Object? decoded;
      try {
        decoded = jsonDecode(result);
        // log-hygiene: ignore prose cause is recorded in the terminal private trace below
      } on FormatException {
        // Prose is itself the visible cause; it is kept in the private trace.
        decoded = {'error': result};
      }
      fault = AgentFaultClassifier.result(
        decoded is Map ? Map<String, Object?>.from(decoded) : {'error': result},
        toolName: name,
      );
    }
    if (status != AgentTraceStatus.cancelled &&
        status != AgentTraceStatus.ok &&
        fault?.timedOut == true) {
      status = AgentTraceStatus.timeout;
    }
    if (status != AgentTraceStatus.ok &&
        fault?.code == AgentFaultCode.cancelled) {
      status = AgentTraceStatus.cancelled;
    }
    if (status != AgentTraceStatus.cancelled &&
        status != AgentTraceStatus.ok &&
        fault?.code == AgentFaultCode.permissionDenied) {
      status = AgentTraceStatus.denied;
    }
    if (status == AgentTraceStatus.cancelled) {
      fault = AgentFault(
        AgentFaultCode.cancelled,
        AgentFaultStage.execute,
        'tool.cancelled',
        result,
      );
    } else if (status == AgentTraceStatus.timeout && fault?.timedOut != true) {
      fault = AgentFault(
        AgentFaultCode.timeout,
        AgentFaultStage.timeout,
        'tool.deadline',
        fault?.message ?? result,
        unknownEffect: true,
      );
    }
    unknownEffect |= fault?.unknownEffect ?? false;
    final elapsedMs = durationMs ?? _clock.elapsedMilliseconds;
    final text = SensitiveDataRedactor.redactBounded(result, maxChars: 16000);
    final rawChars = originalChars ?? originalResultChars ?? result.length;
    final original = rawChars > result.length ? rawChars : result.length;
    trace.record(
      AgentTraceKind.toolResult,
      status: status,
      name: name,
      callId: callId,
      parentCallId: parentCallId,
      attempt: _attempt,
      durationMs: elapsedMs,
      faultCode: status == AgentTraceStatus.ok
          ? null
          : fault?.code ?? AgentFaultCode.traceCauseMissing,
      errorMessage: status == AgentTraceStatus.ok
          ? null
          : SensitiveDataRedactor.redactBounded(
              fault?.message ?? result,
              maxChars: 700,
            ),
      errorOrigin: status == AgentTraceStatus.ok
          ? null
          : AgentFaultClassifier._traceOrigin(fault),
      data: {
        'result': text,
        'originalChars': original,
        'storedChars': text.length,
        'truncated': original > text.length,
        'unknownEffect': unknownEffect,
      },
    );
    if (!_kernelReports.contains(fault) &&
        (status == AgentTraceStatus.error ||
            status == AgentTraceStatus.timeout ||
            status == AgentTraceStatus.unknown ||
            status == AgentTraceStatus.denied && fault?.policyDenied == true)) {
      sink().report(
        AgentToolFault(
          toolLabel: toolLabel,
          faultCode: fault?.code ?? AgentFaultCode.traceCauseMissing,
          stage: fault?.stage ?? AgentFaultStage.result,
          durationMs: elapsedMs,
          attempt: _attempt,
          modelId: modelId,
          providerId: providerId,
          unknownEffect: unknownEffect,
          origin: fault?.origin ?? 'tool.result',
        ),
      );
    }
  }
}
