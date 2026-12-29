// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';

import '../../core/async/bounded.dart';
import '../../core/utils/log_ref.dart';
import '../../core/errors/exceptions.dart';
import '../../core/config/backend_build_profile.dart';
import '../cloud/cloud_grant_headers.dart';
import '../cloud/cloud_grant_runtime.dart';
import '../logging/log_fields.dart';
import '../e2e/protocol/protocol.dart';
import '../e2e/add_code_refresh.dart';
import '../e2e/protocol/mailbox_auth.dart';
import '../logging/log_events.dart';
import '../logging/app_logger.dart';
import 'hermes_e2e_gateway_store.dart';
import 'hermes_e2e_transport.dart';
import 'hermes_relay_client.dart' show parseHermesRelayTransportRetryAfter;

/// The relay answered one file piece with HTTP 429. Only that piece's HTTPS
/// request was refused: the mailbox socket, its session and the file's
/// reservation are untouched, so the transfer waits instead of failing.
final class HermesBlobRateLimited with LoggableError implements Exception {
  const HermesBlobRateLimited({this.retryAfter, this.parked = false});

  /// The relay's valid `Retry-After`; null when absent or unreadable.
  final Duration? retryAfter;

  /// Whether the upload's owner already parked its outbox row for the wait.
  final bool parked;

  /// The wait before the next attempt: never shorter than the relay asked,
  /// and never shorter than the caller's own retry [floor].
  Duration waitAtLeast(Duration floor) =>
      retryAfter != null && retryAfter! > floor ? retryAfter! : floor;

  @override
  String get errorCode => AppErrorCode.providerRateLimited;
}

/// Whether the relay refused a piece for the session's piece cap: a JSON
/// object whose top-level `error` is `quota_exceeded`. A malformed body, any
/// other shape, or a body over 1 KiB is never that refusal.
Future<bool> _sessionPieceCap(HttpClientResponse response) async {
  final data = BytesBuilder();
  await for (final chunk in response) {
    if (data.length + chunk.length > 1024) return false;
    data.add(chunk);
  }
  try {
    final decoded = jsonDecode(utf8.decode(data.takeBytes()));
    return decoded is Map && decoded['error'] == 'quota_exceeded';
    // log-hygiene: ignore a malformed body is the typed 429 wait; bodies are never logged.
  } on FormatException {
    return false;
  }
}

/// Socket seam used by both foreground and independent-engine readers.
abstract interface class HermesMailboxSession implements HermesMailbox {
  void send(Map<String, dynamic> frame);
  Future<Map<String, dynamic>> next();
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  });
  Future<void> close();
}

/// Testable connection factory. TLS policy remains in the production adapter.
typedef HermesMailboxConnector =
    Future<HermesMailboxSession> Function({
      required String url,
      required String binding,
      required String endpoint,
      required Future<Signature> Function(List<int>) sign,
      required int epoch,
      required String routing,
      String? pairId,
      int Function()? now,
    });

/// Supplies the current partition's Auth bearer for one hosted handshake.
typedef HermesMailboxAccountBearer = Future<String?> Function();

/// Adds account negotiation to the production connector while retaining the
/// existing connector seam used by embedded runtimes and injected adapters.
/// Only the socket that carries ordinary publication on an established
/// binding sets [offerPublishRefusal].
HermesMailboxConnector withHermesMailboxAccountProof(
  HermesMailboxConnector connector,
  HermesMailboxAccountBearer? accountBearer, {
  bool offerPublishRefusal = false,
}) {
  if (connector != HermesE2eMailbox.connect ||
      accountBearer == null && !offerPublishRefusal) {
    return connector;
  }
  return ({
    required url,
    required binding,
    required endpoint,
    required sign,
    required epoch,
    required routing,
    pairId,
    now,
  }) => HermesE2eMailbox.connect(
    url: url,
    binding: binding,
    endpoint: endpoint,
    sign: sign,
    epoch: epoch,
    routing: routing,
    pairId: pairId,
    now: now,
    accountBearer: accountBearer,
    offerPublishRefusal: offerPublishRefusal,
  );
}

