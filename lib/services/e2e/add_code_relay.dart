// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../core/network/http_client_factory.dart';
import '../../core/async/bounded.dart';
import '../api/api_logging_interceptor.dart';
import '../logging/log_events.dart';
import '../logging/failure_diagnosis.dart';
import 'add_code_diagnostics.dart';
import 'protocol/protocol.dart';
import 'protocol/trusted_add_code.dart';

/// Public ciphertext transport. This client deliberately has no body logger,
/// auth interceptor, redirects, or dependency on a Supabase account.
final class AddCodeRelay {
  AddCodeRelay({
    required Uri origin,
    Dio? dio,
    HttpClientFactory httpClientFactory = createHttpClient,
  }) : origin = Uri.parse(origin.origin),
       _dio = dio ?? httpClientFactory() {
    if (origin.scheme != 'https' || origin.userInfo.isNotEmpty) {
      protocolFail('invalid_shape');
    }
    ApiLoggingInterceptor.attachTo(_dio);
  }

  final Uri origin;
  final Dio _dio;

  /// The provider owns this isolated transport and retires pending reads.
  void close() => _dio.close(force: true);

  Future<T> _trace<T>(
    AddCodeOperation operation,
    Future<T> Function() action,
  ) async {
    final watch = Stopwatch()..start();
    final operationId = nextAddCodeOperationId();
    addCodeEvent(operation, 'started', operationId: operationId);
    try {
      final result = await action();
      addCodeEvent(
        operation,
        'ok',
        elapsed: watch.elapsed,
        operationId: operationId,
      );
      return result;
    } on Object catch (error) {
      addCodeEvent(
        operation,
        'unavailable',
        error: error,
        elapsed: watch.elapsed,
        operationId: operationId,
      );
      rethrow;
    }
  }

  Future<({int? status, Map<String, dynamic> body})> _request(
    String path, {
    required int limit,
    Map<String, dynamic>? body,
  }) async {
    final cancel = CancelToken();
    var phase = 'request';
    int? status;
    try {
      return await bounded(
        () async {
          final response = await _dio.request<ResponseBody>(
            origin.resolve(path).toString(),
            data: body == null ? null : canonicalString(body),
            cancelToken: cancel,
            options: Options(
              method: body == null ? 'GET' : 'POST',
              followRedirects: false,
              maxRedirects: 0,
              responseType: ResponseType.stream,
              receiveTimeout: const Duration(seconds: 10),
              sendTimeout: const Duration(seconds: 10),
              headers: {'Content-Type': 'application/json'},
              validateStatus: (_) => true,
            ),
          );
          status = response.statusCode;
          phase = 'response';
          final stream = response.data;
          if (stream == null) protocolFail('invalid_shape');
          final bytes = <int>[];
          await for (final chunk in stream.stream) {
            if (bytes.length + chunk.length > limit) {
              protocolFail('limit_exceeded');
            }
            bytes.addAll(chunk);
          }
          phase = 'decode';
          return (
            status: response.statusCode,
            body: protocolMap(jsonDecode(utf8.decode(bytes))),
          );
        }(),
        within: const Duration(seconds: 12),
        onTimeout: LogEvents.apiAddCodeTimedOut,
        // _trace owns the operation, including schema/HTTP failures below.
        reportError: _propagateTransportError,
      );
    } on TimeoutException {
      throw AddCodeTransportTimeout((
        phase: phase,
        dioType: 'none',
        status: status,
      ));
    } on DioException catch (error) {
      final details = (
        phase: phase,
        dioType: error.type.name,
        status: error.response?.statusCode ?? status,
      );
      if (failureIsTimedOut(error)) throw AddCodeTransportTimeout(details);
      throw AddCodeTransportFailure(details);
    } on FormatException catch (error) {
      throw AddCodeTransportFailure(
        (phase: phase, dioType: 'none', status: status),
        switch (error.message) {
          'limit_exceeded' => 'limit_exceeded',
          'invalid_shape' => 'invalid_shape',
          _ => 'add_code_transport_unavailable',
        },
      );
    } on Object {
      // The outer operation logs the sanitized classification exactly once.
      throw AddCodeTransportFailure((
        phase: phase,
        dioType: 'none',
        status: status,
      ));
    } finally {
      cancel.cancel('add_code_request_finished');
    }
  }

  // The caller's _trace reports the sanitized error exactly once.
  static Never _propagateTransportError(Object error, Duration elapsed) =>
      Error.throwWithStackTrace(error, StackTrace.current);

