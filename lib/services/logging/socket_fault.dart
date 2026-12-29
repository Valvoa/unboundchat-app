// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:http/http.dart' show ClientException;

/// Finite network facts; exception messages never leave this classifier.
enum SocketFaultKind { dns, refused, timeout, reset, tls, other }

/// Classifies a transport fault without exporting exception text.
SocketFaultKind socketFaultKind(Object? error) {
  if (error is DioException) {
    if ({
      DioExceptionType.connectionTimeout,
      DioExceptionType.sendTimeout,
      DioExceptionType.receiveTimeout,
      DioExceptionType.transformTimeout,
    }.contains(error.type)) {
      return SocketFaultKind.timeout;
    }
    if (error.type == DioExceptionType.badCertificate) {
      return SocketFaultKind.tls;
    }
    return socketFaultKind(error.error);
  }
  if (error is TimeoutException) return SocketFaultKind.timeout;
  if (error is TlsException) return SocketFaultKind.tls;
  final code = error is SocketException ? error.osError?.errorCode : null;
  final message = switch (error) {
    SocketException(:final message) => message.toLowerCase(),
    ClientException(:final message) => message.toLowerCase(),
    _ => '',
  };
  if (message.contains('failed host lookup') ||
      message.contains('name or service not known') ||
      message.contains('nodename nor servname') ||
      message.contains('temporary failure in name resolution') ||
      code == 11001 ||
      code == 11004) {
    return SocketFaultKind.dns;
  }
  if ({111, 61, 10061}.contains(code) ||
      message.contains('connection refused')) {
    return SocketFaultKind.refused;
  }
  if ({110, 60, 10060}.contains(code) || message.contains('timed out')) {
    return SocketFaultKind.timeout;
  }
  if ({104, 54, 10054}.contains(code) || message.contains('connection reset')) {
    return SocketFaultKind.reset;
  }
  return SocketFaultKind.other;
}

/// A known lost route is offline; TLS and server refusals are different faults.
bool isKnownNetworkLoss(Object? error) {
  if (error is DioException) return isKnownNetworkLoss(error.error);
  if (socketFaultKind(error) == SocketFaultKind.dns) return true;
  final code = error is SocketException ? error.osError?.errorCode : null;
  final message = switch (error) {
    SocketException(:final message) => message.toLowerCase(),
    ClientException(:final message) => message.toLowerCase(),
    _ => '',
  };
  return {101, 113, 51, 65, 10051, 10065}.contains(code) ||
      message.contains('no route to host') ||
      message.contains('network is unreachable');
}