/// TLS transport adapter. All content is already sealed before this boundary.
/// The embedded connector and hosted mailbox use distinct, explicit routing.
final class HermesE2eMailbox implements HermesMailboxSession {
  @visibleForTesting
  HermesE2eMailbox.fromSocket(
    this._socket,
    this.origin,
    this.binding,
    this.endpoint,
    this.sign,
    this.epoch,
    this._wallNow, {
    CloudGrantTokenSource? serviceGrant,
  }) : _serviceGrant = serviceGrant {
    _subscription = _socket.listen(
      _accept,
      onError: _reportSocketFailure,
      onDone: () {
        if (!_closed) {
          final code = _socket.closeCode;
          _reportSocketFailure(
            _authenticating && (code == 4401 || code == 4403)
                ? MailboxAuthException(_socket.closeReason, closeCode: code)
                : const SocketException('mailbox_closed'),
          );
        }
      },
    );
  }
  final WebSocket _socket;
  final Uri origin;
  final String binding, endpoint;
  final Future<Signature> Function(List<int>) sign;
  final int epoch;
  final int Function() _wallNow;
  MailboxAuthClock? _authClock;
  bool _authenticating = false;

  /// Uses relay time for proofs once the challenge has been checked.
  int now() => _authClock?.now ?? _wallNow();
  final CloudGrantTokenSource? _serviceGrant;
  final _frames = <Map<String, dynamic>>[];
  late final StreamSubscription<dynamic> _subscription;
  Completer<Map<String, dynamic>>? _waiting;
  bool _closed = false;
  Object? _failure;

  /// Runtime observation only; generic transport loss never retires authority.
  void Function(Object error)? onFailure;
  String? _session;
  int _expires = 0;
  bool _publishRefusal = false;

  /// Whether the relay names the envelope a stream conflict refused
  /// (`mailbox_publish_refusal_v1`). True only when this socket offered the
  /// extension and the relay's `authenticated` frame acknowledged it; every
  /// reconnect negotiates again. Otherwise framing stays legacy.
  bool get publishRefusal => _publishRefusal;

  /// Bootstrap uses the connector's separate routing adapter; QR secrets never
  /// enter either URL, headers or ordinary application envelopes.
  static Future<HermesE2eMailbox> connect({
    required String url,
    required String binding,
    required String endpoint,
    required Future<Signature> Function(List<int>) sign,
    required int epoch,
    required String routing,
    String? pairId,
    int Function()? now,
    CloudGrantTokenSource? serviceGrant,
    HermesMailboxAccountBearer? accountBearer,
    bool offerPublishRefusal = false,
    @visibleForTesting Uri? accountRelayOriginForTesting,
  }) async {
    final uri = validateHermesMailboxUrl(url);
    requireBinding(binding);
    requireHex(endpoint, 16);
    requireInteger(epoch, 1);
    if (!['embedded', 'hosted'].contains(routing)) {
      protocolFail('unsupported_operation');
    }
    if (pairId != null) {
      requireHex(pairId, 16);
    }
    final route = {
      'binding': binding,
      'endpoint': endpoint,
      'pair_id': ?pairId,
    };
    final target = routing == 'hosted'
        ? uri.replace(queryParameters: route)
        : uri;
    final cloudOrigin = BackendBuildProfile.selected.hermesRelayOrigin;
    final trusted =
        cloudOrigin != null &&
        cloudGrantDestinationAllowed(uri, Uri.parse(cloudOrigin));
    final grantSource = routing == 'hosted' && (serviceGrant != null || trusted)
        ? serviceGrant ?? readCachedCloudGrant
        : null;
    final accountOrigin =
        accountRelayOriginForTesting ??
        (cloudOrigin == null ? null : Uri.parse(cloudOrigin));
    final offerAccountProof =
        accountBearer != null &&
        accountOrigin != null &&
        routing == 'hosted' &&
        pairId == null &&
        uri.path == '/e2e/v1' &&
        cloudGrantDestinationAllowed(uri, accountOrigin);
    // Bootstrap sockets and embedded routes never negotiate named refusals.
    final offerRefusal =
        offerPublishRefusal &&
        routing == 'hosted' &&
        pairId == null &&
        uri.path == '/e2e/v1';
    final grantHeaders = await cloudGrantHeaders(grantSource);
    final httpClient = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    final WebSocket socket;
    try {
      socket = await ownConnection(
        WebSocket.connect(
          target.toString(),
          customClient: offerAccountProof
              ? _MailboxAccountUpgradeClient(httpClient)
              : httpClient,
          headers: {
            ...grantHeaders,
            if (offerAccountProof) 'Unbound-Account-Proof': '1',
            if (offerRefusal) 'Unbound-Publish-Refusal': '1',
            if (routing == 'embedded')
              'Unbound-Route': base64Url
                  .encode(canonical(route))
                  .replaceAll('=', ''),
          },
        ),
      );
    } finally {
      // Abort an unfinished upgrade on timeout. Upgraded sockets are detached
      // from HttpClient and belong either to the session or late-result cleanup.
      httpClient.close(force: true);
    }
    final client = HermesE2eMailbox.fromSocket(
      socket,
      uri.replace(scheme: 'https', path: ''),
      binding,
      endpoint,
      sign,
      epoch,
      now ?? (() => DateTime.now().millisecondsSinceEpoch),
      serviceGrant: grantSource,
    );
    if (pairId != null) {
      return client;
    }
    client._authenticating = true;
    try {
      final challenge = await client.next();
      final useAccountProof =
          offerAccountProof && challenge['account_proof'] == 1;
      exact(challenge, ['type', 'body', if (useAccountProof) 'account_proof']);
      if (challenge['type'] != 'challenge') {
        protocolFail('unauthenticated');
      }
      final proof = await hermesDeviceKeyAuth(
        protocolMap(challenge['body']),
        origin: client.origin.toString(),
        binding: binding,
        endpoint: endpoint,
        sign: sign,
        now: client.now(),
      );
      final body = protocolMap(challenge['body']);
      client._authClock = MailboxAuthClock(
        body['issued'] as int,
        body['expires'] as int,
      );
      await client._sendAuthenticationProof(
        proof,
        useAccountProof ? accountBearer : null,
      );
      client._authenticated(await client.next(), offeredRefusal: offerRefusal);
      return client;
    } on Object {
      await client.close();
      rethrow;
    }
  }

