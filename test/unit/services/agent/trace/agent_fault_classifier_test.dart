// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_errors.dart';
import 'package:drift/native.dart' show SqliteException;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/agent/trace/agent_fault_classifier.dart';
import 'package:unboundchat/services/agent/trace/agent_tool_fault.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';
import 'package:unboundchat/services/e2e/trusted_add_auto_diagnostics.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';

class _Coded implements Exception, LoggableError {
  const _Coded(this.errorCode);
  @override
  final String errorCode;
  @override
  Map<String, Never> get fields => const {};
}

class _Sink implements AgentToolFaultSink {
  final faults = <AgentToolFault>[];
  @override
  void report(AgentToolFault fault) => faults.add(fault);
}

class _Trace extends NoopAgentRunTrace {
  final records = <Map<String, Object?>>[];
  @override
  void record(
    AgentTraceKind kind, {
    AgentTraceStatus? status,
    String? name,
    String? callId,
    String? parentCallId,
    int? attempt,
    int? durationMs,
    String? faultCode,
    String? errorMessage,
    String? errorOrigin,
    Map<String, Object?> data = const {},
  }) => records.add({
    'kind': kind,
    'status': status,
    'name': name,
    'callId': callId,
    'parentCallId': parentCallId,
    'attempt': attempt,
    'durationMs': durationMs,
    'faultCode': faultCode,
    'errorMessage': errorMessage,
    'errorOrigin': errorOrigin,
    'data': data,
  });
}

