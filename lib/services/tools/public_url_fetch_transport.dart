// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:convert';

import '../../core/errors/exceptions.dart';
import '../logging/log_fields.dart';
import '../agent/browser/browser_host_resolution.dart';

typedef PublicUrlSocketConnector =
    Future<Socket> Function(Uri uri, InternetAddress address, int port);

/// Performs one HTTP(S) request against a DNS answer that was validated and
/// then pinned to the socket connection. Redirect handling intentionally lives
/// with the caller so every hop must pass through a fresh resolution.
class PublicUrlFetchTransport {
  PublicUrlFetchTransport({
    BrowserHostLookup? lookup,
    PublicUrlSocketConnector? socketConnector,
    this.connectTimeout = const Duration(seconds: 10),
    this.receiveTimeout = const Duration(seconds: 15),
  }) : _lookup = lookup,
       _socketConnector = socketConnector;

  final BrowserHostLookup? _lookup;
  final PublicUrlSocketConnector? _socketConnector;
  final Duration connectTimeout;
  final Duration receiveTimeout;

  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) => _request(uri, cancellationSignal: cancellationSignal);

  /// Sends bounded anonymous JSON without caller-controlled headers or cookies.
  Future<PublicUrlFetchResponse> postJson(
    Uri uri, {
    required Map<String, Object?> payload,
    Future<void>? cancellationSignal,
  }) {
    final body = utf8.encode(jsonEncode(payload));
    if (body.length > 16 * 1024) {
      throw const PublicUrlFetchTransportException('request_too_large');
    }
    return _request(uri, body: body, cancellationSignal: cancellationSignal);
  }

  Future<PublicUrlFetchResponse> _request(
    Uri uri, {
    List<int>? body,
    Future<void>? cancellationSignal,
  }) async {
    if (!{'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment) {
      throw const PublicUrlFetchTransportException('invalid_public_url');
    }
    var cancelled = false;
    var stopRequested = false;
    Socket? connectedSocket;
    HttpClient? client;
    HttpClientRequest? activeRequest;
    final stopped = Completer<void>();
    final finished = Completer<void>();
    void cancel() {
      if (cancelled) return;
      cancelled = true;
      activeRequest?.abort(const PublicUrlFetchCancelled());
      connectedSocket?.destroy();
      client?.close(force: true);
      if (!stopped.isCompleted) stopped.complete();
    }

    if (cancellationSignal != null) {
      unawaited(
        Future.any([cancellationSignal, finished.future]).then((_) {
          if (!finished.isCompleted) {
            stopRequested = true;
            cancel();
          }
        }),
      );
    }
    Future<T> active<T>(Future<T> work) => cancellationSignal == null
        ? work
        : Future.any([
            work,
            stopped.future.then<T>(
              (_) => throw const PublicUrlFetchCancelled(),
            ),
          ]);
    try {
      // Observe an already-signalled Stop before starting DNS or network work.
      await active(Future<void>.value());
      final addresses = await active(
        resolvePublicBrowserHost(
          uri.host,
          lookup: _lookup,
          timeout: connectTimeout,
        ),
      );
      if (cancelled) throw const PublicUrlFetchCancelled();
      final ownedClient = HttpClient()
        ..connectionTimeout = connectTimeout
        ..findProxy = ((_) => 'DIRECT')
        ..connectionFactory = (target, proxyHost, proxyPort) async {
          if (proxyHost != null || proxyPort != null) {
            throw const PublicUrlFetchTransportException('proxy_not_allowed');
          }
          if (target.host.toLowerCase() != uri.host.toLowerCase() ||
              _effectivePort(target) != _effectivePort(uri)) {
            throw const PublicUrlFetchTransportException(
              'connection_target_mismatch',
            );
          }
          Future<Socket> connectSocket() async {
            final socket = await _connectToPinnedAddress(
              target,
              addresses,
              isCancelled: () => cancelled,
            );
            connectedSocket = socket;
            return socket;
          }

          return ConnectionTask.fromSocket(connectSocket(), cancel);
        };
      client = ownedClient;
      final request = await active(
        ownedClient
            .openUrl(body == null ? 'GET' : 'POST', uri)
            .timeout(connectTimeout),
      );
      activeRequest = request;
      if (cancelled) throw const PublicUrlFetchCancelled();
      request
        ..followRedirects = false
        ..persistentConnection = false;
      request.headers.set(HttpHeaders.userAgentHeader, 'UnboundChat/1.0');
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.headers.set(
          HttpHeaders.acceptHeader,
          'application/json, text/event-stream',
        );
        request.contentLength = body.length;
        request.add(body);
      }
      final response = await active(request.close().timeout(receiveTimeout));
      if (cancelled) throw const PublicUrlFetchCancelled();
      return PublicUrlFetchResponse(
        uri: uri,
        statusCode: response.statusCode,
        body: response,
        isBodyDecompressed:
            response.compressionState ==
            HttpClientResponseCompressionState.decompressed,
        headerReader: response.headers.value,
        close: () => ownedClient.close(force: true),
      );
    } catch (_) {
      cancel();
      if (stopRequested) throw const PublicUrlFetchCancelled();
      rethrow;
    } finally {
      if (!finished.isCompleted) finished.complete();
    }
  }

  Future<Socket> _connectToPinnedAddress(
    Uri uri,
    List<InternetAddress> addresses, {
    required bool Function() isCancelled,
  }) async {
    final port = _effectivePort(uri);
    Object? lastError;
    for (final address in addresses) {
      if (isCancelled()) {
        throw const SocketException('Connection attempt cancelled');
      }
      try {
        final connector = _socketConnector ?? _connectSocket;
        var attemptFinished = false;
        try {
          return await connector(uri, address, port)
              .then((socket) {
                if (attemptFinished || isCancelled()) {
                  socket.destroy();
                  throw const PublicUrlFetchCancelled();
                }
                return socket;
              })
              .timeout(connectTimeout);
        } finally {
          attemptFinished = true;
        }
      } catch (error) {
        lastError = error;
      }
    }
    if (lastError != null) throw lastError;
    throw const PublicUrlFetchTransportException('no_public_address');
  }

  int _effectivePort(Uri uri) {
    return uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
  }

  Future<Socket> _connectSocket(
    Uri uri,
    InternetAddress address,
    int port,
  ) async {
    final socket = await Socket.connect(address, port, timeout: connectTimeout);
    if (uri.scheme != 'https') return socket;
    try {
      return await SecureSocket.secure(
        socket,
        host: uri.host,
      ).timeout(connectTimeout);
    } catch (_) {
      socket.destroy();
      rethrow;
    }
  }
}

