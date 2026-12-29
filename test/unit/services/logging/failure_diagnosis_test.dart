// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart'
    show OpeningDetails, QueryExecutor, QueryExecutorUser;
import 'package:drift/isolate.dart' show DriftIsolate;
import 'package:drift/native.dart' show NativeDatabase, SqliteException;
// ignore: experimental_member_use
import 'package:drift/remote.dart' show DriftRemoteException;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/async/bounded.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/failure_diagnosis.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/logging/platform_failure_diagnosis.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';

import '../../../helpers/silent_error_log_capture.dart';

final class _NoOpExecutorUser implements QueryExecutorUser {
  @override
  int get schemaVersion => 1;

  @override
  Future<void> beforeOpen(
    QueryExecutor executor,
    OpeningDetails details,
  ) async {}
}

void main() {
  setUp(installPlatformFailureClassifier);

  test('a failure on an open connection keeps its network class', () {
    // dart:io turns a socket error on an open connection into HttpException
    // and package:http turns that into ClientException (proven against a
    // loopback server for a Supabase RPC); neither is unclassified.
    for (final entry in [
      (
        const HttpException('Connection closed while receiving data'),
        'transport_error',
        AppErrorCode.providerNetworkError,
      ),
      (
        const WebSocketException('PRIVATE_CANARY'),
        'transport_error',
        AppErrorCode.providerNetworkError,
      ),
      (
        ClientException('Connection closed before full header was received'),
        'transport_error',
        AppErrorCode.providerNetworkError,
      ),
      (
        ClientException('Connection reset by peer'),
        'connection_reset',
        AppErrorCode.providerNetworkError,
      ),
      (
        ClientException('Connection timed out'),
        'deadline_exceeded',
        AppErrorCode.providerTimeout,
      ),
    ]) {
      expect(
        diagnoseFailure(
          entry.$1,
          fallbackCode: AppErrorCode.boundedOperationFailed,
        ),
        (reason: entry.$2, code: entry.$3),
      );
    }
    // A read deadline leaves the request's outcome unknown; a closed
    // connection is a failure.
    expect(failureIsTimedOut(ClientException('Connection timed out')), isTrue);
    expect(
      failureIsTimedOut(
        const HttpException('Connection closed while receiving data'),
      ),
      isFalse,
    );
  });

  test(
    'a SQLite failure behind the Drift isolate keeps its database class',
    () async {
      final isolate = DriftIsolate.inCurrent(NativeDatabase.memory);
      final connection = await isolate.connect();
      addTearDown(() async {
        await connection.executor.close();
        await isolate.shutdownAll();
      });
      await connection.executor.ensureOpen(_NoOpExecutorUser());
      Object? caught;
      try {
        await connection.executor.runSelect(
          'SELECT * FROM private_canary',
          const [],
        );
      } catch (error) {
        caught = error;
      }
      expect(caught, isA<DriftRemoteException>());
      expect(
        diagnoseFailure(
          caught!,
          fallbackCode: AppErrorCode.boundedOperationFailed,
        ),
        (reason: 'sqlite_error', code: AppErrorCode.localDatabaseFailed),
      );
      // A domain caller keeps its own code; only the reason is added.
      expect(
        diagnoseFailure(
          caught,
          fallbackCode: AppErrorCode.agentOrchestratorFailed,
        ),
        (reason: 'sqlite_error', code: AppErrorCode.agentOrchestratorFailed),
      );
      expect(
        diagnoseFailure(
          SqliteException(extendedResultCode: 5, message: 'PRIVATE_CANARY'),
          fallbackCode: AppErrorCode.boundedOperationFailed,
        ),
        (reason: 'sqlite_busy', code: AppErrorCode.localDatabaseBusy),
      );
    },
  );

  test(
    'a native refusal under the generic bounded code gets a stable class',
    () async {
      expect(
        diagnoseFailure(
          PlatformException(code: 'x'),
          fallbackCode: AppErrorCode.boundedOperationFailed,
        ),
        (reason: 'platform_error', code: AppErrorCode.platformCallFailed),
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await boundedOr<void>(
        Future.error(
          PlatformException(code: 'PRIVATE_CANARY', message: 'PRIVATE_CANARY'),
        ),
        fallback: null,
        within: const Duration(seconds: 1),
        onFailure: LogEvents.performanceBatteryInfoUpdateDegraded,
      );
      expect(
        logs.single,
        contains('event=performance.battery_info_update.degraded'),
      );
      expect(logs.single, contains('reason=platform_error'));
      expect(logs.single, contains('errorCode=platform_call_failed'));
      expect(logs.single, isNot(contains('PRIVATE_CANARY')));
    },
  );

  for (final code in [
    'PT409',
    'P0001',
    '42501',
    'PGRST205',
    'PRIVATE_CANARY',
    'PT409\n',
    'PT409 private-canary',
  ]) {
    test(
      'database server code is content-free and bounded: ${code.trim()}',
      () async {
        final capture = SilentErrorLogCapture()..install();
        addTearDown(capture.clear);
        await boundedOr<void>(
          Future.error(
            PostgrestException(
              message: 'private-canary',
              code: code,
              details: 'private-canary',
              hint: 'private-canary',
            ),
          ),
          fallback: null,
          within: const Duration(seconds: 1),
          onFailure: LogEvents.syncPushTimedOut,
        );
        if (['PT409', 'P0001', '42501', 'PGRST205'].contains(code)) {
          expect(capture.lines.single, contains('serverCode=$code'));
        } else {
          expect(capture.lines.single, isNot(contains('serverCode=')));
        }
        expect(
          capture.lines.single,
          contains('event=performance.bounded_operation.failed'),
        );
        expect(capture.lines.join(), isNot(contains('private-canary')));
        expect(capture.lines.join(), isNot(contains('PRIVATE_CANARY')));
      },
    );
  }

  test(
    'pre-install platform failures log the caller code without private data',
    () {
      platformFailureClassifier = null;
      addTearDown(installPlatformFailureClassifier);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      for (final error in [
        PlatformException(code: 'PRIVATE_CANARY', message: 'PRIVATE_CANARY'),
        const AuthException('PRIVATE_CANARY', code: 'refresh_token_not_found'),
        const PostgrestException(message: 'PRIVATE_CANARY', code: '42P01'),
        MissingPluginException('PRIVATE_CANARY'),
      ]) {
        AppLogger.instance.event(
          LogEvents.agentOrchestratorRunFailed,
          fields: failureReasonFields(
            error,
            fallbackCode: AppErrorCode.agentOrchestratorFailed,
          ),
        );
        expect(logs.last, contains('reason=unclassified_exception'));
        expect(logs.last, contains('errorCode=agent_orchestrator_failed'));
        expect(logs.last, isNot(contains('PRIVATE_CANARY')));
      }
      expect(logs, hasLength(4));
    },
  );

  test(
    'installed platform classifier preserves fixed reasons and caller codes',
    () {
      for (final entry in [
        (
          MissingPluginException('PRIVATE_CANARY'),
          'platform_plugin_missing',
          AppErrorCode.platformPluginMissing,
        ),
        (
          PlatformException(code: 'fcm_registration_unavailable'),
          'push_registration_unavailable',
          AppErrorCode.apiUnclassified,
        ),
        (
          PlatformException(code: 'permission_denied'),
          'permission_denied',
          AppErrorCode.apiUnclassified,
        ),
        (
          PlatformException(code: 'permission-denied'),
          'permission_denied',
          AppErrorCode.apiUnclassified,
        ),
        (
          PlatformException(code: 'SERVICE_NOT_AVAILABLE'),
          'push_service_unavailable',
          AppErrorCode.apiUnclassified,
        ),
        (
          PlatformException(code: 'service_not_available'),
          'push_service_unavailable',
          AppErrorCode.apiUnclassified,
        ),
        (
          PlatformException(code: 'PRIVATE_CANARY'),
          'platform_error',
          AppErrorCode.apiUnclassified,
        ),
        (
          const AuthException(
            'PRIVATE_CANARY',
            code: 'over_request_rate_limit',
          ),
          'auth_rate_limited',
          AppErrorCode.authFailed,
        ),
        (
          const AuthException('PRIVATE_CANARY'),
          'auth_rejected',
          AppErrorCode.authFailed,
        ),
        (
          AuthRetryableFetchException(message: 'PRIVATE_CANARY'),
          'auth_transport_error',
          AppErrorCode.authFailed,
        ),
      ]) {
        expect(
          diagnoseFailure(entry.$1, fallbackCode: AppErrorCode.apiUnclassified),
          (reason: entry.$2, code: entry.$3),
        );
      }
      final wrapped = DioException(
        requestOptions: RequestOptions(),
        error: PlatformException(code: 'permission_denied'),
      );
      expect(
        diagnoseFailure(wrapped, fallbackCode: AppErrorCode.apiUnclassified),
        (reason: 'permission_denied', code: AppErrorCode.providerNetworkError),
      );
      expect(
        diagnoseFailure(Object(), fallbackCode: AppErrorCode.apiUnclassified),
        (reason: 'unclassified_exception', code: AppErrorCode.apiUnclassified),
      );
    },
  );

  test('platform hook cannot override a stable core diagnosis', () {
    platformFailureClassifier = (error, {required fallbackCode}) =>
        (reason: 'platform_error', code: fallbackCode);
    addTearDown(installPlatformFailureClassifier);
    expect(
      diagnoseFailure(
        TimeoutException('PRIVATE_CANARY'),
        fallbackCode: AppErrorCode.apiUnclassified,
      ),
      (reason: 'deadline_exceeded', code: AppErrorCode.operationTimedOut),
    );
  });

  test(
    'detached audio startup deadline is unknown and keeps its step',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final pending = Completer<void>();
      runDetachedAction(
        event: LogEvents.performanceStartupStepFailed,
        action: () => pending.future,
        within: const Duration(milliseconds: 1),
        fields: {'step': LogValue.token('audio_cue_initialization')},
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final line = logs.singleWhere(
        (line) =>
            line.contains('event=performance.bounded_operation.timed_out'),
      );
      expect(line, contains('boundedEvent=performance_startup_step_failed'));
      expect(line, contains('step=audio_cue_initialization'));
      expect(line, contains('reason=deadline_exceeded'));
      expect(line, contains('errorCode=operation_timed_out'));
      pending.complete();
      await Future<void>.delayed(Duration.zero);
      expect(logs, hasLength(1));
    },
  );

  for (final status in [401, 403, 408, 429, 500, 503]) {
    test('edge-function HTTP $status has a stable content-free reason', () {
      final fields = failureReasonFields(
        FunctionException(
          status: status,
          details: 'PRIVATE_FUNCTION_CANARY',
          reasonPhrase: 'PRIVATE_FUNCTION_CANARY',
        ),
        fallbackCode: AppErrorCode.boundedOperationFailed,
      );
      final expected = switch (status) {
        401 || 403 => 'provider_authentication_failed',
        408 => 'provider_timeout',
        429 => 'provider_rate_limited',
        _ => 'provider_service_unavailable',
      };
      expect(fields['errorCode'], expected);
      expect(fields['reason'], isNot('unclassified_exception'));
      expect(fields.values.join(), isNot(contains('PRIVATE_FUNCTION_CANARY')));
    });
  }

  for (final entry in [
    (TimeoutException('PRIVATE_CANARY'), 'timed_out', 'operation_timed_out'),
    (const AgentRunCancelledException(), 'cancelled', 'agent_run_cancelled'),
    (
      const AiTransferAdmissionException(
        AiTransferAdmissionFailure.permissionRequired,
      ),
      'blocked',
      'ai_transfer_permission_required',
    ),
    (
      const AiTransferAdmissionException(
        AiTransferAdmissionFailure.unavailable,
      ),
      'failed',
      'ai_transfer_unavailable',
    ),
  ]) {
    test('runtime ${entry.$3} keeps its outcome and stable cause', () {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      AppLogger.instance.event(
        agentOrchestratorFailureEvent(entry.$1),
        fields: failureReasonFields(
          entry.$1,
          fallbackCode: AppErrorCode.agentOrchestratorFailed,
        ),
      );
      expect(logs.single, contains('event=agent.orchestrator_run.${entry.$2}'));
      expect(logs.single, contains('errorCode=${entry.$3}'));
      expect(logs.single, contains('reason='));
    });
  }

  for (final entry in [
    ('42P01', 'remote_schema_unavailable'),
    ('PGRST205', 'remote_schema_unavailable'),
    ('55P03', 'remote_database_busy'),
    ('42501', 'remote_permission_denied'),
    ('23505', 'remote_unique_constraint'),
    ('23503', 'remote_foreign_key_constraint'),
    ('23514', 'remote_check_constraint'),
    ('23502', 'remote_not_null_constraint'),
    ('PGRST301', 'remote_auth_rejected'),
    ('PGRST302', 'remote_auth_rejected'),
    ('PRIVATE_CANARY', 'remote_database_rejected'),
  ]) {
    test(
      'bounded database refusal ${entry.$1} remains an error with a reason',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await boundedOr<void>(
          Future.error(
            PostgrestException(message: 'PRIVATE_CANARY', code: entry.$1),
          ),
          fallback: null,
          within: const Duration(seconds: 1),
          onFailure: LogEvents.syncPushTimedOut,
        );
        expect(
          logs.single,
          contains('event=performance.bounded_operation.failed'),
        );
        expect(logs.single, contains('reason=${entry.$2}'));
        final code = switch (entry.$1) {
          '55P03' => AppErrorCode.remoteDatabaseBusy,
          '42501' => AppErrorCode.remotePermissionDenied,
          '23505' => AppErrorCode.remoteUniqueViolation,
          '23503' => AppErrorCode.remoteForeignKeyViolation,
          '23514' => AppErrorCode.remoteCheckViolation,
          '23502' => AppErrorCode.remoteNotNullViolation,
          '42P01' || 'PGRST205' => AppErrorCode.remoteSchemaUnavailable,
          'PGRST301' || 'PGRST302' => AppErrorCode.authFailed,
          _ => AppErrorCode.remoteDatabaseRejected,
        };
        expect(logs.single, contains('errorCode=$code'));
        expect(logs.single, isNot(contains('PRIVATE_CANARY')));
      },
    );
  }

  test(
    'missing auth session is degraded without hiding other auth errors',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await boundedOr<void>(
        Future.error(AuthSessionMissingException('PRIVATE_CANARY')),
        fallback: null,
        within: const Duration(seconds: 1),
        onFailure: LogEvents.syncPushTimedOut,
      );
      expect(
        logs.single,
        contains('event=performance.bounded_operation.degraded'),
      );
      expect(logs.single, contains('reason=signed_out'));
      expect(
        logs.single,
        contains('errorCode=sync_authenticated_session_missing'),
      );
      logs.clear();
      await boundedOr<void>(
        Future.error(
          const AuthException(
            'PRIVATE_CANARY',
            code: 'refresh_token_not_found',
          ),
        ),
        fallback: null,
        within: const Duration(seconds: 1),
        onFailure: LogEvents.syncPushTimedOut,
      );
      expect(
        logs.single,
        contains('event=performance.bounded_operation.failed'),
      );
      expect(logs.single, contains('reason=auth_session_expired'));
      expect(logs.single, isNot(contains('PRIVATE_CANARY')));
    },
  );

  test('wrapped transport retirement stays cancellation', () {
    final error = DioException(
      requestOptions: RequestOptions(),
      error: const AsyncOperationCancelledException('owner_retired'),
    );
    expect(failureIsCancelled(error), isTrue);
  });

  test('transport timeout and TLS failure retain distinct certainty', () {
    for (final error in [
      TimeoutException('PRIVATE_CANARY'),
      DioException(
        requestOptions: RequestOptions(),
        type: DioExceptionType.receiveTimeout,
      ),
    ]) {
      expect(failureIsTimedOut(error), isTrue);
    }
    final tls = diagnoseFailure(
      const HandshakeException('PRIVATE_CANARY'),
      fallbackCode: AppErrorCode.apiUnclassified,
    );
    expect(tls.code, AppErrorCode.providerTlsFailed);
    expect(tls.reason, 'tls_rejected');
    expect(tls.reason, isNot(contains('PRIVATE_CANARY')));
  });

  test('exception details never enter agent session metadata', () {
    final fields = failureReasonFields(
      StateError('PRIVATE_CANARY'),
      fallbackCode: AppErrorCode.agentOrchestratorFailed,
    );
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    AppLogger.instance.event(
      LogEvents.agentOrchestratorRunFailed,
      fields: fields,
    );
    expect(logs.single, contains('reason=invalid_state'));
    expect(logs.single, isNot(contains('PRIVATE_CANARY')));
  });
  test(
    'private SQL text is absent from both durable and exported diagnostics',
    () async {
      final root = await Directory('build').createTemp('failure-diagnosis-');
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/events.log');
      await file.create();
      final logger = AppLogger.forTesting(logFile: file);
      final error = SqliteException(
        extendedResultCode: 19,
        message: 'PRIVATE_SQL_CANARY',
      );
      logger.event(
        LogEvents.agentRuntimeSessionWriteFailed,
        fields: traceWriteFailureFields(
          error,
          phase: 'trace_maintenance',
          recordCount: 0,
          stage: 'age_prune',
          sqliteResultCode: error.resultCode,
          sqliteExtendedResultCode: error.extendedResultCode,
        ),
      );
      await logger.waitForPendingWrites();
      final content = await file.readAsString();
      final exported = AppLogger.projectSupportLogMetadata(content);
      for (final output in [content, exported]) {
        expect(output, contains('reason=sqlite_constraint'));
        expect(output, contains('errorCode=agent_trace_sql_failed'));
        expect(output, contains('stage=age_prune'));
        expect(output, contains('sqliteExtendedResultCode=19'));
        expect(output, isNot(contains('PRIVATE_SQL_CANARY')));
      }
    },
  );
}
