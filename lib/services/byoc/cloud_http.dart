// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../api/api_logging_interceptor.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'boot_pairing_log.dart';
import 'byoc_models.dart';

/// A dedicated transport uses only content-free release diagnostics and never
/// retries a server creation. Redirects are never followed.
final class CloudHttp {
  CloudHttp(
    String origin, {
    HttpClientAdapter? adapter,
    this.deadline = const Duration(seconds: 30),
  }) : _dio = Dio(
         BaseOptions(
           baseUrl: origin,
           connectTimeout: deadline,
           sendTimeout: deadline,
           receiveTimeout: deadline,
           followRedirects: false,
           validateStatus: (status) => status != null,
         ),
       ) {
    ApiLoggingInterceptor.attachTo(_dio);
    if (adapter != null) _dio.httpClientAdapter = adapter;
  }

  final Dio _dio;
  final Duration deadline;
  final _requests = <CancelToken>{};
  final _retired = Completer<void>();

  void _requireActive() {
    if (!_retired.isCompleted) return;
    const error = ByocException(ByocFailure.unknown);
    bootPairingLog('byoc_cloud', 'blocked', error: error);
    throw error;
  }

  /// Wake polling immediately, including injected sleeps that never finish.
  Future<void> pause(
    Duration duration, {
    Future<void> Function(Duration)? sleep,
  }) async {
    _requireActive();
    Timer? timer;
    final tick = Completer<void>();
    final delay = sleep != null ? sleep(duration) : tick.future;
    if (sleep == null) timer = Timer(duration, tick.complete);
    try {
      await Future.any([delay, _retired.future]);
      _requireActive();
    } finally {
      timer?.cancel();
    }
  }

  void retire() {
    if (_retired.isCompleted) return;
    _retired.complete();
    bootPairingLog('byoc_cloud_retire', 'cancelled', count: _requests.length);
    for (final request in _requests) {
      request.cancel();
    }
  }

  /// Cancels pending I/O on a total deadline; a late reply grants no success.
  Future<Map<String, dynamic>> request(
    String token,
    String method,
    String path, {
    Map<String, dynamic>? data,
    Map<String, dynamic>? query,
    bool missingIsEmpty = false,
    String? operation,
  }) async {
    _requireActive();
    final watch = Stopwatch()..start();
    if (operation != null) bootPairingLog(operation, 'started', httpStep: true);
    final cancel = CancelToken();
    _requests.add(cancel);
    try {
      final result = await bounded(
        _send(
          token,
          method,
          path,
          data,
          query,
          cancel,
          missingIsEmpty,
          operation,
          watch,
        ),
        within: deadline,
        onTimeout: LogEvents.apiHttpRequestTimedOut,
        fields: {
          'operation': LogValue.token('byoc_cloud_request'),
          'errorCode': LogValue.errorCode(AppErrorCode.byocUnknown),
        },
      );
      _requireActive();
      return result;
    } on Object catch (error) {
      final safeError = error is TimeoutException
          ? const ByocException(ByocFailure.unknown, timedOut: true)
          : error;
      if (operation != null) {
        bootPairingLog(
          operation,
          'failed',
          error: safeError,
          elapsed: watch.elapsed,
          httpStep: true,
        );
      }
      if (error is TimeoutException) {
        throw const ByocException(ByocFailure.unknown, timedOut: true);
      }
      rethrow;
    } finally {
      // This token contains no credentials, and cancellation never retries.
      cancel.cancel();
      _requests.remove(cancel);
    }
  }