  /// Only this exact positive response enables discovery. Unknown is disabled.
  Future<bool> available() async {
    final watch = Stopwatch()..start();
    final operationId = nextAddCodeOperationId();
    addCodeEvent(
      AddCodeOperation.availability,
      'started',
      operationId: operationId,
    );
    try {
      final response = await _request(
        '/e2e/v6/add-code/availability',
        limit: 128,
      );
      if (response.status != 200) _success(response);
      if (response.status != 200 ||
          response.body.length != 1 ||
          response.body['enabled'] != true) {
        protocolFail('unavailable');
      }
      addCodeEvent(
        AddCodeOperation.availability,
        'ok',
        enabled: true,
        elapsed: watch.elapsed,
        operationId: operationId,
      );
      return true;
      // log-hygiene: ignore addCodeEvent owns this fail-closed availability diagnostic.
    } on Object catch (error) {
      addCodeEvent(
        AddCodeOperation.availability,
        'unavailable',
        error: error,
        enabled: false,
        elapsed: watch.elapsed,
        operationId: operationId,
      );
      return false;
    }
  }

  /// Fetches a whole bounded bucket. Code validation precedes all network work.
  Future<List<Map<String, dynamic>>> fetch(String input) =>
      _trace(AddCodeOperation.fetch, () async {
        final parsed = await TrustedAddCode.parse(input);
        final body = await _fetchBucket(parsed['locator']!);
        exact(body, ['records']);
        final records = body['records'];
        if (records is! List ||
            records.isEmpty ||
            records.length > 4 ||
            canonical(records).length > 163842) {
          protocolFail('limit_exceeded');
        }
        final ids = <String>{};
        final result = <Map<String, dynamic>>[];
        for (final raw in records) {
          final record = protocolMap(raw);
          if (canonical(record).length > 40960) protocolFail('limit_exceeded');
          exact(record, ['header', 'nonce', 'ciphertext']);
          TrustedAddCode.recordAad(protocolMap(record['header']));
          requireHex(record['nonce'], 12);
          requireHex(record['ciphertext'], 16400);
          if (!ids.add(record['header']['record_id'] as String) ||
              record['header']['origin'] != origin.origin ||
              record['header']['locator'] != parsed['locator']) {
            protocolFail('scope_mismatch');
          }
          result.add(record);
        }
        return result;
      });

