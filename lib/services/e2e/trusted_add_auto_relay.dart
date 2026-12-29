// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';

import '../../core/network/http_client_factory.dart';
import '../../core/async/bounded.dart';
import '../api/api_logging_interceptor.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'protocol/protocol.dart';
import 'protocol/trusted_add_auto.dart';
import 'protocol/trusted_add_auto_discovery.dart';
import 'protocol/trusted_add_code.dart';
import 'protocol/trusted_add_auto_adapter.dart';
import 'trusted_add_auto_diagnostics.dart';
import 'trusted_add_auto_socket.dart';

/// Build switch: --dart-define=UNBOUND_TRUSTED_ADD_AUTO_ENABLED=true.
/// Default OFF for all builds, including production. Tests opt in explicitly.
/// This grants no authority: authenticated peer negotiation remains mandatory.
const trustedAddAutoEnabled = bool.fromEnvironment(
  'UNBOUND_TRUSTED_ADD_AUTO_ENABLED',
  defaultValue: false,
);
const trustedAddAutoCapability = 'trusted_add_auto_v1_r7';

/// Isolated, bounded canonical ciphertext transport with no account credentials,
/// redirects, plaintext logging interceptor or permissive JSON decoder.
final class TrustedAddAutoRelay {
  TrustedAddAutoRelay({
    required Uri origin,
    Dio? dio,
    HttpClientFactory httpClientFactory = createHttpClient,
    this.enabled = trustedAddAutoEnabled,
    this.socketConnect = TrustedAddAutoSocket.connect,
  }) : origin = Uri.parse(origin.origin),
       _dio = dio ?? httpClientFactory() {
    if (origin.scheme != 'https' ||
        origin.userInfo.isNotEmpty ||
        origin.hasQuery ||
        origin.hasFragment ||
        (origin.path.isNotEmpty && origin.path != '/')) {
      protocolFail('invalid_shape');
    }
    ApiLoggingInterceptor.attachTo(_dio);
    AppLogger.instance.event(
      LogEvents.addAutoNegotiateProgress,
      fields: {
        'mode': LogValue.token('r7'),
        'phase': LogValue.token('configured'),
        'count': LogValue.count(enabled ? 1 : 0),
      },
    );
  }
  final Uri origin;
  final Dio _dio;
  final bool enabled;
  final Future<AddAutoReadSocket> Function(Uri) socketConnect;
  void close() => _dio.close(force: true);
  Future<T> _trace<T>(AddAutoOperation op, Future<T> Function() action) =>
      traceAddAuto(op, AddAutoSide.joiner, action);

  Future<({int status, Map<String, dynamic> body})> _request(
    String path, {
    Map<String, dynamic>? body,
    required int limit,
    int waitMs = 0,
  }) async {
    final cancel = CancelToken();
    try {
      return await bounded(
        () async {
          final result = await _dio.request<ResponseBody>(
            origin.resolve(path).toString(),
            data: body == null ? null : canonicalString(body),
            cancelToken: cancel,
            options: Options(
              method: body == null ? 'GET' : 'POST',
              followRedirects: false,
              maxRedirects: 0,
              responseType: ResponseType.stream,
              validateStatus: (_) => true,
              sendTimeout: const Duration(seconds: 10),
              receiveTimeout: Duration(milliseconds: waitMs + 10000),
              headers: {'Content-Type': 'application/json'},
            ),
          );
          final stream = result.data;
          if (stream == null) protocolFail('invalid_shape');
          final bytes = <int>[];
          await for (final chunk in stream.stream) {
            if (bytes.length + chunk.length > limit) {
              protocolFail('limit_exceeded');
            }
            bytes.addAll(chunk);
          }
          return (
            status: result.statusCode ?? 0,
            body: protocolMap(parseCanonical(bytes, maxBytes: limit)),
          );
        }(),
        within: Duration(milliseconds: waitMs + 12000),
        onTimeout: LogEvents.addAutoReadTimedOut,
        // The enclosing operation owns the content-free outcome diagnostic.
        reportError: (error, elapsed) =>
            Error.throwWithStackTrace(error, StackTrace.current),
      );
    } on DioException catch (error) {
      if ({
        DioExceptionType.connectionTimeout,
        DioExceptionType.sendTimeout,
        DioExceptionType.receiveTimeout,
      }.contains(error.type)) {
        throw TimeoutException('delivery_unknown');
      }
      throw const FormatException('temporarily_unavailable');
    } finally {
      cancel.cancel('finished');
    }
  }

