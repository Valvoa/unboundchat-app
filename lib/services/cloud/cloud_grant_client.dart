// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart';

import '../../core/network/http_client_factory.dart';
import '../../core/async/bounded.dart';
import '../api/api_logging_interceptor.dart';
import '../e2e/device_key_store.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'service_grant.dart';
import 'cloud_grant_failure.dart';

enum CloudOperation {
  enroll,
  purchase,
  invite,
  join,
  revokeMember,
  revokeDevice,
  cancelInvite,
  grant,
}

/// Testable device-proof port. Production uses the existing E2E key store.
abstract interface class CloudDeviceSigner {
  Future<String> publicKey();
  Future<List<int>> sign(List<int> message);
}

/// Signs grant challenges with this device's existing E2E signing key, so a
/// grant is bound to the same identity the mailbox already trusts.
final class E2eCloudDeviceSigner implements CloudDeviceSigner {
  E2eCloudDeviceSigner(this.store, {this.initialize = false});
  final DeviceKeyStore store;
  final bool initialize;
  @override
  Future<String> publicKey() async {
    final keys = initialize
        ? await store.loadOrCreate()
        : await store.publicKeys();
    return cloudBase64(keys.signingKey.bytes);
  }

  @override
  Future<List<int>> sign(List<int> message) async =>
      (await store.sign(message)).bytes;
}

abstract interface class CloudGrantTransport {
  Future<Map<String, dynamic>> post(String route, Map<String, dynamic> body);
}

/// Carries the current account session; no app-supplied entitlement claim.
final class DioCloudGrantTransport implements CloudGrantTransport {
  DioCloudGrantTransport({
    required Uri endpoint,
    HttpClientFactory httpClientFactory = createHttpClient,
    HttpClientAdapter? adapter,
    this.accessToken,
  }) : _endpoint = endpoint,
       _dio = httpClientFactory(
         BaseOptions(
           connectTimeout: const Duration(seconds: 10),
           sendTimeout: const Duration(seconds: 15),
           receiveTimeout: const Duration(seconds: 15),
           followRedirects: false,
         ),
       ) {
    if (endpoint.scheme != 'https' ||
        endpoint.host.isEmpty ||
        endpoint.userInfo.isNotEmpty ||
        endpoint.hasQuery ||
        endpoint.hasFragment) {
      throw ArgumentError('Cloud requires an HTTPS endpoint');
    }
    if (adapter != null) {
      _dio.httpClientAdapter = adapter;
    }
    // Metadata only (method, host, path, status, timing); never bodies.
    ApiLoggingInterceptor.attachTo(_dio);
  }
  final String? Function()? accessToken;
  final Uri _endpoint;
  final Dio _dio;

  @override
  Future<Map<String, dynamic>> post(
    String route,
    Map<String, dynamic> body,
  ) async {
    try {
      if (route != 'challenge' && route != 'prove') {
        throw const FormatException();
      }
      final token = accessToken?.call();
      if (accessToken != null && (token == null || token.isEmpty)) {
        throw StateError('Cloud account session unavailable');
      }
      final response = await _dio.post<Object>(
        '${_endpoint.toString().replaceAll(RegExp(r'/+$'), '')}/$route',
        data: body,
        options: Options(
          headers: {if (token != null) 'Authorization': 'Bearer $token'},
        ),
      );
      return response.data as Map<String, dynamic>;
    } on DioException catch (error) {
      final body = error.response?.data;
      if (body is Map &&
          const {
            'cloud_account_retired',
            'cloud_device_revoked',
            'cloud_member_revoked',
          }.contains(body['error_code'])) {
        throw CloudGrantRevoked();
      }
      if ([
        DioExceptionType.connectionTimeout,
        DioExceptionType.sendTimeout,
        DioExceptionType.receiveTimeout,
      ].contains(error.type)) {
        throw TimeoutException('Cloud outcome unknown');
      }
      // Dio carries request/response bodies. Never return those to log callers.
      throw StateError('Cloud request unavailable');
    }
  }

  void close() => _dio.close(force: true);
}

/// Session-only data layer. No grant, invite or receipt persistence.
final class CloudGrantClient {
  CloudGrantClient({
    required this.transport,
    required this.signer,
    this.budget = const Duration(seconds: 40),
  });
  final CloudGrantTransport transport;
  final CloudDeviceSigner signer;
  final Duration budget;

