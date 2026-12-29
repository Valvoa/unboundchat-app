// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../e2e/protocol/protocol.dart' show e2eFailureReason;
import '../../core/config/hermes_build_settings.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// DNS and TCP seams keep route selection testable without real network I/O.
typedef HermesRelayLookup = Future<List<InternetAddress>> Function(String host);
typedef HermesRelayStartConnect =
    Future<ConnectionTask<Socket>> Function(InternetAddress address, int port);
typedef HermesRelaySecure = Future<Socket> Function(Socket socket, String host);

/// One transport policy shared by relay HTTP, media and live sockets.
/// Logical URLs never change: even proxied sockets validate the origin's TLS name.
final class HermesRelayConnector {
  HermesRelayConnector({
    required this.origin,
    String? fallbackHost,
    int? fallbackPort,
    HermesRelayLookup? lookup,
    HermesRelayStartConnect? startConnect,
    HermesRelaySecure? secure,
    this.pathTimeout = const Duration(seconds: 4),
    this.stagger = const Duration(milliseconds: 250),
    this.stickyDuration = const Duration(minutes: 10),
  }) : fallbackPort = fallbackPort ?? hermesRelayFallbackPort,
       fallbackHost = fallbackHost ?? hermesRelayFallbackForOrigin(origin),
       _lookup = lookup ?? InternetAddress.lookup,
       _startConnect = startConnect ?? Socket.startConnect,
       _secure = secure ?? _secureSocket;

  final Uri origin;
  final String? fallbackHost;
  final int fallbackPort;
  final Duration pathTimeout;
  final Duration stagger;
  final Duration stickyDuration;
  final HermesRelayLookup _lookup;
  final HermesRelayStartConnect _startConnect;
  final HermesRelaySecure _secure;
  final _operations = <_ConnectOperation>{};
  Timer? _probeTimer;
  bool _sticky = false;
  bool _disposed = false;
  int _primaryRevision = 0;
  String? _path;
  String _failureClass = 'none';

  static Future<Socket> _secureSocket(Socket socket, String host) =>
      SecureSocket.secure(socket, host: host);

  /// No bad-certificate callback is installed, on either path.
  HttpClient createHttpClient() => HttpClient()
    ..findProxy = ((_) => 'DIRECT')
    ..connectionFactory = connectionFactory;

  Future<ConnectionTask<Socket>> connectionFactory(
    Uri uri,
    String? proxyHost,
    int? proxyPort,
  ) async {
    if (_disposed) throw StateError('Relay connector disposed');
    if (proxyHost != null ||
        proxyPort != null ||
        uri.host != origin.host ||
        uri.port != origin.port ||
        uri.scheme != origin.scheme) {
      // Refuse redirects or proxy rewrites before any socket or credential use.
      throw const SocketException('Relay origin mismatch');
    }
    final operation = _ConnectOperation();
    _operations.add(operation);
    final future = _connect(operation).whenComplete(() {
      _operations.remove(operation);
    });
    return ConnectionTask.fromSocket(future, operation.cancel);
  }

  Future<Socket> _connect(_ConnectOperation operation) async {
    final revision = _primaryRevision;
    if (_sticky) {
      try {
        return await _fallback(operation, revision);
      } on Object catch (error) {
        if (operation.cancelled || !_transportFailure(error)) rethrow;
        _failureClass = _classify(error);
        return _primary(operation);
      }
    }
    try {
      return await _primary(operation);
    } on Object catch (error) {
      if (operation.cancelled ||
          fallbackHost == null ||
          !_transportFailure(error)) {
        rethrow;
      }
      _failureClass = _classify(error);
      return _fallback(operation, revision);
    }
  }

  Future<Socket> _primary(_ConnectOperation operation) async {
    final result = await _connectPath(operation, origin.host, origin.port);
    _primaryRevision++;
    _sticky = false;
    _probeTimer?.cancel();
    _probeTimer = null;
    _record(
      result.address.type == InternetAddressType.IPv6
          ? 'primary_v6'
          : 'primary_v4',
    );
    return result.socket;
  }

  Future<Socket> _fallback(_ConnectOperation operation, int revision) async {
    final result = await _connectPath(operation, fallbackHost!, fallbackPort);
    // An older in-flight fallback must not undo a successful primary probe.
    if (revision == _primaryRevision) {
      _sticky = true;
      _record('fallback');
      _scheduleProbe();
    }
    return result.socket;
  }

  void _scheduleProbe() {
    if (_probeTimer != null || _disposed) return;
    _probeTimer = Timer(stickyDuration, () {
      _probeTimer = null;
      unawaited(_probe());
    });
  }

