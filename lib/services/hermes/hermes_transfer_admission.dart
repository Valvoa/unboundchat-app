// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../features/hermes/hermes_messenger.dart';

final _transferAttemptZone = Object();

/// One original send lifetime, rechecked at physical dispatch.
final class HermesTransferAttempt {
  const HermesTransferAttempt({
    required this.gatewayId,
    required this.verify,
    required this.verifyCurrent,
  });
  final String gatewayId;
  final Future<void> Function() verify;
  final void Function() verifyCurrent;
}

Future<T> withHermesTransferAttempt<T>(
  HermesTransferAttempt attempt,
  Future<T> Function() action,
) => runZoned(action, zoneValues: {_transferAttemptZone: attempt});

const _transferIntentKey = 'unbound.hermes.transfer.intent';

final class _TransferDispatchIntent {
  const _TransferDispatchIntent(this.method, this.uri);
  final String method;
  final Uri uri;
}

final class _IncomingReceiptDispatchIntent {
  _IncomingReceiptDispatchIntent(this.uri, this.cancelToken);
  final Uri uri;
  final CancelToken? cancelToken;
  Completer<void>? _dispatchSettled;
  _IncomingRawResponse? _response;
  Future<void>? _closeWork;
  bool _closing = false;

  Future<ResponseBody> dispatch(
    HttpClientAdapter delegate,
    RequestOptions options,
    Future<void>? cancel,
  ) async {
    if (_closing || _dispatchSettled != null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.gatewayEpochMismatch,
      );
    }
    final settled = _dispatchSettled = Completer<void>();
    try {
      final response = await delegate.fetch(options, null, cancel);
      final owner = _response = _IncomingRawResponse(response.stream);
      response.stream = owner.stream;
      if (_closing || (cancelToken?.isCancelled ?? false)) {
        await owner.close();
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
      return response;
    } finally {
      settled.complete();
    }
  }

  Future<void> close() => _closeWork ??= _close();
  Future<void> _close() async {
    _closing = true;
    await _dispatchSettled?.future;
    await _response?.close();
  }
}

// Dio's response controller does not join cancellation of its original source.
// Own that exact source before Dio replaces ResponseBody.stream. This joins
// local StreamSubscription cleanup, not acknowledgement of a remote TCP FIN.
final class _IncomingRawResponse {
  _IncomingRawResponse(this._source) {
    _controller = StreamController<Uint8List>(
      onListen: _listen,
      onPause: () => _subscription?.pause(),
      onResume: () => _subscription?.resume(),
      // Dio ignores this notification's cancellation Future. Its wrapper may
      // retire, but the original failed close stays cached for the explicit
      // response owner join, which propagates it and retains HTTP debt.
      onCancel: () => close().then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.syncHermesSessionTimedOut
                : LogEvents.syncHermesSessionDegraded,
            fields: asyncFailureFields(
              error,
              source: 'hermes_transfer_admission',
              operation: 'initialize',
              category: 'sync',
            ),
          );

          _closeFailure = error;
        },
      ),
    );
  }
  final Stream<Uint8List> _source;
  late final StreamController<Uint8List> _controller;
  StreamSubscription<Uint8List>? _subscription;
  Future<void>? _closeWork;
  Object? _closeFailure;
  bool _closing = false;
  Stream<Uint8List> get stream => _controller.stream;

  void _listen() {
    if (_subscription != null) return;
    _subscription = _source.listen(
      (chunk) {
        if (!_closing) _controller.add(chunk);
      },
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.syncHermesSessionTimedOut
              : LogEvents.syncHermesSessionDegraded,
          fields: asyncFailureFields(
            error,
            source: 'hermes_transfer_admission',
            operation: 'listen',
            category: 'sync',
          ),
        );

        if (!_closing) _controller.addError(error, stack);
      },
      onDone: () {
        if (!_controller.isClosed) unawaited(_controller.close());
      },
    );
  }

  Future<void> close() =>
      _closeFailure == null ? (_closeWork ??= _close()) : _closeWork!;
  Future<void> _close() async {
    _closing = true;
    _listen();
    await _subscription!.cancel();
    if (!_controller.isClosed) unawaited(_controller.close());
  }
}

/// Join only the private original incoming intent's actual response source.
/// An unknown native cancellation remains a failed owner; retries cannot erase it.
Future<void> closeHermesIncomingMediaResponse(
  Map<String, Object?> extras,
) async {
  final intent = extras[_transferIntentKey];
  if (intent is _IncomingReceiptDispatchIntent) await intent.close();
}

bool _isIncomingReceiptRequest(RequestOptions options) {
  final full = options.uri.pathSegments;
  if (options.method.toUpperCase() != 'GET' || full.length < 6) return false;
  final tail = full.sublist(full.length - 6);
  return tail[0] == 'v1' &&
      tail[1] == 'relay' &&
      tail[2] == 'gateways' &&
      tail[3].isNotEmpty &&
      tail[4] == 'media' &&
      tail[5].isNotEmpty;
}