/// Streaming response returned after the transport pins a validated public
/// address. Callers must [close] it after consuming or rejecting the body.
class PublicUrlFetchResponse {
  PublicUrlFetchResponse({
    required this.uri,
    required this.statusCode,
    required this.body,
    this.isBodyDecompressed = false,
    required String? Function(String name) headerReader,
    required FutureOr<void> Function() close,
  }) : _headerReader = headerReader,
       _close = close;

  final Uri uri;
  final int statusCode;
  final Stream<List<int>> body;

  /// Content-Length describes compressed bytes when the client decoded gzip.
  final bool isBodyDecompressed;
  final String? Function(String name) _headerReader;
  final FutureOr<void> Function() _close;
  var _closed = false;

  String? header(String name) => _headerReader(name);

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _close();
  }
}

/// Signals a fail-closed violation of the pinned public-URL transport contract
/// without exposing request data in its bounded diagnostic code.
class PublicUrlFetchTransportException with LoggableError implements Exception {
  const PublicUrlFetchTransportException(this.code);

  final String code;

  @override
  String get errorCode => switch (code) {
    'proxy_not_allowed' => AppErrorCode.urlFetchProxyNotAllowed,
    'connection_target_mismatch' =>
      AppErrorCode.urlFetchConnectionTargetMismatch,
    'no_public_address' => AppErrorCode.urlFetchNoPublicAddress,
    _ => AppErrorCode.urlFetchTransportUnclassified,
  };

  @override
  Map<String, LogValue> get fields => {'transportCode': LogValue.token(code)};
}

/// A Stop signal retired a public fetch before it returned a response.
class PublicUrlFetchCancelled implements Exception {
  const PublicUrlFetchCancelled();
}