  /// Accepts the canonical `authenticated` frame. Named refusals count only
  /// when this socket offered them and the relay acknowledged the offer.
  void _authenticated(
    Map<String, dynamic> auth, {
    required bool offeredRefusal,
  }) {
    final publishRefusal = offeredRefusal && auth['publish_refusal'] == 1;
    exact(auth, [
      'type',
      'session',
      'expires',
      if (publishRefusal) 'publish_refusal',
    ]);
    requireHex(auth['session'], 32);
    requireInteger(auth['expires']);
    if (auth['type'] != 'authenticated') {
      throw MailboxAuthException('invalid_shape');
    }
    _session = auth['session'] as String;
    _expires = _authClock!.sessionDeadline(auth['expires'] as int);
    _publishRefusal = publishRefusal;
    _authenticating = false;
  }

  Future<void> _sendAuthenticationProof(
    Map<String, dynamic> proof,
    HermesMailboxAccountBearer? read,
  ) async {
    if (read != null) {
      final String? bearer;
      try {
        bearer = await read();
      } on Object {
        // Pairing/runtime report this sanitized refusal at their connect boundary.
        throw MailboxAuthException('account_rejected');
      }
      if (bearer != null) {
        proof['provider'] = 'supabase';
        proof['token'] = bearer;
      }
    }
    send(proof);
    proof['token'] = null;
  }

  /// Every successful upgrade has an owner, even after the caller's deadline.
  @visibleForTesting
  static Future<WebSocket> ownConnection(
    Future<WebSocket> pending, {
    Duration within = const Duration(seconds: 15),
  }) async {
    var abandoned = false;
    try {
      return await bounded(
        pending.then((socket) {
          if (abandoned) {
            runDetachedAction(
              event: LogEvents.apiHermesLiveSocketDegraded,
              action: () => socket.close(WebSocketStatus.goingAway),
              fields: {'operation': LogValue.token('late_mailbox_close')},
            );
          }
          return socket;
        }),
        within: within,
        onTimeout: LogEvents.apiHermesConnectTimedOut,
      );
    } finally {
      abandoned = true;
    }
  }

