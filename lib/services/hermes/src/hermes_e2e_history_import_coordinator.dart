// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../core/errors/exceptions.dart';
import '../../../features/hermes/drift_hermes_messenger_repository.dart';
import '../../e2e/protocol/protocol.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../hermes_e2e_gateway.dart';
import '../hermes_history_import_wire.dart';

/// Explicit history import orchestration; session authority stays with callbacks.
final class HermesE2eHistoryImportCoordinator {
  HermesE2eHistoryImportCoordinator({
    required this.repository,
    required this.requireCurrent,
    required this.gateway,
  });

  final DriftHermesMessengerRepository repository;
  final void Function() requireCurrent;
  final Future<HermesE2eGateway> Function(String) gateway;

  /// Discovers one bounded page without importing any transcript.
  Future<Map<String, dynamic>> listHistory(
    String gatewayId, {
    String after = '',
    int limit = 20,
  }) => historyImportRequest(gatewayId, {
    'command': 'list',
    'after': after,
    'limit': limit,
  });

  /// Keep [job] for retries. Each selected session gets its own job.
  Future<Map<String, dynamic>> beginHistoryImport(
    String gatewayId, {
    required String session,
    required String job,
    String? run,
    int? runTotal,
  }) => historyImportRequest(
    gatewayId,
    {'command': 'begin', 'session': session, 'job': job},
    run: run,
    runTotal: runTotal,
  );

  /// Advances only from this partition's atomically saved checkpoint.
  Future<Map<String, dynamic>> nextHistoryImportPage(
    String gatewayId,
    int conversationId,
  ) async {
    final checkpoint = await repository.historyImportCheckpoint(conversationId);
    if (checkpoint == null) {
      AppLogger.instance.event(
        LogEvents.apiHistoryImportFailed,
        fields: {
          'errorRuntimeType': LogValue.errorType(
            StateError('history_job_unavailable'),
          ),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
      protocolFail('history_job_unavailable');
    }
    return historyImportRequest(gatewayId, {
      'command': 'page',
      'job': checkpoint['job'],
      'cursor': checkpoint['cursor'],
    });
  }

  /// Sends an explicit extension command; cancellation retains imported rows.
  Future<Map<String, dynamic>> historyImportRequest(
    String gatewayId,
    Map<String, dynamic> body, {
    String? run,
    int? runTotal,
  }) async {
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.apiHistoryImportStarted,
      fields: {'operation': LogValue.name(historyImportOperation(body))},
    );
    try {
      requireCurrent();
      validateHistoryImportRequest(body);
      final actor = await gateway(gatewayId);
      final store = actor.transport.protocol.store;
      final id = hex(randomBytes(16));
      await store.transaction((s) async {
        final requests = protocolMap(
          s['historyRequests'] ?? <String, dynamic>{},
        );
        if (requests.length >= 100) protocolFail('history_request_limit');
        requests[id] = body;
        if (run != null && runTotal != null) {
          final runs = protocolMap(
            s['historyImportRuns'] ?? <String, dynamic>{},
          );
          runs[body['job'] as String] = {'run': run, 'runTotal': runTotal};
          s['historyImportRuns'] = runs;
        }
        s['historyRequests'] = requests;
      });
      final result = await actor.request(
        'history_import_v1',
        body,
        requestId: id,
      );
      requireCurrent();
      AppLogger.instance.event(
        result['state'] == 'cancelled'
            ? LogEvents.apiHistoryImportCancelled
            : LogEvents.apiHistoryImportOk,
        fields: {
          'operation': LogValue.name(historyImportOperation(body)),
          'state': LogValue.token(result['state'] as String? ?? 'catalog'),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
      return result;
    } on TimeoutException catch (error) {
      AppLogger.instance.event(
        LogEvents.apiHistoryImportTimedOut,
        fields: {
          'operation': LogValue.name(historyImportOperation(body)),
          'reason': LogValue.name(historyImportFault(error)),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          ...connectorRefusalFields(error),
        },
      );
      rethrow;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.apiHistoryImportFailed,
        fields: {
          'operation': LogValue.name(historyImportOperation(body)),
          'reason': LogValue.name(historyImportFault(error)),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          ...connectorRefusalFields(error),
        },
      );
      rethrow;
    }
  }

  Future<void> recoverHistoryRequests(HermesE2eGateway actor) async {
    try {
      final state = await actor.transport.protocol.store.readSnapshot();
      final requests = protocolMap(
        state['historyRequests'] ?? <String, dynamic>{},
      );
      if (requests.length > 100) protocolFail('history_request_limit');
      if (requests.isNotEmpty) {
        AppLogger.instance.event(
          LogEvents.apiHistoryImportStarted,
          fields: {
            'operation': LogValue.token('request_recovery'),
            'count': LogValue.count(requests.length),
          },
        );
      }
      var recovered = 0;
      for (final entry in requests.entries) {
        requireCurrent();
        final queued = (state['outbox'] as List? ?? []).any(
          (row) => row['requestId'] == entry.key,
        );
        if (queued) continue;
        final body = protocolMap(entry.value);
        validateHistoryImportRequest(body);
        await actor.transport.enqueue(
          'history_import_v1',
          body,
          requestId: entry.key,
        );
        recovered++;
      }
      if (requests.isNotEmpty) {
        AppLogger.instance.event(
          LogEvents.apiHistoryImportOk,
          fields: {
            'operation': LogValue.token('request_recovery'),
            'count': LogValue.count(recovered),
          },
        );
      }
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.apiHistoryImportFailed,
        fields: {
          'operation': LogValue.token('request_recovery'),
          'reason': LogValue.name(historyImportFault(error)),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          ...connectorRefusalFields(error),
        },
      );
      rethrow;
    }
  }

  Future<void> applyHistoryImport(
    String id,
    SecureProtocolStore store,
    Map<String, dynamic> p,
  ) async {
    try {
      final state = await store.readSnapshot();
      final request = state['historyRequests']?[p['request_id']];
      // A connector reply is broadcast to trusted devices. Only the requesting
      // app projects it; another device must make its own explicit selection.
      if (request == null) return;
      final b = protocolMap(p['body']);
      if (request['command'] != b['command'] ||
          request['job'] != b['job'] ||
          request['command'] == 'begin' &&
              request['session'] != b['session']['session'] ||
          request['command'] == 'page' &&
              canonicalString(request['cursor']) !=
                  canonicalString(b['cursor'])) {
        protocolFail('history_reply_mismatch');
      }
      if (b['command'] != 'list') {
        final metadata = state['historyImportRuns']?[b['job']];
        await repository.applyHistoryImport(
          id,
          b,
          run: metadata?['run'] as String?,
          runTotal: metadata?['runTotal'] as int?,
        );
      }
      await store.transaction((s) async {
        final requests = protocolMap(
          s['historyRequests'] ?? <String, dynamic>{},
        );
        requests.remove(p['request_id']);
        s['historyRequests'] = requests;
      });
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.apiHistoryImportFailed,
        fields: {
          'reason': LogValue.name(historyImportFault(error)),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            AppErrorCode.agentSessionPersistFailed,
          ),
        },
      );
      rethrow;
    }
  }
}