  Future<Map<String, dynamic>> _fetchBucket(String locator) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return _success(
          await _request(
            '/e2e/v6/add-code/fetch',
            limit: 164000,
            body: {'locator': locator},
          ),
        );
      } on AddCodeTransportDiagnostic catch (error) {
        final status = error.details.status;
        if (attempt != 0 || status == null || status < 500 || status > 599) {
          rethrow;
        }
        // Discovery is read-only. One paced retry of a server failure stays
        // below the public fetch ceiling with five admitted submissions/min;
        // quota refusals and invalid successful buckets never trigger it.
        const delay = Duration(seconds: 2);
        addCodeEvent(
          AddCodeOperation.fetch,
          'fetch_retry_scheduled',
          error: error,
          count: 1,
          pollInterval: delay,
        );
        await Future<void>.delayed(delay);
      }
    }
  }

  /// Saved exact packets may be retried; pending never means redemption failed.
  Future<Map<String, dynamic>> ticket(Map<String, dynamic> packet) =>
      _trace(AddCodeOperation.ticket, () async {
        final body = _success(
          await _request('/e2e/v6/add-code/ticket', limit: 81920, body: packet),
        );
        if (body['pending'] == true) {
          exact(body, ['pending']);
        } else {
          exact(body, ['packet']);
          final result = protocolMap(body['packet']);
          exact(result, ['header', 'enc', 'ciphertext']);
          exact(protocolMap(result['header']), [
            'extension',
            'revision',
            'origin',
            'ticket_id',
            'request_id',
          ]);
          if (canonicalString(result['header']) !=
              canonicalString(packet['header'])) {
            protocolFail('scope_mismatch');
          }
          requireHex(result['enc'], 32);
          requireHex(result['ciphertext'], 32784);
        }
        return body;
      });

  /// Read-only signed B queries remain independent of ordinary App cursors.
  /// The caller must authenticate the returned HPKE plaintext before using it.
  Future<Map<String, dynamic>> status(
    String binding,
    Map<String, dynamic> request,
  ) => _trace(AddCodeOperation.reconcile, () async {
    requireBinding(binding);
    final body = _success(
      await _request(
        '/e2e/v6/add-code/status?binding=$binding',
        limit: 150000,
        body: {'type': 'add_code_join_status', 'request': request},
      ),
    );
    if (body['type'] == 'add_code_read_pending') {
      exact(body, ['type', 'request_id']);
    } else {
      exact(body, ['type', 'request_id', 'enc', 'ciphertext']);
      if (body['type'] != 'add_code_status_result') {
        protocolFail('invalid_shape');
      }
      requireHex(body['enc'], 32);
      requireHex(body['ciphertext'], 65552);
    }
    requireHex(body['request_id'], 16);
    if (body['request_id'] != request['body']?['request_id']) {
      protocolFail('scope_mismatch');
    }
    return body;
  });

  Map<String, dynamic> _success(
    ({int? status, Map<String, dynamic> body}) response,
  ) {
    if (response.status != 200) {
      // _trace owns the operation outcome; retain the HTTP refusal separately
      // because response bodies and URLs must never enter its exported error.
      addCodeEvent(
        AddCodeOperation.reconcile,
        'http_refused',
        count: response.status ?? 0,
        error: const FormatException('unavailable'),
      );
      throw AddCodeTransportFailure((
        phase: 'http',
        dioType: 'none',
        status: response.status,
      ), 'unavailable');
    }
    return response.body;
  }

  /// Historical saved-survivor authorization is independent of App admission.
  Future<Map<String, dynamic>> terminal(
    String binding,
    Map<String, dynamic> request,
  ) => _trace(AddCodeOperation.reconcile, () async {
    requireBinding(binding);
    final body = _success(
      await _request(
        '/e2e/v6/add-code/terminal?binding=$binding',
        limit: 150000,
        body: {'type': 'add_terminal_fetch', 'request': request},
      ),
    );
    exact(
      body,
      body['type'] == 'add_code_read_pending'
          ? ['type', 'request_id']
          : ['type', 'request_id', 'enc', 'ciphertext'],
    );
    if (!{
          'add_code_read_pending',
          'add_terminal_result',
        }.contains(body['type']) ||
        body['request_id'] != request['body']['request_id']) {
      protocolFail('scope_mismatch');
    }
    if (body['type'] == 'add_terminal_result') {
      requireHex(body['enc'], 32);
      requireHex(body['ciphertext'], 65552);
    }
    return body;
  });
}

/// One sequential worker processes all candidates, including conflict checks.
/// No keys or plaintext cross back until the entire bucket has been checked.
Future<Map<String, dynamic>> openAddCodeRecords(
  String input,
  List<Map<String, dynamic>> records,
  String origin,
  int now,
) async {
  final watch = Stopwatch()..start();
  final operationId = nextAddCodeOperationId();
  addCodeEvent(AddCodeOperation.open, 'started', operationId: operationId);
  try {
    if (records.isEmpty ||
        records.length > 4 ||
        canonical(records).length > 163842) {
      protocolFail('limit_exceeded');
    }
    final result = await compute(_openRecords, (input, records, origin, now));
    if (result.$2 > 0) {
      addCodeEvent(
        AddCodeOperation.open,
        'candidate_unavailable',
        count: result.$2,
        error: const FormatException('candidate_unavailable'),
        operationId: operationId,
      );
    }
    addCodeEvent(
      AddCodeOperation.open,
      'ok',
      count: records.length,
      elapsed: watch.elapsed,
      operationId: operationId,
    );
    return result.$1;
  } on Object catch (error) {
    addCodeEvent(
      AddCodeOperation.open,
      'unavailable',
      error: error,
      elapsed: watch.elapsed,
      operationId: operationId,
    );
    rethrow;
  }
}

Future<(Map<String, dynamic>, int)> _openRecords(
  (String, List<Map<String, dynamic>>, String, int) args,
) async {
  final (input, records, origin, now) = args;
  final matches = <Map<String, dynamic>>[];
  var misses = 0;
  for (final record in records) {
    try {
      matches.add(await TrustedAddCode.openRecord(input, record, origin, now));
      // log-hygiene: ignore openAddCodeRecords reports misses and terminal errors.
    } on Object {
      // The foreground boundary reports this count; isolate-local log sinks
      // cannot supply the user's exported foreground operation log.
      misses++;
    }
  }
  if (matches.length != 1) {
    protocolFail(matches.isEmpty ? 'unavailable' : 'protocol_conflict');
  }
  return (matches.single, misses);
}
