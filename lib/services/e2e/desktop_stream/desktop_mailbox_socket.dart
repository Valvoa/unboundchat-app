// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';

import '../../../core/async/bounded.dart';
import '../../../core/errors/exceptions.dart';
import '../../hermes/hermes_e2e_gateway_store.dart';
import '../../hermes/hermes_e2e_mailbox.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../protocol/protocol.dart';
import '../protocol/mailbox_auth.dart';

/// A separate socket with one bounded reply. No chat/pair/blob API or retry
/// queue is attached. A caller sends again only after draining the exact reply.
final class DesktopMailboxSocket implements HermesMailboxSession {
  @visibleForTesting
  DesktopMailboxSocket.fromSocket(this._socket) {
    _subscription = _socket.listen(
      _accept,
      onError: _reportSocketFailure,
      onDone: () => _fail(StateError('desktop_link_lost')),
    );
  }
  final WebSocket _socket;
  late final StreamSubscription<dynamic> _subscription;
  Map<String, dynamic>? _frame;
  Completer<Map<String, dynamic>>? _waiting;
  bool _closed = false;
  bool _outstanding = false;

  static Future<DesktopMailboxSocket> connect({
    required String url,
    required String binding,
    required String endpoint,
    required Future<Signature> Function(List<int>) sign,
    required int epoch,
    required String routing,
    String? pairId,
    int Function()? now,
  }) async {
    if (pairId != null || !['embedded', 'hosted'].contains(routing)) {
      protocolFail('unsupported_operation');
    }
    final uri = validateHermesMailboxUrl(url);
    requireBinding(binding);
    requireHex(endpoint, 16);
    requireInteger(epoch, 1);
    final route = {'binding': binding, 'endpoint': endpoint};
    final target = routing == 'hosted'
        ? uri.replace(queryParameters: route)
        : uri;
    final http = HttpClient();
    var retired = false;
    late final WebSocket socket;
    try {
      socket = await bounded(
        WebSocket.connect(
          target.toString(),
          customClient: http,
          headers: routing == 'embedded'
              ? {
                  'Unbound-Route': base64Url
                      .encode(canonical(route))
                      .replaceAll('=', ''),
                }
              : null,
        ).then((connected) {
          // Timeout does not cancel a Future. An upgrade may already have
          // detached its socket from HTTP when forced cancellation arrives.
          if (retired) {
            runDetachedAction(
              event: LogEvents.agentDesktopOperationFailed,
              fields: {
                'operation': LogValue.token('live_cleanup'),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.desktopOperationFailed,
                ),
              },
              action: () async {
                await connected.close();
              },
            );
          }
          return connected;
        }),
        within: const Duration(seconds: 15),
        onTimeout: LogEvents.agentDesktopOperationTimedOut,
      );
    } finally {
      retired = true;
      // An upgraded socket is detached; the wrapper owns it from here on.
      http.close(force: true);
    }
    final client = DesktopMailboxSocket.fromSocket(socket);
    final clock = now ?? () => DateTime.now().millisecondsSinceEpoch;
    try {
      final challenge = await client.next();
      exact(challenge, ['type', 'body']);
      if (challenge['type'] != 'challenge') protocolFail('unauthenticated');
      final body = protocolMap(challenge['body']);
      final proof = await hermesDeviceKeyAuth(
        body,
        origin: uri.replace(scheme: 'https', path: '').toString(),
        binding: binding,
        endpoint: endpoint,
        sign: sign,
        now: clock(),
      );
      final authClock = MailboxAuthClock(
        body['issued'] as int,
        body['expires'] as int,
      );
      client.send(proof);
      final auth = await client.next();
      exact(auth, ['type', 'session', 'expires']);
      requireHex(auth['session'], 32);
      requireInteger(auth['expires']);
      if (auth['type'] != 'authenticated') {
        throw MailboxAuthException('invalid_shape');
      }
      authClock.sessionDeadline(auth['expires'] as int);
      return client;
    } catch (error) {
      client._fail(error);
      await client.close();
      rethrow;
    }
  }

  void _accept(dynamic raw) {
    if (_closed) return;
    try {
      if (raw is! String || raw.length > 600000 || _frame != null) {
        protocolFail('limit_exceeded');
      }
      final frame = protocolMap(
        parseCanonical(protocolText(raw), maxBytes: 600000),
      );
      final waiter = _waiting;
      if (waiter == null) {
        _frame = frame;
      } else {
        _waiting = null;
        _outstanding = false;
        waiter.complete(frame);
      }
    }
    // log-hygiene: ignore _fail emits agent.desktop_operation.failed/timed_out.
    catch (error) {
      _fail(error);
    }
  }

  void _fail(Object error) {
    if (_closed) return;
    _reportSocketFailure(error);
  }

  void _reportSocketFailure(Object error) {
    AppLogger.instance.event(
      error is TimeoutException
          ? LogEvents.agentDesktopOperationTimedOut
          : LogEvents.agentDesktopOperationFailed,
      error: error,
      releaseVisible: true,
      fields: {
        'operation': LogValue.token('live_socket'),
        if (error is MailboxAuthException) ...{
          'reason': LogValue.token(error.reason),
          'errorRuntimeType': LogValue.errorType(error),
        },
        'errorCode': LogValue.errorCode(
          error is LoggableError
              ? error.errorCode
              : error is TimeoutException
              ? AppErrorCode.desktopOperationTimedOut
              : AppErrorCode.desktopOperationFailed,
        ),
      },
    );
    if (_closed) return;
    _closed = true;
    _frame = null;
    final waiting = _waiting;
    _waiting = null;
    waiting?.completeError(
      error is TimeoutException ? error : StateError('desktop_link_lost'),
    );
    runDetachedAction(
      event: LogEvents.agentDesktopOperationFailed,
      fields: {
        'operation': LogValue.token('live_cleanup'),
        'errorCode': LogValue.errorCode(AppErrorCode.desktopOperationFailed),
      },
      action: () async {
        await _socket.close();
      },
    );
  }

  @override
  void send(Map<String, dynamic> frame) {
    if (_closed || _outstanding) throw StateError('desktop_socket_busy');
    if (![
      'auth',
      'live_open',
      'live_pull',
      'live_send',
    ].contains(frame['type'])) {
      protocolFail('unsupported_operation');
    }
    final data = canonicalString(frame);
    if (data.length > 600000) protocolFail('limit_exceeded');
    _outstanding = true;
    _socket.add(data);
  }

  @override
  Future<Map<String, dynamic>> next() async {
    if (_closed) throw StateError('desktop_retired');
    if (_frame != null) {
      final frame = _frame!;
      _frame = null;
      _outstanding = false;
      return frame;
    }
    if (_waiting != null) throw StateError('desktop_socket_busy');
    final waiting = _waiting = Completer<Map<String, dynamic>>();
    try {
      return await bounded(
        waiting.future,
        within: const Duration(seconds: 15),
        onTimeout: LogEvents.agentDesktopOperationTimedOut,
      );
    } catch (error) {
      _fail(error);
      rethrow;
    }
  }

  @override
  Future<void> publish(List<int> envelope) async =>
      throw UnsupportedError('desktop_live_only');
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async => throw UnsupportedError('desktop_live_only');
  @override
  Future<void> close() async {
    if (!_closed) {
      _closed = true;
      _frame = null;
      _waiting?.completeError(StateError('desktop_retired'));
      _waiting = null;
    }
    await _subscription.cancel();
    await bounded(
      _socket.close(),
      within: const Duration(seconds: 5),
      onTimeout: LogEvents.agentDesktopOperationTimedOut,
    );
  }
}