  /// A timeout means UNKNOWN. Callers must refresh before retrying a mutation.
  Future<Map<String, dynamic>> execute(
    CloudOperation operation, {
    Map<String, dynamic> data = const {},
    String? receipt,
  }) async {
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.subscriptionCloudOperationStarted,
      fields: {'operation': LogValue.name(operation)},
    );
    final ({Map<String, dynamic>? value, bool failed, bool revoked}) attempt;
    try {
      attempt = await bounded(
        _attempt(operation, data, receipt, watch),
        within: budget,
        onTimeout: LogEvents.subscriptionCloudOperationTimedOut,
        fields: {
          'operation': LogValue.name(operation),
          ...asyncFailureFields(
            TimeoutException('Cloud outcome unknown'),
            source: 'cloud',
            operation: 'request',
            category: 'subscription',
          ),
        },
      );
    } on TimeoutException {
      // bounded owns the unknown outcome; sessions keep unexpired rights.
      throw CloudGrantOperationTimeout();
    }
    if (attempt.revoked) throw CloudGrantRevoked();
    if (attempt.failed) throw CloudGrantOperationFailure();
    AppLogger.instance.event(
      LogEvents.subscriptionCloudOperationOk,
      fields: {
        'operation': LogValue.name(operation),
        'elapsedMs': LogValue.elapsed(watch.elapsed),
      },
    );
    return attempt.value!;
  }

  Future<({Map<String, dynamic>? value, bool failed, bool revoked})> _attempt(
    CloudOperation operation,
    Map<String, dynamic> data,
    String? receipt,
    Stopwatch watch,
  ) async {
    try {
      return (
        value: await _execute(operation, data, receipt),
        failed: false,
        revoked: false,
      );
    } on TimeoutException {
      // bounded must never receive an exception containing a platform payload.
      throw TimeoutException('Cloud outcome unknown');
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.subscriptionCloudOperationFailed,
        fields: {
          ...asyncFailureFields(
            error,
            source: 'cloud',
            operation: 'request',
            category: 'subscription',
          ),
          'operation': LogValue.name(operation),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      // A result keeps non-timeout failures out of bounded's timeout fields.
      return (value: null, failed: true, revoked: error is CloudGrantRevoked);
    }
  }

  Future<Map<String, dynamic>> _execute(
    CloudOperation operation,
    Map<String, dynamic> data,
    String? receipt,
  ) async {
    final watch = Stopwatch()..start();
    void requireTime() {
      if (watch.elapsed >= budget) {
        throw TimeoutException('Cloud outcome unknown');
      }
    }

    final key = await signer.publicKey();
    final wireAction = switch (operation) {
      CloudOperation.revokeMember => 'revoke_member',
      CloudOperation.revokeDevice => 'revoke_device',
      CloudOperation.cancelInvite => 'cancel_invite',
      _ => operation.name,
    };
    final challengeData = Map<String, dynamic>.from(data);
    if (operation == CloudOperation.purchase) {
      if (receipt == null || receipt.isEmpty) {
        throw const FormatException('Store proof required');
      }
      challengeData['receipt_hash'] = (await Sha256().hash(
        utf8.encode(receipt),
      )).bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    }
    requireTime();
    final challenge = await transport.post('challenge', {
      'action': wireAction,
      'device_key': key,
      'data': challengeData,
    });
    final message = challenge['message'] as String;
    final id = challenge['challenge_id'] as String;
    // Never sign arbitrary bytes from a transport: check domain + own key/action.
    final lines = message.split('\n');
    final expected = Map<String, dynamic>.from(challengeData);
    if (expected.containsKey('token')) {
      final token = expected.remove('token') as String;
      expected['token_hash'] = (await Sha256().hash(
        utf8.encode(token),
      )).bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    }
    if (lines.length != 6 ||
        lines[0] != 'unbound-cloud.challenge.v1' ||
        lines[1] != id ||
        lines[3] != wireAction ||
        lines[4] != key ||
        cloudDecode64(lines[2]).length != 32) {
      throw const FormatException('Cloud challenge rejected');
    }
    final payload =
        jsonDecode(utf8.decode(cloudDecode64(lines[5])))
            as Map<String, dynamic>;
    if (payload.length != expected.length ||
        expected.entries.any((e) => payload[e.key] != e.value)) {
      throw const FormatException('Cloud challenge scope rejected');
    }
    requireTime();
    final proof = cloudBase64(await signer.sign(utf8.encode(message)));
    requireTime();
    final result = await transport.post('prove', {
      'challenge_id': id,
      'signature': proof,
      'receipt': ?receipt,
    });
    if (result['status'] == 'revoked') throw CloudGrantRevoked();
    if (result.containsKey('error_code')) {
      throw StateError('Cloud service rejected the operation');
    }
    return result;
  }
}