  void _accept(dynamic raw) {
    try {
      if (raw is! String) {
        protocolFail('invalid_encoding');
      }
      final frame = protocolMap(
        parseCanonical(protocolText(raw), maxBytes: 1048576),
      );
      if (_authenticating && frame['type'] == 'error') {
        exact(frame, ['type', 'code']);
        throw MailboxAuthException(frame['code'], relayCode: frame['code']);
      }
      if (_frames.length >= 128) {
        protocolFail('limit_exceeded');
      }
      // A hint wakes the operation; its independent signed read remains the
      // authority. Do not add a competing socket reader while B is idle.
      if ({
            'add_code_notice',
            'add_auto_notice',
            'pair',
          }.contains(frame['type']) &&
          (frame['pair_id'] ?? frame['group_id']) is String &&
          frame['envelope']?['header']?['id'] is String) {
        AddCodeDelivery.delivered(
          binding,
          frame['pair_id'] ?? frame['group_id'],
          frame['envelope']['header']['id'],
          recipient: endpoint,
        );
      }
      final waiter = _waiting;
      if (waiter == null) {
        _frames.add(frame);
      } else {
        _waiting = null;
        waiter.complete(frame);
      }
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.apiHermesLiveFrameBlocked,
        fields: {
          'errorCode': LogValue.errorCode(
            error is LoggableError
                ? error.errorCode
                : AppErrorCode.providerInvalidRequest,
          ),
          'errorRuntimeType': LogValue.errorType(error),
        },
        error: error,
      );
      _fail(error);
    }
  }

  void _reportSocketFailure(Object error) {
    AppLogger.instance.event(
      error is TimeoutException
          ? LogEvents.apiHermesConnectTimedOut
          : LogEvents.apiHermesLiveSocketDegraded,
      error: error,
      fields: {
        'operation': LogValue.token('mailbox_stream'),
        'failureCategory': LogValue.errorType(error),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          error is LoggableError
              ? error.errorCode
              : error is TimeoutException
              ? AppErrorCode.providerTimeout
              : AppErrorCode.asyncReadFailed,
        ),
        if (error is MailboxAuthException) ...{
          'reason': LogValue.token(error.reason),
          if (error.relayCode != null)
            'relayCode': LogValue.token(error.relayCode!),
          if (error.closeCode != null)
            'closeCode': LogValue.count(error.closeCode!),
        },
      },
    );
    _fail(error);
  }

  void _fail([Object? error]) {
    if (error != null && _failure == null) onFailure?.call(error);
    _closed = true;
    // Preserve an earlier socket/protocol failure. Only an explicit local close
    // without such a failure is cancellation of the outstanding frame wait.
    _failure ??=
        error ?? const AsyncOperationCancelledException('owner_closed');
    _frames.clear();
    final waiter = _waiting;
    _waiting = null;
    waiter?.completeError(
      _failure ?? const SocketException('mailbox_unavailable'),
    );
    unawaited(_socket.close());
  }

  /// A timeout has unknown outcome. Close before any following request can
  /// consume a late reply as its own result.
  @override
  Future<Map<String, dynamic>> next() async {
    if (_closed) {
      throw _failure ?? const SocketException('mailbox_unavailable');
    }
    if (_waiting != null) {
      protocolFail('work_busy');
    }
    if (_frames.isNotEmpty) {
      return _frames.removeAt(0);
    }
    final waiter = Completer<Map<String, dynamic>>();
    _waiting = waiter;
    try {
      return await bounded(
        waiter.future,
        within: const Duration(seconds: 15),
        onTimeout: LogEvents.apiHermesConnectTimedOut,
      );
    } on TimeoutException {
      await close();
      rethrow;
    }
  }

  Never _closedFailure(String operation) {
    final error = _failure ?? const SocketException('mailbox_unavailable');
    AppLogger.instance.event(
      error is TimeoutException
          ? LogEvents.apiHermesConnectTimedOut
          : LogEvents.apiHermesLiveSocketDegraded,
      error: error,
      fields: {
        'operation': LogValue.token(operation),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          error is LoggableError
              ? error.errorCode
              : error is TimeoutException
              ? AppErrorCode.providerTimeout
              : AppErrorCode.asyncReadFailed,
        ),
      },
    );
    throw error;
  }

  @override
  void send(Map<String, dynamic> frame) {
    if (_closed) _closedFailure('mailbox_send');
    if (_session != null && _expires <= now()) {
      protocolFail('unauthenticated');
    }
    final bytes = canonical(frame);
    if (bytes.length > 1048576) {
      protocolFail('limit_exceeded');
    }
    _socket.add(utf8.decode(bytes));
  }

  @override
  Future<void> publish(List<int> envelope) async => send({
    'type': 'publish',
    'envelope': parseCanonical(envelope, maxBytes: 600000),
  });

  /// Fresh proof per retry; the immutable reservation is checked by the mailbox.
  @override
  Future<Uint8List?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) async {
    requireHex(file, 16);
    requireInteger(index);
    if (_closed) _closedFailure('mailbox_blob');
    if (_session == null || _expires <= now()) {
      protocolFail('unauthenticated');
    }
    if (index > 1599 ||
        !['PUT', 'GET'].contains(method) ||
        method == 'PUT' && sealed?.length != 65552 ||
        method == 'GET' && sealed != null) {
      protocolFail('invalid_shape');
    }
    final body = <String, dynamic>{
      'v': 1,
      'session': _session,
      'origin': origin.toString(),
      'binding': binding,
      'endpoint': endpoint,
      'epoch': epoch,
      'method': method,
      'file_id': file,
      'index': index,
      'digest': sealed == null ? '00' * 32 : hex(await sha256(sealed)),
      'nonce': hex(randomBytes(32)),
      'expires': blobProofDeadline(now(), _expires),
    };
    final proof = {
      'body': body,
      'signature': hex(
        (await sign([...domain('blob-auth'), ...canonical(body)])).bytes,
      ),
    };
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    final grantHeaders = await cloudGrantHeaders(_serviceGrant);
    try {
      return await bounded(
        () async {
          final request = await client.openUrl(
            method,
            origin.replace(path: '/e2e/v1/blobs/$binding/$file/$index'),
          );
          request.followRedirects = false;
          grantHeaders.forEach(request.headers.set);
          request.headers.set(
            'Authorization',
            'UnboundBlob ${base64Url.encode(canonical(proof)).replaceAll('=', '')}',
          );
          if (sealed != null) {
            request.contentLength = sealed.length;
            request.add(sealed);
          }
          final response = await request.close();
          if (response.statusCode == HttpStatus.tooManyRequests) {
            // The relay's per-session piece cap clears only with a new
            // session, so it still renews the reader instead of waiting.
            if (await _sessionPieceCap(response)) {
              protocolFail('blob_transport_refused');
            }
            throw HermesBlobRateLimited(
              retryAfter: parseHermesRelayTransportRetryAfter(
                response.headers.value(HttpHeaders.retryAfterHeader),
                now: DateTime.now(),
              ),
            );
          }
          if (response.statusCode != (method == 'GET' ? 200 : 201)) {
            protocolFail('blob_transport_refused');
          }
          final data = BytesBuilder();
          await for (final chunk in response) {
            if (data.length + chunk.length > 65552) {
              protocolFail('limit_exceeded');
            }
            data.add(chunk);
          }
          if (method == 'PUT') {
            return null;
          }
          if (data.length != 65552) {
            protocolFail('invalid_shape');
          }
          return data.takeBytes();
        }(),
        within: const Duration(seconds: 15),
        onTimeout: LogEvents.apiHermesConnectTimedOut,
      );
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<void> close() async {
    _fail();
    await _subscription.cancel();
    await _socket.close();
  }
}

/// Authenticates the exact connection, never a server-selected origin or owner.
Future<Map<String, dynamic>> hermesDeviceKeyAuth(
  Map<String, dynamic> c, {
  required String origin,
  required String binding,
  required String endpoint,
  required Future<Signature> Function(List<int>) sign,
  required int now,
}) async {
  exact(c, [
    'v',
    'origin',
    'binding',
    'endpoint',
    'nonce',
    'issued',
    'expires',
  ]);
  requireHex(c['nonce'], 32);
  requireInteger(c['issued']);
  requireInteger(c['expires']);
  if (c['v'] != 1) throw MailboxAuthException('unsupported_version');
  if (c['origin'] != origin) throw MailboxAuthException('origin_mismatch');
  if (c['binding'] != binding) throw MailboxAuthException('binding_mismatch');
  if (c['endpoint'] != endpoint) {
    throw MailboxAuthException('endpoint_mismatch');
  }
  checkMailboxChallengeTime(c['issued'] as int, c['expires'] as int, now);
  return {
    'type': 'auth',
    'provider': 'device-key',
    'challenge': c,
    'signature': hex(
      (await sign([...domain('transport-auth'), ...canonical(c)])).bytes,
    ),
    'token': null,
  };
}

/// WebSocket.connect uses openUrl to issue its upgrade. Refuse redirects
/// before a socket can ask for proof of the configured relay's account.
final class _MailboxAccountUpgradeClient implements HttpClient {
  _MailboxAccountUpgradeClient(this._inner);

  final HttpClient _inner;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      (await _inner.openUrl(method, url))..followRedirects = false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Observes encrypted activity without inspecting any ciphertext or payload.
final class HermesRuntimeMailbox implements HermesMailboxSession {
  HermesRuntimeMailbox(
    this.inner, {
    required this.activity,
    required this.failed,
  }) {
    if (inner case final HermesE2eMailbox mailbox) mailbox.onFailure = failed;
  }
  final HermesMailboxSession inner;
  final void Function() activity;
  final void Function(Object) failed;

  @override
  void send(Map<String, dynamic> frame) => inner.send(frame);
  @override
  Future<Map<String, dynamic>> next() async {
    try {
      return await inner.next();
    } on Object catch (error) {
      // Connectivity's observation boundary reports the stable failure code.
      failed(error);
      rethrow;
    }
  }

  @override
  Future<void> publish(List<int> envelope) async {
    await inner.publish(envelope);
    activity();
  }

  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) => inner.blob(method, file, index, sealed: sealed);
  @override
  Future<void> close() => inner.close();
}

/// One idle request per foreground minute, coalesced with encrypted traffic.
final class HermesForegroundPresence {
  HermesForegroundPresence({
    required this.request,
    required this.binding,
    int Function()? elapsedNow,
  }) : _elapsedNow = elapsedNow ?? _clock();
  static int Function() _clock() {
    final elapsed = Stopwatch()..start();
    return () => elapsed.elapsedMilliseconds;
  }

  final String binding;
  final Future<void> Function() request;
  final int Function() _elapsedNow;
  static const interval = Duration(seconds: 60);
  Timer? _timer;
  bool _foreground = false, _busy = false, _disposed = false;
  int? _lastActivity, _lastAttempt;

  void setForeground(bool value) {
    _foreground = value;
    _schedule();
  }

  void activity() {
    _lastActivity = _elapsedNow();
    _schedule();
  }

  void _schedule() {
    _timer?.cancel();
    if (_disposed || !_foreground || _busy) return;
    _lastActivity ??= _elapsedNow();
    final since = (_lastAttempt ?? 0) > _lastActivity!
        ? _lastAttempt!
        : _lastActivity!;
    final remaining = interval.inMilliseconds - (_elapsedNow() - since);
    _timer = Timer(Duration(milliseconds: remaining > 0 ? remaining : 0), () {
      unawaited(_send());
    });
  }

  Future<void> _send() async {
    if (_disposed || !_foreground || _busy) return;
    _busy = true;
    _lastAttempt = _elapsedNow();
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'operation': LogValue.token('foreground_presence'),
        'gateway': LogValue.ref(LogRef.gateway(binding)),
        'state': LogValue.token('started'),
      },
    );
    try {
      await request();
      AppLogger.instance.event(
        LogEvents.apiHermesPathObserved,
        fields: {
          'operation': LogValue.token('foreground_presence'),
          'gateway': LogValue.ref(LogRef.gateway(binding)),
          'state': LogValue.token('ok'),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiHermesConnectTimedOut
            : LogEvents.apiHermesConnectDegraded,
        fields: {
          'operation': LogValue.token('foreground_presence'),
          'stage': LogValue.token('foreground_presence'),
          'reason': LogValue.token('presence_request_failed'),
          'gateway': LogValue.ref(LogRef.gateway(binding)),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            error is TimeoutException
                ? AppErrorCode.providerTimeout
                : AppErrorCode.asyncReadFailed,
          ),
        },
      );
    } finally {
      _busy = false;
      _schedule();
    }
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
  }
}