  Future<Map<String, dynamic>> _send(
    String token,
    String method,
    String path,
    Map<String, dynamic>? data,
    Map<String, dynamic>? query,
    CancelToken cancel,
    bool missingIsEmpty,
    String? operation,
    Stopwatch watch,
  ) async {
    try {
      final response = await _dio.request<dynamic>(
        path,
        data: data,
        queryParameters: query,
        cancelToken: cancel,
        options: Options(
          method: method,
          headers: {'Authorization': 'Bearer $token'},
        ),
      );
      final status = response.statusCode!;
      if (missingIsEmpty &&
          method == 'GET' &&
          status >= 200 &&
          status < 300 &&
          (response.data is! Map<String, dynamic> ||
              (response.data as Map<String, dynamic>).isEmpty)) {
        throw ByocException(ByocFailure.unknown, httpStatus: status);
      }
      if (operation != null &&
          (status >= 200 && status < 300 || missingIsEmpty && status == 404)) {
        bootPairingLog(
          operation,
          'ok',
          httpStatus: status,
          httpStep: true,
          elapsed: watch.elapsed,
        );
      }
      if (missingIsEmpty && status == 404) return {};
      if (status < 200 || status >= 300) {
        throw mapCloudError(status, response.data);
      }
      if (status == 204 || response.data == null || response.data == '') {
        return {};
      }
      if (response.data is! Map<String, dynamic>) {
        throw const ByocException(ByocFailure.unknown);
      }
      return response.data as Map<String, dynamic>;
    } on DioException catch (error) {
      // Never pass DioException to logging: it holds the token and user_data.
      if ({
        DioExceptionType.connectionTimeout,
        DioExceptionType.sendTimeout,
        DioExceptionType.receiveTimeout,
      }.contains(error.type)) {
        throw TimeoutException('BYOC request deadline');
      }
      throw const ByocException(ByocFailure.unknown);
    }
  }

  /// Page numbers are local. Provider-supplied URLs can never receive the token.
  Future<List<Map<String, dynamic>>> pages(
    String token,
    String path,
    String key, {
    Map<String, dynamic> query = const {},
  }) async {
    final rows = <Map<String, dynamic>>[];
    for (var page = 1; page <= 1000; page++) {
      final body = await request(
        token,
        'GET',
        path,
        query: {...query, 'page': page, 'per_page': 50},
      );
      rows.addAll(objects(body[key]));
      final pagination = (body['meta'] as Map?)?['pagination'] as Map?;
      final next = pagination?['next_page'];
      final links = (body['links'] as Map?)?['pages'] as Map?;
      if (next == null && links?['next'] == null) return rows;
    }
    throw const ByocException(ByocFailure.unknown);
  }

  void close() {
    retire();
    _dio.close(force: true);
  }
}

/// Only known machine codes or fixed documented phrases refine a rejection.
ByocException mapCloudError(int status, Object? body) {
  final map = body is Map ? body : const {};
  final error = map['error'] is Map ? map['error'] as Map : map;
  final code = error['code'] ?? error['id'];
  final message = error['message'] is String
      ? (error['message'] as String).toLowerCase()
      : '';
  final failure = switch (status) {
    401 => ByocFailure.invalidToken,
    429 => ByocFailure.rateLimited,
    >= 500 => ByocFailure.unknown,
    _
        when {
              'resource_limit_exceeded',
              'limit_exceeded',
              'droplet_limit_exceeded',
            }.contains(code) ||
            message.contains('droplet limit') ||
            message.contains('quota exceeded') =>
      ByocFailure.insufficientQuota,
    _
        when {
              'resource_unavailable',
              'resource_unavailable_in_location',
            }.contains(code) ||
            message.contains('not available in this region') =>
      ByocFailure.locationUnavailable,
    403 => ByocFailure.permissionMissing,
    _ => ByocFailure.unknown,
  };
  return ByocException(
    failure,
    httpStatus: status,
    providerCode: switch (code) {
      'resource_in_use' ||
      'forbidden' ||
      'unauthorized' ||
      'invalid_input' ||
      'resource_limit_exceeded' ||
      'limit_exceeded' ||
      'droplet_limit_exceeded' ||
      'resource_unavailable' ||
      'resource_unavailable_in_location' ||
      'rate_limit_exceeded' ||
      'server_error' ||
      'unprocessable_entity' ||
      'action_failed' ||
      'not_found' => code as String,
      _ => 'unknown',
    },
  );
}

/// Provider JSON is untrusted; malformed results must never look like success.
List<Map<String, dynamic>> objects(Object? value) {
  if (value is! List) throw const ByocException(ByocFailure.unknown);
  return value.map(object).toList();
}

Map<String, dynamic> object(Object? value) {
  if (value is! Map<String, dynamic>) {
    throw const ByocException(ByocFailure.unknown);
  }
  return value;
}

String identifier(Object? value) {
  final result = value is int || value is String ? '$value' : '';
  if (!RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}$').hasMatch(result)) {
    throw const ByocException(ByocFailure.unknown);
  }
  return result;
}

/// Resource paths accept provider IDs only, never arbitrary path fragments.
int numericId(String value) {
  final parsed = int.tryParse(value);
  if (parsed == null || parsed <= 0) {
    throw const ByocException.conflict(ByocConflict.resourceIdInvalid);
  }
  return parsed;
}