  Future<void> _probe() async {
    final operation = _ConnectOperation();
    _operations.add(operation);
    try {
      final socket = await _primary(operation);
      socket.destroy();
    } on Object catch (error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiHermesConnectTimedOut
            : LogEvents.apiHermesConnectDegraded,
        fields: {
          'stage': LogValue.token('relay_probe'),
          'gateway': LogValue.ref(LogRef.opaque(null)),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          'reason': LogValue.token(e2eFailureReason(error)),
        },
      );
    } finally {
      _operations.remove(operation);
      if (_sticky) _scheduleProbe();
    }
  }

  Future<_ConnectedSocket> _connectPath(
    _ConnectOperation operation,
    String host,
    int port,
  ) async {
    final race = _SocketRace(
      lookup: _lookup,
      startConnect: _startConnect,
      secure: origin.scheme == 'https' ? _secure : null,
      tlsHost: origin.host,
      stagger: stagger,
    );
    operation.race = race;
    if (operation.cancelled) race.cancel();
    try {
      return await bounded(
        race.connect(host, port),
        within: pathTimeout,
        onTimeout: LogEvents.apiHermesConnectTimedOut,
      );
    } finally {
      race.cancel();
      operation.race = null;
    }
  }

  void _record(String path) {
    if (_path == path) return;
    _path = path;
    AppLogger.instance.event(
      LogEvents.apiHermesPathObserved,
      fields: {
        'path': LogValue.token(path),
        'failureClass': LogValue.token(_failureClass),
      },
    );
    _failureClass = 'none';
  }

  /// Cancel DNS/races/probes when the owning relay client is retired.
  void dispose() {
    _disposed = true;
    _probeTimer?.cancel();
    for (final operation in _operations.toList()) {
      operation.cancel();
    }
  }
}

bool _transportFailure(Object error) =>
    error is SocketException ||
    error is TimeoutException ||
    (error is HandshakeException &&
        // A platform may attach an errno to a certificate failure too. TLS
        // identity rejection always wins over transport retry classification.
        !error.toString().toLowerCase().contains('certificate') &&
        (error.message == 'Connection terminated during handshake' ||
            const [54, 104, 10054].contains(error.osError?.errorCode)));

String _classify(Object error) => error is TimeoutException
    ? 'timed_out'
    : error is HandshakeException
    ? 'tls_reset'
    : 'transport';

final class _ConnectOperation {
  bool cancelled = false;
  _SocketRace? race;
  void cancel() {
    cancelled = true;
    race?.cancel();
  }
}

final class _ConnectedSocket {
  const _ConnectedSocket(this.socket, this.address);
  final Socket socket;
  final InternetAddress address;
}

final class _SocketRace {
  _SocketRace({
    required this.lookup,
    required this.startConnect,
    required this.secure,
    required this.tlsHost,
    required this.stagger,
  });
  final HermesRelayLookup lookup;
  final HermesRelayStartConnect startConnect;
  final HermesRelaySecure? secure;
  final String tlsHost;
  final Duration stagger;
  final _result = Completer<_ConnectedSocket>();
  final _timers = <Timer>[];
  final _tasks = <ConnectionTask<Socket>>[];
  final _sockets = <Socket>{};
  bool _cancelled = false;
  int _remaining = 0;
  Object? _timeout;

  Future<_ConnectedSocket> connect(String host, int port) {
    // The result listener is attached before lookup can finish or cancellation
    // can settle; late DNS/TCP/TLS results are always consumed and destroyed.
    unawaited(_resolve(host, port));
    return _result.future;
  }

  Future<void> _resolve(String host, int port) async {
    try {
      final addresses = await lookup(host);
      if (_cancelled || _result.isCompleted) return;
      final v6 = addresses
          .where((a) => a.type == InternetAddressType.IPv6)
          .toList();
      final v4 = addresses
          .where((a) => a.type == InternetAddressType.IPv4)
          .toList();
      final ordered = <InternetAddress>[];
      for (var i = 0; i < v6.length || i < v4.length; i++) {
        if (i < v6.length) ordered.add(v6[i]);
        if (i < v4.length) ordered.add(v4[i]);
      }
      if (ordered.isEmpty) throw const SocketException('Relay DNS empty');
      _remaining = ordered.length;
      for (var i = 0; i < ordered.length; i++) {
        if (i == 0) {
          unawaited(_attempt(ordered[i], port));
        } else {
          _timers.add(
            Timer(stagger * i, () {
              unawaited(_attempt(ordered[i], port));
            }),
          );
        }
      }
      // log-hygiene: ignore _fail propagates to _result; _connectPath's bounded logs terminal failure
    } on Object catch (error, stack) {
      _fail(error, stack);
    }
  }

  Future<void> _attempt(InternetAddress address, int port) async {
    if (_cancelled || _result.isCompleted) return;
    try {
      final task = await startConnect(address, port);
      _tasks.add(task);
      if (_cancelled || _result.isCompleted) task.cancel();
      final raw = await task.socket;
      _sockets.add(raw);
      if (_cancelled || _result.isCompleted) {
        raw.destroy();
        return;
      }
      final socket = secure == null ? raw : await secure!(raw, tlsHost);
      _sockets.add(socket);
      if (_cancelled || _result.isCompleted) {
        socket.destroy();
        return;
      }
      _sockets.remove(raw);
      _sockets.remove(socket);
      _tasks.remove(task);
      _result.complete(_ConnectedSocket(socket, address));
      // log-hygiene: ignore losing races are expected; _fail propagates terminal errors to bounded in _connectPath
    } on Object catch (error, stack) {
      if (_cancelled || _result.isCompleted) return;
      if (!_transportFailure(error)) {
        _fail(error, stack);
        return;
      }
      if (error is TimeoutException) _timeout = error;
      if (--_remaining == 0) _fail(_timeout ?? error, stack);
    }
  }

  void _fail(Object error, StackTrace stack) {
    if (!_result.isCompleted) _result.completeError(error, stack);
  }

  void cancel() {
    _cancelled = true;
    for (final timer in _timers) {
      timer.cancel();
    }
    for (final task in _tasks) {
      task.cancel();
    }
    for (final socket in _sockets) {
      socket.destroy();
    }
    _fail(const SocketException('Relay connect cancelled'), StackTrace.current);
  }
}