void main() {
  test(
    'model unavailable refusal is not found rather than invalid arguments',
    () {
      final error = OpenRouterException(
        'PRIVATE_REFUSAL',
        code: ApiErrorCode.freeTierBadRequest,
        statusCode: 403,
        rejectionReason: 'model_unavailable',
      );
      final fault = AgentFaultClassifier.exception(error);
      expect(fault.code, AgentFaultCode.notFound);
      expect(fault.producerCode, AppErrorCode.providerModelNotFound);
    },
  );

  final producerMappings = <String, String>{
    'tool_state_invalid': 'tool_state_invalid',
    'permission_denied': 'permission_denied',
    'arguments_invalid': 'arguments_invalid',
    'arguments_missing': 'arguments_missing',
    'not_found': 'not_found',
    'too_large': 'too_large',
    'parse_failed': 'parse_failed',
    'unsupported_format': 'unsupported_format',
    'provider_context_length_exceeded': 'model_context_overflow',
    'provider_content_policy_violation': 'permission_denied',
    'provider_model_not_found': 'not_found',
    'provider_api_error': 'model_provider_error',
    'provider_free_tier_busy': 'rate_limited',
    'provider_free_tier_client_limit': 'rate_limited',
    'provider_free_tier_naming_limit': 'rate_limited',
    'provider_free_tier_attachment_limit': 'too_large',
    'provider_free_tier_bad_request': 'arguments_invalid',
    'provider_free_tier_unavailable': 'model_provider_error',
    'api_sse_protocol_violation': 'too_large',
    'api_unclassified': 'model_provider_error',
  };
  for (final entry in producerMappings.entries) {
    test(
      'memory OCR producer ${entry.key} retains cause at both boundaries',
      () {
        final result = AgentFaultClassifier.capability(
          AgentCapabilityResult(
            data: {'error_code': entry.key},
            error: 'PRIVATE_CAUSE',
          ),
          'v2_memory',
        )!;
        final exception = AgentFaultClassifier.exception(_Coded(entry.key));
        final copied = AgentFaultClassifier.capability(
          AgentCapabilityResult(
            data: {'error_code': entry.key, 'failure_reason': entry.key},
            faultCode: entry.value,
            faultStage: 'execute',
            error: 'PRIVATE_CAUSE',
          ),
          'v2_memory',
        )!;
        for (final fault in [result, exception, copied]) {
          expect(fault.code, entry.value);
          expect(fault.producerCode, entry.key);
          expect(fault.failureReason, isNull);
          expect(
            fault.code,
            isNot(anyOf('tool_cause_missing', 'tool_cause_unmapped')),
          );
        }
      },
    );
  }
  test(
    'kernel result copies retain bounded diagnostics and reject content',
    () {
      const result = AgentCapabilityResult(
        data: {
          'error_code': 'arguments_invalid',
          'failure_reason': 'memory_match_ambiguous',
          'retry_exhausted': true,
        },
        faultCode: 'arguments_invalid',
        faultStage: 'execute',
        errorOrigin: 'kernel.result',
        error: 'PRIVATE',
      );
      final fault = AgentFaultClassifier.capability(result, 'v2_memory')!;
      expect(fault.producerCode, 'arguments_invalid');
      expect(fault.failureReason, 'memory_match_ambiguous');
      expect(fault.retryExhausted, true);
      final unsafe = AgentFaultClassifier.result({
        'error': 'PRIVATE',
        'error_code': 'PRIVATE',
        'failure_reason': 'PRIVATE',
      })!;
      expect(unsafe.producerCode, isNull);
      expect(unsafe.failureReason, isNull);
    },
  );

  test('shared unknown outcome preserves the originating subsystem', () {
    expect(AddAutoFailure.outcomeUnknown.code, 'outcome_unknown');
    for (final (code, origin) in [
      (AddAutoFailure.outcomeUnknown.code, 'add_auto.commit'),
      (AppErrorCode.outcomeUnknown, 'web.extract'),
    ]) {
      final fault = AgentFaultClassifier.result({
        'error_type': code,
        'outcome_unknown': true,
      }, origin: origin)!;
      expect(fault.code, 'outcome_unknown');
      expect(fault.stage, AgentFaultStage.execute);
      expect(fault.origin, origin);
      expect(fault.unknownEffect, true);
      expect(fault.timedOut, false);

      final exception = AgentFaultClassifier.exception(
        _Coded(code),
        origin: origin,
      );
      expect(exception.code, 'outcome_unknown');
      expect(exception.origin, origin);
      expect(exception.stage, AgentFaultStage.execute);
    }
  });

  final genericCauses = <Object>[
    StateError('PRIVATE_CAUSE'),
    UnsupportedError('PRIVATE_CAUSE'),
    AssertionError('PRIVATE_CAUSE'),
    Exception('PRIVATE_CAUSE'),
    'PRIVATE_CAUSE',
    const _Coded('unrecognized'),
    DioException(requestOptions: RequestOptions(path: '/PRIVATE_PATH')),
    DioException(
      requestOptions: RequestOptions(path: '/PRIVATE_PATH'),
      error: StateError('PRIVATE_CAUSE'),
    ),
  ];
  for (var index = 0; index < genericCauses.length; index++) {
    for (final code in [
      'parse_failed',
      'web_extract_failed',
      'image_fetch_failed',
    ]) {
      test('caller fallback $code precedes generic cause $index', () {
        final fault = AgentFaultClassifier.exception(
          genericCauses[index],
          origin: 'reader.fetch',
          fallbackCode: code,
        );
        expect(fault.code, code);
        expect(fault.origin, 'reader.fetch');
        expect(fault.stage, AgentFaultStage.execute);
        final cause = genericCauses[index];
        expect(
          fault.message,
          (cause is DioException ? cause.error ?? cause : cause).toString(),
        );
        final sink = _Sink();
        final capture = AgentToolCapture(
          trace: _Trace(),
          callId: 'fallback',
          name: 'web_extract',
          arguments: {},
          sink: () => sink,
        );
        capture.cause(fault);
        capture.finish(status: AgentTraceStatus.error, result: 'failed');
        expect(sink.faults.single.faultCode, code);
        expect(sink.faults.single.origin, 'reader.fetch');
        expect(sink.faults.single.origin, isNot(contains('PRIVATE')));
      });
    }
  }

  for (final status in [null, 'skipped', 'declined', 'no_op', 'completed']) {
    test('$status requires absence of an error to be a non-failure', () {
      expect(
        AgentFaultClassifier.result({'success': false, 'status': ?status}),
        isNull,
      );
      expect(
        AgentFaultClassifier.result({
          'success': false,
          'status': status,
          'error': 'PRIVATE',
          'error_type': 'not_found',
        })!.code,
        AgentFaultCode.notFound,
      );
    });
  }

  test('an unreported cause with the same pair is not suppressed', () {
    final sink = _Sink();
    final capture = AgentToolCapture(
      trace: _Trace(),
      callId: 'call',
      name: 'read_file',
      arguments: {},
      sink: () => sink,
    );
    final first = AgentFaultClassifier.result({'error': 'FIRST'})!;
    capture.kernelReported(first, durationMs: 1);
    capture.cause(AgentFaultClassifier.result({'error': 'SECOND'})!);
    capture.finish(status: AgentTraceStatus.error, result: 'SECOND');
    expect(sink.faults, hasLength(2));
  });

  for (final (error, reason) in <(Object, String)>[
    (
      FileSystemException(
        'PRIVATE_STORAGE_MESSAGE',
        '/PRIVATE_PATH',
        OSError('PRIVATE_OS_MESSAGE', Platform.isWindows ? 112 : 28),
      ),
      'disk_full',
    ),
    (
      FileSystemException('', '', OSError('', Platform.isWindows ? 5 : 13)),
      'access_denied',
    ),
    (
      FileSystemException('', '', OSError('', Platform.isWindows ? 5 : 1)),
      'access_denied',
    ),
    (const FileSystemException('', '', OSError('', 2)), 'missing_path'),
    (
      FileSystemException('', '', OSError('', Platform.isWindows ? 32 : 16)),
      'file_busy',
    ),
    (
      FileSystemException('', '', OSError('', Platform.isWindows ? 19 : 30)),
      'read_only',
    ),
    (
      FileSystemException('', '', OSError('', Platform.isWindows ? 112 : 122)),
      'disk_full',
    ),
    (
      FileSystemException('', '', OSError('', Platform.isWindows ? 32 : 26)),
      'file_busy',
    ),
    (
      FileSystemException('', '', OSError('', Platform.isWindows ? 123 : 20)),
      'invalid_path',
    ),
    (
      FileSystemException('', '', OSError('', Platform.isWindows ? 123 : 21)),
      'invalid_path',
    ),
    (
      FileSystemException('', '', OSError('', Platform.isWindows ? 4 : 23)),
      'handle_limit',
    ),
    (
      FileSystemException('', '', OSError('', Platform.isWindows ? 4 : 24)),
      'handle_limit',
    ),
    (
      FileSystemException('', '', OSError('', Platform.isWindows ? 1117 : 5)),
      'filesystem_io',
    ),
    (
      SqliteException(extendedResultCode: 517, message: 'PRIVATE_SQL'),
      'sqlite_busy',
    ),
    (
      const FileSystemException('No space left on device PRIVATE'),
      'filesystem_error',
    ),
    (
      SqliteException(
        message: 'PRIVATE_SQL',
        extendedResultCode: 13,
        causingStatement: 'PRIVATE_STATEMENT',
      ),
      'disk_full',
    ),
    (
      SqliteException(
        message: 'PRIVATE_SQL',
        extendedResultCode: 5,
        causingStatement: null,
      ),
      'sqlite_busy',
    ),
    (
      SqliteException(
        message: 'PRIVATE_SQL',
        extendedResultCode: 6,
        causingStatement: null,
      ),
      'sqlite_busy',
    ),
    (
      SqliteException(
        message: 'PRIVATE_SQL',
        extendedResultCode: 8,
        causingStatement: null,
      ),
      'read_only',
    ),
    (
      SqliteException(
        message: 'PRIVATE_SQL',
        extendedResultCode: 10,
        causingStatement: null,
      ),
      'sqlite_io',
    ),
    (
      SqliteException(
        message: 'PRIVATE_SQL',
        extendedResultCode: 11,
        causingStatement: null,
      ),
      'sqlite_corrupt',
    ),
    (
      SqliteException(
        message: 'PRIVATE_SQL',
        extendedResultCode: 26,
        causingStatement: null,
      ),
      'sqlite_corrupt',
    ),
    (
      SqliteException(
        message: 'PRIVATE_SQL',
        extendedResultCode: 19,
        causingStatement: null,
      ),
      'sqlite_constraint',
    ),
    (
      SqliteException(
        message: 'PRIVATE_SQL',
        extendedResultCode: 1,
        causingStatement: null,
      ),
      'sqlite_error',
    ),
  ]) {
    test(
      'storage exception ${error.runtimeType} $reason retains safe cause',
      () {
        final fault = AgentFaultClassifier.exception(error);
        expect(fault.code, AgentFaultCode.storageFailed);
        expect(fault.origin, 'tool.execute.storage.$reason');
        final withFallback = AgentFaultClassifier.exception(
          error,
          fallbackCode: 'parse_failed',
        );
        expect(withFallback.code, fault.code);
        expect(withFallback.origin, fault.origin);
        final sink = _Sink();
        final capture = AgentToolCapture(
          trace: _Trace(),
          callId: 'storage',
          name: 'write_file',
          arguments: {},
          sink: () => sink,
        );
        capture.cause(fault);
        capture.finish(status: AgentTraceStatus.error, result: 'failed');
        expect(sink.faults.single.origin, fault.origin);
        expect(sink.faults.single.origin, isNot(contains('PRIVATE')));
      },
    );
  }
  for (final (token, reason) in [
    ('agent_skill_revision_conflict', 'skill_revision_conflict'),
    ('workspace_revision_conflict', 'revision_conflict'),
    ('workspace_mount_unavailable', 'mount_unavailable'),
    ('web_extract_cache_unavailable', 'cache_unavailable'),
    ('pdf_source_changed', 'source_changed'),
    ('agent_session_sql_failed', 'sqlite_error'),
    ('storage_failed', 'unspecified'),
  ]) {
    test('storage result $token keeps its sub-reason without private data', () {
      final fault = AgentFaultClassifier.result({
        'error_type': token,
        'error': 'PRIVATE_PATH',
        'storage_reason': 'PRIVATE_REASON',
      })!;
      expect(fault.code, AgentFaultCode.storageFailed);
      expect(fault.origin, 'tool.result.storage.$reason');
    });
  }
  test('storage cause does not erase unknown publication outcome', () {
    final fault = AgentFaultClassifier.result({
      'error_type': 'workspace_revision_conflict',
      'outcome_unknown': true,
    })!;
    expect(fault.unknownEffect, true);
  });
  test(
    'exception codes and result fallbacks retain the same storage reason',
    () {
      for (final token in [
        'workspace_revision_conflict',
        'workspace_mount_unavailable',
        'agent_skill_revision_conflict',
      ]) {
        final thrown = AgentFaultClassifier.exception(_Coded(token));
        final returned = AgentFaultClassifier.result({
          'error_code': 'unknown',
          'error_type': token,
          'error': 'PRIVATE',
        })!;
        expect(thrown.code, AgentFaultCode.storageFailed);
        expect(
          thrown.origin.replaceFirst('tool.execute', ''),
          returned.origin.replaceFirst('tool.result', ''),
        );
      }
      expect(
        AgentFaultClassifier.storageReason('tool.storage.PRIVATE'),
        isNull,
      );
      expect(AgentFaultClassifier.storageReason('disk_full'), isNull);
    },
  );
  final options = RequestOptions(path: '/private');
  final exceptions = <(Object, String)>[
    (TimeoutException('real deadline'), AgentFaultCode.timeout),
    (
      const AiTransferAdmissionException(
        AiTransferAdmissionFailure.retentionUnavailable,
      ),
      AgentFaultCode.permissionDenied,
    ),
    (const AgentCapabilityCancelledException(), AgentFaultCode.cancelled),
    (const HandshakeException('tls'), AgentFaultCode.tlsFailed),
    (const TlsException('tls runtime'), AgentFaultCode.tlsFailed),
    (const CertificateException('cert'), AgentFaultCode.tlsFailed),
    (const SocketException('Failed host lookup'), AgentFaultCode.dnsFailed),
    (
      const SocketException('Name or service not known'),
      AgentFaultCode.dnsFailed,
    ),
    (const SocketException('No route'), AgentFaultCode.networkUnreachable),
    (
      ArgumentError.value('secret', 'path', 'bad path'),
      AgentFaultCode.argumentsInvalid,
    ),
    (
      const FormatException('invalid shape', 'secret'),
      AgentFaultCode.argumentsInvalid,
    ),
    (StateError('real underlying cause'), 'tool_state_invalid'),
    (TypeError(), AgentFaultCode.argumentsInvalid),
    (
      const _Coded(AppErrorCode.providerRateLimited),
      AgentFaultCode.rateLimited,
    ),
    (const _Coded('unrecognized'), 'tool_cause_unmapped'),
    for (final type in [
      DioExceptionType.connectionTimeout,
      DioExceptionType.sendTimeout,
      DioExceptionType.receiveTimeout,
    ])
      (
        DioException(requestOptions: options, type: type),
        AgentFaultCode.timeout,
      ),
    (
      DioException(requestOptions: options, type: DioExceptionType.cancel),
      AgentFaultCode.cancelled,
    ),
    (
      DioException(
        requestOptions: options,
        type: DioExceptionType.badCertificate,
      ),
      AgentFaultCode.tlsFailed,
    ),
    (
      DioException(
        requestOptions: options,
        type: DioExceptionType.connectionError,
      ),
      AgentFaultCode.networkUnreachable,
    ),
    (
      DioException(
        requestOptions: options,
        error: const SocketException('Failed host lookup'),
      ),
      AgentFaultCode.dnsFailed,
    ),
    (DioException(requestOptions: options), 'transport_cause_missing'),
  ];
  for (final (error, code) in exceptions) {
    test('typed exception ${exceptions.indexOf((error, code))}: $code', () {
      final fault = AgentFaultClassifier.exception(error);
      expect(fault.code, code);
      final withFallback = AgentFaultClassifier.exception(
        error,
        fallbackCode: 'parse_failed',
      );
      expect(
        withFallback.code,
        const {
              'tool_state_invalid',
              'tool_cause_unmapped',
              'transport_cause_missing',
            }.contains(code)
            ? 'parse_failed'
            : code,
      );
      expect(withFallback.origin, fault.origin);
      expect(fault.origin, isNot(contains('secret')));
      if (error is ArgumentError || error is FormatException) {
        expect(fault.message, isNot(contains('secret')));
      }
    });
  }
  for (final (status, code) in <(int, String)>[
    (400, AgentFaultCode.http400),
    (401, AgentFaultCode.http401),
    (403, AgentFaultCode.http403),
    (404, AgentFaultCode.http404),
    (429, AgentFaultCode.http429),
    (422, AgentFaultCode.http4xx),
    (500, AgentFaultCode.http5xx),
    (503, AgentFaultCode.http5xx),
  ]) {
    test('HTTP $status', () {
      final error = DioException(
        requestOptions: options,
        response: Response(requestOptions: options, statusCode: status),
      );
      expect(AgentFaultClassifier.exception(error).code, code);
    });
  }
  final tokens = <String, String>{
    'http_not_found': AgentFaultCode.http404,
    'http_forbidden': AgentFaultCode.http403,
    'http_rate_limited': AgentFaultCode.http429,
    'http_server_error': AgentFaultCode.http5xx,
    'http_gone': AgentFaultCode.http4xx,
    'network_failed': AgentFaultCode.networkUnreachable,
    'unsupported_content_type': AgentFaultCode.unsupportedFormat,
    'binary_content': AgentFaultCode.unsupportedFormat,
    'page_too_large': AgentFaultCode.tooLarge,
    'pdf_too_large': AgentFaultCode.tooLarge,
    'response_format_invalid': AgentFaultCode.parseFailed,
    'parser_failed': AgentFaultCode.parseFailed,
    'redirect_permission_required': AgentFaultCode.permissionDenied,
    'url_contains_secret': AgentFaultCode.permissionDenied,
    'invalid_url': AgentFaultCode.argumentsInvalid,
    'web_extract_invalid_request': AgentFaultCode.argumentsInvalid,
    'pdf_read_unavailable': AgentFaultCode.sandboxFailed,
    'pdf_read_timed_out': AgentFaultCode.timeout,
    'pdf_unreadable': AgentFaultCode.parseFailed,
    'pdf_invalid_offset': AgentFaultCode.argumentsInvalid,
    'pdf_invalid_result': AgentFaultCode.parseFailed,
    'pdf_source_changed': AgentFaultCode.storageFailed,
    'pdf_output_limit': AgentFaultCode.tooLarge,
    'pdf_encrypted': AgentFaultCode.unsupportedFormat,
    'redirect_invalid': AgentFaultCode.argumentsInvalid,
    'host_unresolved_or_blocked': AgentFaultCode.permissionDenied,
    'cleanup_failed': 'cleanup_failed',
    'web_extract_failed': 'web_extract_failed',
    'outcome_unknown': 'outcome_unknown',
    AppErrorCode.urlFetchNoPublicAddress: AgentFaultCode.dnsFailed,
    AppErrorCode.urlFetchProxyNotAllowed: AgentFaultCode.permissionDenied,
    AppErrorCode.urlFetchConnectionTargetMismatch:
        AgentFaultCode.permissionDenied,
    AppErrorCode.workspaceRevisionConflict: AgentFaultCode.storageFailed,
    'web_extract_cache_unavailable': AgentFaultCode.storageFailed,
    'empty_content': 'empty_content',
    'image_cleanup_failed': 'image_cleanup_failed',
    'arguments_missing': AgentFaultCode.argumentsMissing,
    'invalid_arguments': AgentFaultCode.argumentsInvalid,
    'permission_denied': AgentFaultCode.permissionDenied,
    'capability_not_advertised': AgentFaultCode.permissionDenied,
    'cancelled': AgentFaultCode.cancelled,
    'timed_out': AgentFaultCode.timeout,
    'deadline_exceeded': AgentFaultCode.timeout,
    'transient_network': AgentFaultCode.networkUnreachable,
    'dns_lookup_failed': AgentFaultCode.dnsFailed,
    'tls_failed': AgentFaultCode.tlsFailed,
    'rate_limited': AgentFaultCode.rateLimited,
    'file_not_found': AgentFaultCode.notFound,
    'too_large': AgentFaultCode.tooLarge,
    'unsupported_mime_type': AgentFaultCode.unsupportedFormat,
    'parse_failed': AgentFaultCode.parseFailed,
    'runtime_context_missing': AgentFaultCode.sandboxFailed,
    'code_syntax_error': AgentFaultCode.codeSyntaxError,
    'code_runtime_error': AgentFaultCode.codeRuntimeError,
    'code_timeout': AgentFaultCode.codeTimeout,
    'navigation_failed': AgentFaultCode.browserNavigationFailed,
    'navigation_timeout': AgentFaultCode.browserNavigationFailed,
    'action_timeout': AgentFaultCode.browserActionTimeout,
    'element_not_found': AgentFaultCode.browserTargetMissing,
    'quota_exhausted': AgentFaultCode.quotaExhausted,
    'storage_failed': AgentFaultCode.storageFailed,
    for (final code in [
      'http_400',
      'http_401',
      'http_403',
      'http_404',
      'http_429',
      'http_4xx',
      'http_5xx',
    ])
      code: code,
    'unrecognized': AgentFaultCode.causeUnmapped,
  };
  for (final entry in tokens.entries) {
    test('returned token ${entry.key}', () {
      final fault = AgentFaultClassifier.result({
        'error_type': entry.key,
        'error': 'real service cause',
      })!;
      expect(fault.code, entry.value);
      expect(fault.message, 'real service cause');
    });
  }
  test('validator records missing or invalid field without its value', () {
    for (final (problem, code, field) in [
      (r'$.path is required', AgentFaultCode.argumentsMissing, 'path'),
      (r'$.path must be string', AgentFaultCode.argumentsInvalid, 'path'),
      (
        r'$: unknown field: image_url',
        AgentFaultCode.argumentsInvalid,
        'unknown_field',
      ),
      (r'$ must be object', AgentFaultCode.argumentsInvalid, 'unknown'),
    ]) {
      final fault = AgentFaultClassifier.arguments([problem]);
      expect(fault.code, code);
      expect(fault.origin, 'kernel.arguments.$field');
    }
  });
  test('an unknown argument key is kept in the private trace only', () {
    final trace = _Trace();
    final sink = _Sink();
    final capture = AgentToolCapture(
      trace: trace,
      callId: 'call',
      name: 'read_file',
      arguments: const {},
      sink: () => sink,
    );
    capture.cause(
      AgentFaultClassifier.arguments([r'$: unknown field: private_key']),
    );
    capture.finish(status: AgentTraceStatus.error, result: 'invalid arguments');
    expect(trace.records.last['errorOrigin'], 'kernel.arguments.private_key');
    expect(sink.faults.single.origin, 'kernel.arguments.unknown_field');
  });
  for (final (data, code) in <(Map<String, Object?>, String)>[
    (
      {
        'error': {'name': 'SyntaxError', 'message': 'Unexpected token'},
      },
      AgentFaultCode.codeSyntaxError,
    ),
    (
      {
        'error': {'name': 'TypeError', 'message': 'bad call'},
      },
      AgentFaultCode.codeRuntimeError,
    ),
    ({'error_type': 'timed_out'}, AgentFaultCode.codeTimeout),
    ({'cancelled': true}, AgentFaultCode.cancelled),
  ]) {
    test('code result $code', () {
      expect(
        AgentFaultClassifier.result(data, toolName: 'execute_code')!.code,
        code,
      );
    });
  }
  test('result status, HTTP fields, legacy taxonomy and browser deadline', () {
    expect(
      AgentFaultClassifier.result({
        'status': 'failed',
        'http_status': 503,
      })!.code,
      AgentFaultCode.http5xx,
    );
    expect(
      AgentFaultClassifier.result({
        'error': 'cause',
        'error_code': 'obfuscated',
        'error_type': 'navigation_failed',
      })!.code,
      AgentFaultCode.browserNavigationFailed,
    );
    expect(
      AgentFaultClassifier.result({
        'error': 'cause',
        'failure_category': 'network',
      })!.code,
      AgentFaultCode.networkUnreachable,
    );
    final timeout = AgentFaultClassifier.result({
      'error': 'browser deadline',
      'error_type': 'navigation_timeout',
    })!;
    expect(timeout.timedOut, true);
    expect(timeout.unknownEffect, true);
    for (final name in [
      'Unavailable',
      'WorkerStartError',
      'WorkerError',
      'WorkerPolicyError',
    ]) {
      expect(
        AgentFaultClassifier.result({
          'error': {'name': name, 'message': 'worker cause'},
        }, toolName: 'execute_code')!.code,
        AgentFaultCode.sandboxFailed,
      );
    }
    expect(
      AgentFaultClassifier.result({
        'cancelled': true,
        'error': {'name': 'Error', 'message': 'late error'},
      }, toolName: 'execute_code')!.code,
      AgentFaultCode.cancelled,
    );
  });

  for (final (data, expected) in <(Map<String, Object?>, String)>[
    ({'error': 'PRIVATE'}, 'tool_cause_missing'),
    (
      {'error': 'PRIVATE', 'error_type': 'PRIVATE_TOKEN'},
      'tool_cause_unmapped',
    ),
    ({'error': 'PRIVATE', 'error_type': 'needs_approval'}, 'permission_denied'),
    ({'error': 'PRIVATE', 'error_type': 'session_not_found'}, 'not_found'),
    ({'error': 'PRIVATE', 'error_type': 'message_not_found'}, 'not_found'),
    (
      {'error': 'PRIVATE', 'error_type': 'invalid_time_bound'},
      'arguments_invalid',
    ),
    (
      {'error': 'PRIVATE', 'error_type': 'budget_exhausted'},
      'budget_exhausted',
    ),
    (
      {'error': 'PRIVATE', 'error_type': 'skill_catalog_mismatch'},
      'skill_catalog_mismatch',
    ),
  ]) {
    test('escape cause $expected ${data['error_type']}', () {
      expect(AgentFaultClassifier.result(data)?.code, expected);
    });
  }
  test('exception escapes retain typed boundaries without private tokens', () {
    for (final (error, code) in <(Object, String)>[
      (UnsupportedError('PRIVATE'), 'tool_operation_unsupported'),
      (Exception('PRIVATE'), 'tool_exception_untyped'),
      (Object(), 'tool_thrown_value'),
      (RangeError('PRIVATE'), 'arguments_invalid'),
      (AssertionError('PRIVATE'), 'tool_runtime_error'),
    ]) {
      expect(AgentFaultClassifier.exception(error).code, code);
    }
  });
  test(
    'kernel ownership preserves trace and does not hide a later other fault',
    () {
      for (final sameCause in [true, false]) {
        final trace = _Trace();
        final sink = _Sink();
        final capture = AgentToolCapture(
          trace: trace,
          callId: 'call',
          name: 'read_file',
          arguments: {},
          sink: () => sink,
        );
        const fault = AgentFault(
          'not_found',
          AgentFaultStage.execute,
          'kernel.result',
          'PRIVATE',
        );
        capture.kernelReported(fault, durationMs: 1);
        capture.cause(
          sameCause
              ? fault
              : const AgentFault(
                  'parse_failed',
                  AgentFaultStage.result,
                  'adapter.result',
                  'PRIVATE',
                ),
        );
        capture.finish(status: AgentTraceStatus.error, result: 'PRIVATE');
        expect(trace.records.last['status'], AgentTraceStatus.error);
        expect(trace.records.last['errorMessage'], 'PRIVATE');
        expect(sink.faults, hasLength(sameCause ? 1 : 2));
        if (!sameCause) expect(sink.faults.last.faultCode, 'parse_failed');
      }
    },
  );
  test('failed trace without an envelope has a precise missing-cause code', () {
    final sink = _Sink();
    final capture = AgentToolCapture(
      trace: const NoopAgentRunTrace(),
      callId: 'call',
      name: 'read_file',
      arguments: {},
      sink: () => sink,
    );
    capture.finish(status: AgentTraceStatus.error, result: '{}');
    expect(sink.faults.single.faultCode, 'tool_trace_cause_missing');
  });
  test('legacy recall envelopes preserve exact allowlisted cause tokens', () {
    for (final (token, code) in [
      ('session_not_found', 'not_found'),
      ('message_not_found', 'not_found'),
      ('invalid_time_bound', 'arguments_invalid'),
    ]) {
      expect(
        AgentFaultClassifier.result({'success': false, 'error': token})!.code,
        code,
      );
    }
    expect(
      AgentFaultClassifier.result({'error': 'PRIVATE prose'})!.code,
      'tool_cause_missing',
    );
  });
  test('success has no fault', () {
    expect(AgentFaultClassifier.result({'value': 42}), isNull);
  });
  test(
    'both capture paths hide names without a resolved diagnostic identity',
    () {
      const name = 'send_email_to_ivan_about_divorce';
      final trace = _Trace();
      final sink = _Sink();
      final capture = AgentToolCapture(
        trace: trace,
        callId: 'call',
        name: name,
        arguments: const {},
        sink: () => sink,
      );
      capture.kernelReported(
        const AgentFault(
          AgentFaultCode.timeout,
          AgentFaultStage.timeout,
          'test.kernel',
          'timeout',
        ),
        durationMs: 1,
      );
      capture.finish(status: AgentTraceStatus.error, result: '{}');
      expect(trace.records.map((record) => record['name']), [name, name]);
      expect(sink.faults.map((fault) => fault.toolLabel.value), [
        'unknown_tool',
        'unknown_tool',
      ]);
    },
  );

  test('capture reports only failures and policy denials once', () {
    for (final status in AgentTraceStatus.values) {
      for (final policy in [false, true]) {
        final trace = _Trace();
        final sink = _Sink();
        final capture = AgentToolCapture(
          trace: trace,
          callId: 'call',
          name: 'mcp__private_server__tool',
          toolLabel: AgentToolLabel.mcp,
          arguments: {'path': 'private'},
          parentCallId: 'cell',
          modelId: 'model',
          providerId: 'openRouter',
          sink: () => sink,
        );
        if (status == AgentTraceStatus.denied) {
          capture.cause(
            AgentFault(
              AgentFaultCode.permissionDenied,
              AgentFaultStage.permission,
              'test.policy',
              'private reason',
              policyDenied: policy,
            ),
          );
        }
        capture.finish(
          status: status,
          result: '{"error":"real cause"}',
          unknownEffect: status == AgentTraceStatus.unknown,
        );
        capture.finish(status: AgentTraceStatus.ok, result: 'late success');
        expect(trace.records, hasLength(2));
        expect(trace.records.last['parentCallId'], 'cell');
        final reports =
            status == AgentTraceStatus.error ||
            status == AgentTraceStatus.timeout ||
            status == AgentTraceStatus.unknown ||
            status == AgentTraceStatus.denied && policy;
        expect(sink.faults, hasLength(reports ? 1 : 0));
        if (reports) {
          expect(sink.faults.single.toolLabel.value, 'mcp');
          expect(sink.faults.single.modelId, 'model');
          expect(sink.faults.single.providerId, 'openrouter');
          expect(sink.faults.single.origin, isNot(contains('private')));
        }
      }
    }
  });
  test('capture bounds results and keeps real timeout cause and attempt', () {
    final trace = _Trace();
    final sink = _Sink();
    final capture = AgentToolCapture(
      trace: trace,
      callId: 'call',
      name: 'read',
      arguments: {},
      sink: () => sink,
    );
    capture.run(() {
      expect(AgentToolCapture.current, capture);
      capture.cause(
        AgentFaultClassifier.exception(TimeoutException('real deadline')),
        attempt: 2,
      );
    });
    capture.finish(status: AgentTraceStatus.unknown, result: 'word ' * 10000);
    final result = trace.records.last;
    expect(result['status'], AgentTraceStatus.timeout);
    expect(result['errorMessage'], contains('real deadline'));
    expect(result['attempt'], 2);
    final data = result['data']! as Map;
    expect(data['originalChars'], 50000);
    expect((data['result'] as String).length, lessThan(17000));
    expect(data['truncated'], true);
    expect(sink.faults.single.unknownEffect, true);
  });
  test('cancellation cannot be replaced by late timeout or completion', () {
    final trace = _Trace();
    final sink = _Sink();
    final capture = AgentToolCapture(
      trace: trace,
      callId: 'call',
      name: 'read',
      arguments: {},
      sink: () => sink,
    );
    capture.cause(
      AgentFaultClassifier.exception(TimeoutException('late timeout')),
    );
    capture.finish(status: AgentTraceStatus.cancelled, result: 'cancelled');
    capture.cause(AgentFaultClassifier.exception(StateError('late failure')));
    capture.finish(status: AgentTraceStatus.ok, result: 'late result');
    expect(trace.records.last['status'], AgentTraceStatus.cancelled);
    expect(sink.faults, isEmpty);
  });
}
