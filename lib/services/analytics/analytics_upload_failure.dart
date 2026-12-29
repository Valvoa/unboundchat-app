// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:http/http.dart' show ClientException;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/errors/exceptions.dart';
import '../logging/log_fields.dart';
import '../logging/socket_fault.dart';

/// Fixed RPC categories; neither database messages nor response bodies survive.
enum AnalyticsRpcFailureCode {
  network,
  timeout,
  unauthorized,
  forbidden,
  rateLimited,
  serviceUnavailable,
  invalidResponse,
  database,
  other,
}

/// Local-only diagnostic view of a failed telemetry RPC.
final class AnalyticsUploadFailure with LoggableError implements Exception {
  AnalyticsUploadFailure._(
    this.code,
    this.httpStatus,
    this.socketFault,
    this.databaseCode,
    this.databaseClass,
  );

  static final _sqlState = RegExp(r'^[0-9A-Z]{5}$');
  static final _postgrestCode = RegExp(r'^PGRST[0-9]{3}$');

  /// Classifies SDK failures using only protocol codes and typed faults.
  factory AnalyticsUploadFailure.from(Object error) {
    if (error is AnalyticsUploadFailure) return error;
    final rpc = error is PostgrestException ? error.code : null;
    final databaseCode =
        rpc != null && (_sqlState.hasMatch(rpc) || _postgrestCode.hasMatch(rpc))
        ? rpc
        : null;
    final databaseClass =
        databaseCode != null && _sqlState.hasMatch(databaseCode)
        ? databaseCode.substring(0, 2)
        : null;
    final status = error is FunctionException
        ? error.status
        : error is DioException
        ? error.response?.statusCode
        : rpc != null && RegExp(r'^[1-5][0-9]{2}$').hasMatch(rpc)
        ? int.parse(rpc)
        : null;
    final code = switch (status) {
      401 => AnalyticsRpcFailureCode.unauthorized,
      403 => AnalyticsRpcFailureCode.forbidden,
      429 => AnalyticsRpcFailureCode.rateLimited,
      final int value when value >= 500 && value <= 599 =>
        AnalyticsRpcFailureCode.serviceUnavailable,
      _ when {'PGRST301', 'PGRST302', 'PGRST303'}.contains(rpc) =>
        AnalyticsRpcFailureCode.unauthorized,
      _ when rpc == '42501' => AnalyticsRpcFailureCode.forbidden,
      _ when {'PGRST000', 'PGRST001', 'PGRST002'}.contains(rpc) =>
        AnalyticsRpcFailureCode.serviceUnavailable,
      _ when {'PGRST003', '57014'}.contains(rpc) || status == 408 =>
        AnalyticsRpcFailureCode.timeout,
      _ when databaseClass == '08' => AnalyticsRpcFailureCode.network,
      _
          when {
            '40',
            '53',
            '54',
            '55',
            '57',
            '58',
            'XX',
          }.contains(databaseClass) =>
        AnalyticsRpcFailureCode.serviceUnavailable,
      _
          when error is TimeoutException ||
              socketFaultKind(error) == SocketFaultKind.timeout =>
        AnalyticsRpcFailureCode.timeout,
      _
          when error is SocketException ||
              error is HttpException ||
              error is ClientException ||
              error is TlsException ||
              error is DioException =>
        AnalyticsRpcFailureCode.network,
      _ when error is FormatException || error is TypeError =>
        AnalyticsRpcFailureCode.invalidResponse,
      _ when error is PostgrestException => AnalyticsRpcFailureCode.database,
      _ => AnalyticsRpcFailureCode.other,
    };
    return AnalyticsUploadFailure._(
      code,
      status != null && status >= 100 && status <= 599 ? status : 0,
      socketFaultKind(error),
      databaseCode,
      databaseClass,
    );
  }

  /// The bounded RPC category, independent of server-supplied prose.
  final AnalyticsRpcFailureCode code;

  /// HTTP status when known, or zero when no status was available.
  final int httpStatus;

  /// Whether [httpStatus] came from an actual protocol status field.
  bool get httpStatusKnown => httpStatus != 0;

  /// Validated protocol tokens only. Prose and malformed codes are discarded.
  final String? databaseCode;
  final String? databaseClass;

  /// Only known permanent SQL classes may retire a repeatedly failing row.
  /// Unknown codes, schema-cache errors and transport faults keep their rows.
  bool get isPermanentDatabaseFailure =>
      (code == AnalyticsRpcFailureCode.database ||
          code == AnalyticsRpcFailureCode.forbidden) &&
      {
        '0A',
        '0B',
        '0F',
        '0L',
        '0P',
        '20',
        '21',
        '22',
        '23',
        '28',
        '2B',
        '2D',
        '2F',
        '34',
        '38',
        '39',
        '3B',
        '3D',
        '3F',
        '42',
        '44',
      }.contains(databaseClass);

  /// A fixed network tag, with no endpoint or address.
  final SocketFaultKind socketFault;

  @override
  String get errorCode => switch (code) {
    AnalyticsRpcFailureCode.timeout => AppErrorCode.providerTimeout,
    AnalyticsRpcFailureCode.network => AppErrorCode.providerNetworkError,
    AnalyticsRpcFailureCode.unauthorized || AnalyticsRpcFailureCode.forbidden =>
      AppErrorCode.providerAuthenticationFailed,
    AnalyticsRpcFailureCode.rateLimited => AppErrorCode.providerRateLimited,
    AnalyticsRpcFailureCode.serviceUnavailable =>
      AppErrorCode.providerServiceUnavailable,
    _ => AppErrorCode.apiUnclassified,
  };

  @override
  Map<String, LogValue> get fields => {
    'errorCode': LogValue.errorCode(errorCode),
    'rpcCode': LogValue.name(code),
    'httpStatus': LogValue.count(httpStatus),
    'httpStatusKnown': LogValue.flag(httpStatusKnown),
    'databaseCode': LogValue.errorCode(databaseCode ?? 'unknown'),
    'databaseClass': LogValue.errorCode(databaseClass ?? 'unknown'),
    'socketFault': LogValue.name(socketFault),
  };

  @override
  String toString() => 'AnalyticsUploadFailure($errorCode)';
}
