// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// An ephemeral, IPv4-loopback-only transport into the existing PKCE owner.
/// Desktop browsers need no OS protocol activation to return to the requester.
/// This also avoids container dispatch and versioned Windows package paths.
final class SyncLoopbackAuthCallback {
  SyncLoopbackAuthCallback._(
    this._server, {
    required this.operationId,
    required this.callbackScheme,
    required Future<void> Function(Uri) onCallback,
    required void Function() onExpired,
    required void Function(Object) onFailure,
    required this.lifetime,
  }) : _onCallback = onCallback,
       _onFailure = onFailure,
       _onExpired = onExpired {
    final random = Random.secure();
    final state = List.generate(
      32,
      (_) => random.nextInt(256),
    ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
    redirect = Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: _server.port,
      path: '/auth-callback',
      queryParameters: {'state': state},
    );
    _expiry = Timer(lifetime, () {
      _logFailure('listener_wait', TimeoutException('Callback expired'));
      _onExpired();
      _closeDetached();
    });
    _subscription = _server.listen(
      _admit,
      onError: (Object error, StackTrace stack) {
        _logFailure('listener_stream', error);
        onFailure(error);
        _closeDetached();
      },
    );
    _logOk('listener_bound');
  }

  static Future<SyncLoopbackAuthCallback> bind({
    required int operationId,
    required String callbackScheme,
    required Duration lifetime,
    required Future<void> Function(Uri) onCallback,
    required void Function() onExpired,
    required void Function(Object) onFailure,
    @visibleForTesting Future<ServerSocket> Function()? bindServer,
  }) async {
    final clock = Stopwatch()..start();
    try {
      final server =
          await (bindServer?.call() ??
              ServerSocket.bind(InternetAddress.loopbackIPv4, 0, backlog: 8));
      return SyncLoopbackAuthCallback._(
        server,
        operationId: operationId,
        callbackScheme: callbackScheme,
        lifetime: lifetime,
        onCallback: onCallback,
        onExpired: onExpired,
        onFailure: onFailure,
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.syncAuthenticationFailed,
        fields: {
          'stage': LogValue.token('listener_bind'),
          'reason': LogValue.token('listener_bind_failed'),
          'operationId': LogValue.count(operationId),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.syncAuthListenerFailed),
          'elapsedMs': LogValue.elapsed(clock.elapsed),
        },
      );
      rethrow;
    }
  }

  final ServerSocket _server;
  final int operationId;
  final String callbackScheme;
  final Duration lifetime;
  final Future<void> Function(Uri) _onCallback;
  final void Function() _onExpired;
  final void Function(Object) _onFailure;
  final _clock = Stopwatch()..start();
  late final Uri redirect;
  late final Timer _expiry;
  late final StreamSubscription<Socket> _subscription;
  Future<void>? _closing;
  bool _spent = false;
  static const _maxConnections = 8;
  static const _maxRequestLine = 8192;
  static const _maxHeaders = 16384;
  static const _headerDeadline = Duration(seconds: 2);
  final _connections = <Socket, Timer>{};

  // HttpServer exposes a request only after its unbounded-for-this-flow header
  // parser finishes. Admit and bound raw sockets before decoding any URI.
  void _admit(Socket socket) {
    if (_closing != null || _spent || _connections.length >= _maxConnections) {
      _logBlocked('listener_admission');
      socket.destroy();
      return;
    }
    final timer = Timer(_headerDeadline, () {
      _logFailure(
        'listener_headers',
        TimeoutException('Header receipt expired'),
      );
      _retire(socket);
    });
    _connections[socket] = timer;
    final bytes = <int>[];
    var receiving = true;
    var lineComplete = false;
    var requestLineLength = 0;
    socket.listen(
      (chunk) {
        if (!receiving || !_connections.containsKey(socket)) return;
        // Stop retaining bytes at the limit, including in a single large read.
        for (final byte in chunk) {
          bytes.add(byte);
          if (!lineComplete) {
            requestLineLength++;
            if (byte == 10 &&
                bytes.length >= 2 &&
                bytes[bytes.length - 2] == 13) {
              lineComplete = true;
            }
            if (requestLineLength > _maxRequestLine) {
              _logBlocked('listener_request_line');
              _retire(socket);
              return;
            }
          }
          if (bytes.length > _maxHeaders) {
            _logBlocked('listener_headers');
            _retire(socket);
            return;
          }
          final length = bytes.length;
          if (length >= 4 &&
              bytes[length - 4] == 13 &&
              bytes[length - 3] == 10 &&
              bytes[length - 2] == 13 &&
              byte == 10) {
            receiving = false;
            timer.cancel();
            unawaited(_receive(socket, bytes));
            return;
          }
        }
      },
      onDone: () => _retire(socket),
      onError: (Object error, StackTrace stack) {
        _logFailure('listener_connection', error);
        _retire(socket);
      },
    );
  }

  void _retire(Socket socket) {
    _connections.remove(socket)?.cancel();
    socket.destroy();
  }

  Future<void> _receive(Socket socket, List<int> bytes) async {
    var accepted = false;
    try {
      final header = ascii.decode(bytes);
      final lines = header.split('\r\n');
      final first = lines.first.split(' ');
      final headers = <String, String>{};
      var validHeaders = true;
      for (final line in lines.skip(1).take(lines.length - 3)) {
        final colon = line.indexOf(':');
        if (colon <= 0 ||
            !RegExp(
              r"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$",
            ).hasMatch(line.substring(0, colon))) {
          validHeaders = false;
          break;
        }
        final name = line.substring(0, colon).toLowerCase();
        final value = line.substring(colon + 1).trim();
        if (headers.containsKey(name) ||
            value.codeUnits.any((b) => b < 32 || b == 127)) {
          validHeaders = false;
          break;
        }
        headers[name] = value;
      }
      if (!validHeaders ||
          first.length != 3 ||
          first.first != 'GET' ||
          !const {'HTTP/1.0', 'HTTP/1.1'}.contains(first.last) ||
          !first[1].startsWith('/') ||
          first[1].startsWith('//') ||
          headers['host'] != redirect.authority ||
          headers.containsKey('transfer-encoding') ||
          (headers['content-length'] != null &&
              headers['content-length'] != '0')) {
        _logBlocked('listener_request');
        await _respond(socket, false);
        return;
      }
      final uri = Uri.parse(first[1]);
      final parameters = uri.queryParametersAll;
      final code = parameters['code']?.singleOrNull;
      final error = parameters['error']?.singleOrNull;
      final validCode =
          code != null &&
          code.length <= 4096 &&
          RegExp(r'^[A-Za-z0-9._~-]+$').hasMatch(code);
      final validError =
          error != null &&
          error.isNotEmpty &&
          error.length <= 1024 &&
          (parameters['error_code']?.singleOrNull?.length ?? 0) <= 1024;
      accepted =
          !_spent &&
          _closing == null &&
          _clock.elapsed < lifetime &&
          uri.path == '/auth-callback' &&
          !uri.hasFragment &&
          uri.toString().length <= 8192 &&
          socket.remoteAddress.address == '127.0.0.1' &&
          parameters['state']?.singleOrNull ==
              redirect.queryParameters['state'] &&
          parameters.values.every(
            (values) =>
                values.length == 1 &&
                values.single.length <= 4096 &&
                !values.single.codeUnits.any(
                  (unit) => unit < 32 || unit >= 127 && unit <= 159,
                ),
          ) &&
          (validCode && parameters.length == 2 ||
              validError &&
                  code == null &&
                  parameters.keys.every(
                    (key) => const {
                      'state',
                      'error',
                      'error_code',
                      'error_description',
                    }.contains(key),
                  ));
      if (accepted) {
        _spent = true;
        _expiry.cancel();
        _logOk('listener_received');
        final callback = Uri(
          scheme: callbackScheme,
          host: 'auth-callback',
          queryParameters: {
            for (final entry in parameters.entries)
              if (entry.key != 'state') entry.key: entry.value.single,
          },
        );
        // The PKCE owner joins the actual exchange. Socket retirement must not
        // wait on the exchange's account lease or on a facade reconstruction.
        unawaited(
          Future<void>.sync(() => _onCallback(callback)).catchError((
            Object error,
          ) {
            _logFailure('listener_delivery', error);
            _onFailure(error);
          }),
        );
      } else {
        _logBlocked('listener_request');
      }
      await _respond(socket, accepted);
      // log-hygiene: ignore _logFailure emits the stable code and duration.
    } catch (error) {
      _logFailure('listener_request', error);
      if (!accepted && error is FormatException) {
        await _respond(socket, false).catchError((Object responseError) {
          _logFailure('listener_response', responseError);
        });
      }
    } finally {
      _retire(socket);
      if (accepted) await close();
    }
  }

  Future<void> _respond(Socket socket, bool accepted) async {
    final body = accepted ? 'Continue in UnboundChat' : '';
    socket.write(
      'HTTP/1.1 ${accepted ? '200 OK' : '400 Bad Request'}\r\n'
      'Content-Type: text/plain; charset=utf-8\r\n'
      'Content-Length: ${ascii.encode(body).length}\r\n'
      'Connection: close\r\n'
      'Cache-Control: no-store\r\n'
      'Referrer-Policy: no-referrer\r\n'
      "Content-Security-Policy: default-src 'none'\r\n\r\n"
      '$body',
    );
    await bounded(
      socket.flush(),
      within: const Duration(seconds: 2),
      onTimeout: LogEvents.syncAuthenticationTimedOut,
      fields: {
        'stage': LogValue.token('listener_response'),
        'operationId': LogValue.count(operationId),
        'errorCode': LogValue.errorCode(AppErrorCode.syncAuthListenerFailed),
      },
    );
  }

  void _logBlocked(String stage) => AppLogger.instance.event(
    LogEvents.syncAuthenticationBlocked,
    fields: {
      'stage': LogValue.token(stage),
      'reason': LogValue.token('callback_rejected'),
      'operationId': LogValue.count(operationId),
      'errorRuntimeType': LogValue.errorType(
        const FormatException('Callback refused'),
      ),
      'errorCode': LogValue.errorCode(AppErrorCode.syncAuthCallbackRejected),
      'elapsedMs': LogValue.elapsed(_clock.elapsed),
    },
  );

  void _closeDetached() => unawaited(
    close().catchError((Object error) {
      _logFailure('listener_close', error);
    }),
  );

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _expiry.cancel();
    try {
      for (final socket in _connections.keys.toList()) {
        _retire(socket);
      }
      await _server.close();
      await _subscription.cancel();
      _logOk('listener_closed');
    } catch (error) {
      _logFailure('listener_close', error);
      rethrow;
    }
  }

  void _logOk(String stage) => AppLogger.instance.event(
    LogEvents.syncAuthenticationOk,
    fields: {
      'stage': LogValue.token(stage),
      'operationId': LogValue.count(operationId),
      'elapsedMs': LogValue.elapsed(_clock.elapsed),
    },
  );

  void _logFailure(String stage, Object error) => AppLogger.instance.event(
    error is TimeoutException
        ? LogEvents.syncAuthenticationTimedOut
        : LogEvents.syncAuthenticationFailed,
    fields: {
      'stage': LogValue.token(stage),
      'reason': LogValue.token(
        error is TimeoutException
            ? 'callback_deadline_exceeded'
            : 'callback_listener_failed',
      ),
      'operationId': LogValue.count(operationId),
      'errorRuntimeType': LogValue.errorType(error),
      'errorCode': LogValue.errorCode(
        error is TimeoutException
            ? AppErrorCode.syncAuthCallbackTimedOut
            : AppErrorCode.syncAuthListenerFailed,
      ),
      'elapsedMs': LogValue.elapsed(_clock.elapsed),
    },
  );
}