/// Captured before any Dio interceptor can rewrite the request.
Map<String, Object?> hermesTransferDispatchIntent(
  String method,
  Uri uri,
  Object? data, {
  CancelToken? cancelToken,
}) {
  final options = RequestOptions(
    path: uri.toString(),
    method: method,
    data: data,
  );
  if (_isIncomingReceiptRequest(options)) {
    return {
      _transferIntentKey: _IncomingReceiptDispatchIntent(uri, cancelToken),
    };
  }
  return _isHermesContentRequest(options)
      ? {_transferIntentKey: _TransferDispatchIntent(method.toUpperCase(), uri)}
      : const {};
}

bool _isHermesContentRequest(RequestOptions options) {
  final method = options.method.toUpperCase();
  final full = options.uri.pathSegments;
  if (method != 'POST' || full.length < 5) return false;
  final segments = full.sublist(full.length - 5);
  if (segments[0] != 'v1' ||
      segments[1] != 'relay' ||
      segments[2] != 'gateways') {
    return false;
  }
  if (segments[4] == 'media') return true;
  if (segments[4] == 'messages') return true;
  if (segments[4] != 'actions') return false;
  Object? body = options.data;
  if (body is String) {
    try {
      body = jsonDecode(body);
    } catch (error) {
      throw const HermesMessengerException(
        HermesMessengerFailure.gatewayEpochMismatch,
      );
    }
  }
  final uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  );
  final conversationScoped =
      options.uri.queryParameters['protocolVersion'] == '3';
  final safeStop =
      body is Map &&
      body.length == (conversationScoped ? 4 : 3) &&
      (!conversationScoped ||
          body['conversationId'] is String &&
              uuid.hasMatch(body['conversationId'] as String)) &&
      body['type'] == 'stop_run' &&
      body['channelId'] is String &&
      uuid.hasMatch(body['channelId'] as String) &&
      body['clientActionId'] is String &&
      uuid.hasMatch(body['clientActionId'] as String);
  return !safeStop;
}

/// Last Dart dispatch boundary, including retries and streamed media uploads.
/// Metadata/enrollment/history and non-content stop controls remain available.
final class HermesTransferHttpClientAdapter implements HttpClientAdapter {
  HermesTransferHttpClientAdapter({
    required this.delegate,
    required this.baseUri,
  });
  final HttpClientAdapter delegate;
  final Uri baseUri;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    // Drop obsolete defaults or interceptor headers from upgraded app sessions.
    options.headers.removeWhere(
      (name, _) => name.toLowerCase() == 'x-unbound-transfer-binding',
    );
    final original = options.extra[_transferIntentKey];
    if (original is _IncomingReceiptDispatchIntent ||
        (original is! _TransferDispatchIntent &&
            _isIncomingReceiptRequest(options))) {
      if (original is! _IncomingReceiptDispatchIntent ||
          options.uri != original.uri ||
          !_isIncomingReceiptRequest(options) ||
          !_hasOwnedOrigin(options.uri) ||
          !_hasOwnedPrefix(options.uri) ||
          requestStream != null ||
          options.data != null ||
          !identical(options.cancelToken, original.cancelToken) ||
          (options.cancelToken?.isCancelled ?? false)) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
      // Exact recipient authentication is enforced by the relay; this request
      // neither transfers app content to AI nor acquires an outgoing grant.
      options.followRedirects = false;
      return original.dispatch(delegate, options, cancelFuture);
    }
    if (original is _TransferDispatchIntent ||
        _isHermesContentRequest(options)) {
      if (original is _TransferDispatchIntent &&
          (options.uri != original.uri ||
              options.method.toUpperCase() != original.method)) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
      final value = Zone.current[_transferAttemptZone];
      if (value is! HermesTransferAttempt ||
          !_hasOwnedOrigin(options.uri) ||
          options.uri.pathSegments[options.uri.pathSegments.length -
                  (options.method.toUpperCase() == 'GET' ? 3 : 2)] !=
              value.gatewayId ||
          !_hasOwnedPrefix(options.uri)) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
      await value.verify();
      value.verifyCurrent();
      if (options.cancelToken?.isCancelled ?? false) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
      options.followRedirects = false;
      // No callback, token refresh or interceptor can run between this fence
      // and the owning adapter's dispatch. Media stream reads recheck too.
      final guarded = requestStream?.map((chunk) {
        value.verifyCurrent();
        if (options.cancelToken?.isCancelled ?? false) {
          throw const HermesMessengerException(
            HermesMessengerFailure.gatewayEpochMismatch,
          );
        }
        return chunk;
      });
      return delegate.fetch(options, guarded, cancelFuture);
    }
    return delegate.fetch(options, requestStream, cancelFuture);
  }

  bool _hasOwnedOrigin(Uri uri) =>
      uri.scheme == baseUri.scheme &&
      uri.host == baseUri.host &&
      uri.port == baseUri.port &&
      uri.userInfo.isEmpty &&
      uri.fragment.isEmpty;

  bool _hasOwnedPrefix(Uri uri) {
    final prefix = baseUri.pathSegments.toList(growable: true);
    while (prefix.isNotEmpty && prefix.last.isEmpty) {
      prefix.removeLast();
    }
    final actual = uri.pathSegments;
    return actual.length ==
            prefix.length +
                (uri.pathSegments.length >= 6 &&
                        uri.pathSegments[uri.pathSegments.length - 2] == 'media'
                    ? 6
                    : 5) &&
        List.generate(
          prefix.length,
          (index) => actual[index] == prefix[index],
        ).every((value) => value);
  }

  @override
  void close({bool force = false}) => delegate.close(force: force);
}