  Map<String, dynamic> _success(({int status, Map<String, dynamic> body}) r) {
    if (r.status == 200) return r.body;
    TrustedAddAutoAdapter.checkHttpBody('error', r.body);
    final code = r.body['error'] as String;
    if ({
      'not_found',
      'unknown_operation',
      'unsupported_operation',
    }.contains(code)) {
      protocolFail('upgrade_required');
    }
    protocolFail(
      AddAutoFailure.values.any((f) => f.code == code) ? code : 'unavailable',
    );
  }

  Future<AddAutoDiscovery> _discovery(
    String stage, {
    String? input,
    int Function()? now,
  }) async {
    final trace = AddAutoTrace(AddAutoOperation.discover, AddAutoSide.joiner);
    try {
      final parsed = input == null ? null : await TrustedAddCode.parse(input);
      final r = await _request(
        '/e2e/v7/add-auto/$stage',
        body: parsed == null ? null : {'locator': parsed['locator']},
        limit: stage == 'availability' ? 128 : 163840,
      );
      final result = input == null
          ? TrustedAddAutoDiscovery.response(stage, r.status, r.body)
          : await TrustedAddAutoDiscovery.observe(
              stage,
              r.status,
              r.body,
              input,
              origin.origin,
              now!(),
            );
      trace.discovery(result.kind, result.code);
      return result;
      // log-hygiene: ignore AddAutoTrace.discovery emits the registered outcome and fixed error code; tests assert every classification and redaction.
    } on Object catch (error) {
      final result = error is TimeoutException
          ? const AddAutoDiscovery('timeout', 'delivery_unknown')
          : error is FormatException &&
                error.message == 'temporarily_unavailable'
          ? const AddAutoDiscovery(
              'transport_failure',
              'temporarily_unavailable',
            )
          : AddAutoDiscovery(
              'malformed',
              error is FormatException && error.message == 'limit_exceeded'
                  ? 'limit_exceeded'
                  : 'invalid_encoding',
            );
      trace.discovery(result.kind, result.code);
      return result;
    }
  }

  Future<bool> available() async {
    if (!enabled) return false;
    final result = await _discovery('availability');
    if (result.kind == 'available') return true;
    if (result.permitsLegacy) {
      throw AddAutoDiscoveryFallback(result.code!);
    }
    protocolFail(result.code!);
  }

  /// Only discovery returns the typed fallback signal; selected work's
  /// ticket/status/evidence errors can never acquire this interpretation.
  Future<AddAutoDiscovery> discover(String input, int Function() now) async {
    if (!enabled) protocolFail('upgrade_required');
    return _discovery('fetch', input: input, now: now);
  }

  /// Pending/timeout/disconnect leaves the saved packet and selection intact.
  /// Exact pending retries remain legal with the creation switch OFF.
  Future<Map<String, dynamic>> ticket(
    Map<String, dynamic> packet, {
    int waitMs = 25000,
  }) => traceAddAuto(AddAutoOperation.ticket, AddAutoSide.joiner, () async {
    TrustedAddAuto.checkPacket(packet, 'request');
    requireInteger(waitMs);
    if (waitMs > 25000) protocolFail('invalid_shape');
    final b = _success(
      await _request(
        '/e2e/v7/add-auto/ticket/wait',
        body: {'packet': packet, 'wait_ms': waitMs},
        limit: 81920,
        waitMs: waitMs,
      ),
    );
    TrustedAddAutoAdapter.checkHttpBody(
      b['type'] == 'add_auto_packet_terminal'
          ? 'terminal_result'
          : b['pending'] == true
          ? 'ticket_pending'
          : 'ticket_result',
      b,
    );
    if (b['packet'] != null &&
        canonicalString(b['packet']['header']) !=
            canonicalString(packet['header'])) {
      protocolFail('scope_mismatch');
    }
    return b;
  }, phase: AddAutoPhase.httpWait);

  /// One waiter per socket. Closing after each observation avoids retaining a
  /// public idle slot. HTTP recovery reuses the exact protected packet and must
  /// acquire another attempt from the same durable group allowance.
  Future<Map<String, dynamic>> waitTicket(
    Map<String, dynamic> packet, {
    required Future<bool> Function() admitRetry,
    int waitMs = 25000,
  }) async {
    TrustedAddAuto.checkPacket(packet, 'request');
    final trace = AddAutoTrace(AddAutoOperation.ticket, AddAutoSide.joiner);
    AddAutoReadSocket? socket;
    try {
      final wait = {
        'type': 'add_auto_ticket_wait',
        'packet': packet,
        'wait_ms': waitMs,
      };
      TrustedAddAutoAdapter.checkFrame(wait);
      socket = await socketConnect(
        origin.replace(scheme: 'wss', path: '/e2e/v7/add-auto/ticket/read'),
      );
      socket.send(wait);
      final reply = await bounded(
        socket.next(),
        within: Duration(milliseconds: waitMs + 5000),
        onTimeout: LogEvents.addAutoTicketTimedOut,
      );
      if (reply['type'] == 'error') {
        TrustedAddAutoAdapter.checkFrame(reply);
        protocolFail(reply['code']);
      }
      TrustedAddAutoAdapter.checkHttpBody(
        reply['type'] == 'add_auto_packet_terminal'
            ? 'terminal_result'
            : reply['pending'] == true
            ? 'ticket_pending'
            : 'ticket_result',
        reply,
      );
      if (reply['packet'] != null &&
          canonicalString(reply['packet']['header']) !=
              canonicalString(packet['header'])) {
        protocolFail('scope_mismatch');
      }
      trace.finish();
      return reply;
    } on Object catch (error) {
      trace.failed(error);
      // A malformed/authentication response cannot be hidden as discovery or
      // replaced with r6. Only the selected packet's read transport changes.
      if (error is FormatException &&
          ![
            'quota_exceeded',
            'temporarily_unavailable',
            'unavailable',
            'delivery_unknown',
            'request_in_flight',
          ].contains(error.message)) {
        rethrow;
      }
    } finally {
      await socket?.close();
    }
    if (!await admitRetry()) protocolFail('quota_exceeded');
    return ticket(packet, waitMs: waitMs);
  }

  /// Negative-only exact packet submission, saved before private-key erasure.
  Future<Map<String, dynamic>> withdraw(Map<String, dynamic> request) =>
      _trace(AddAutoOperation.cancel, () async {
        exact(request, ['packet', 'signature']);
        TrustedAddAuto.checkPacket(protocolMap(request['packet']), 'request');
        requireHex(request['signature'], 64);
        final socket = await socketConnect(
          origin.replace(scheme: 'wss', path: '/e2e/v7/add-auto/ticket/read'),
        );
        try {
          socket.send({
            'type': 'add_auto_packet_withdraw',
            ...request,
            'wait_ms': 0,
          });
          final result = await bounded(
            socket.next(),
            within: const Duration(seconds: 5),
            onTimeout: LogEvents.addAutoReadTimedOut,
          );
          if (result['type'] == 'error') {
            TrustedAddAutoAdapter.checkFrame(result);
            protocolFail(result['code']);
          }
          TrustedAddAutoAdapter.checkHttpBody(
            result['pending'] == true ? 'ticket_pending' : 'terminal_result',
            result,
          );
          return result;
        } finally {
          await socket.close();
        }
      });

  /// Independent read: never admits a packet or spends a ticket attempt.
  Future<Map<String, dynamic>> terminal(
    Map<String, dynamic> packet, {
    int waitMs = 0,
  }) => _trace(AddAutoOperation.read, () async {
    final body = {'packet': packet, 'wait_ms': waitMs};
    TrustedAddAutoAdapter.checkHttpBody('terminal_wait', body);
    final result = _success(
      await _request(
        '/e2e/v7/add-auto/ticket/terminal',
        body: body,
        limit: 4096,
        waitMs: waitMs,
      ),
    );
    TrustedAddAutoAdapter.checkHttpBody(
      result['pending'] == true ? 'ticket_pending' : 'terminal_result',
      result,
    );
    return result;
  });

  Future<Map<String, dynamic>> evidence(
    String binding,
    Map<String, dynamic> request, {
    bool survivor = false,
    int waitMs = 0,
  }) => _trace(AddAutoOperation.read, () async {
    requireBinding(binding);
    final fetch = {
      'type': 'add_auto_evidence_fetch',
      'request': request,
      'wait_ms': waitMs,
    };
    TrustedAddAutoAdapter.checkFrame(fetch);
    final result = _success(
      await _request(
        '/e2e/v7/add-auto/${survivor ? 'evidence' : 'status'}?binding=$binding',
        body: fetch,
        limit: 270000,
        waitMs: waitMs,
      ),
    );
    TrustedAddAutoAdapter.checkFrame(result);
    if (!{
          'add_auto_read_pending',
          'add_auto_evidence_result',
        }.contains(result['type']) ||
        result['request_id'] != request['body']['request_id']) {
      protocolFail('receipt_mismatch');
    }
    return result;
  });
}
