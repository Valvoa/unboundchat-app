// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:http/http.dart' as http;
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../core/config/agent_test_config.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Singleton Dio interceptor that, when armed, fails matching outbound
/// requests with a synthetic [DioException] for a bounded window.
///
/// The sync-stress scenario uses this to simulate "network drops mid-sync"
/// without touching real OS-level networking. Other Dio clients in the app
/// auto-attach via [attach] — failure injection is keyed on substring
/// match against the request URL so a single arm() call covers every
/// client that talks to a given host (e.g. all Supabase clients at once).
///
/// Outside the agent-test build the interceptor is inert; arm() never
/// fires there because [AgentTestConfig.isActive] gates the registration
/// path in [DebugControlServer].
class NetworkSimulator {
  NetworkSimulator._();
  static final NetworkSimulator instance = NetworkSimulator._();

  final List<_DropRule> _rules = [];
  final Map<WebSocket, Uri> _sockets = {};

  /// The same fault rules cover PostgREST, Auth, Storage and Functions.
  static http.Client wrapHttpClient(http.Client? client) =>
      _SimulatedHttpClient(client ?? http.Client(), instance);

  WebSocketChannel realtimeTransport(
    String endpoint,
    Map<String, String> headers,
  ) {
    final uri = Uri.parse(endpoint);
    Future<WebSocket> connect() async {
      if (_shouldDrop(uri.toString())) {
        _logDrop();
        throw const SocketException('Synthetic network drop');
      }
      final socket = await WebSocket.connect(uri.toString(), headers: headers);
      if (_shouldDrop(uri.toString())) {
        await socket.close();
        _logDrop();
        throw const SocketException('Synthetic network drop');
      }
      _sockets[socket] = uri;
      unawaited(
        socket.done.then<void>(
          (_) {
            _sockets.remove(socket);
          },
          onError: (Object error, StackTrace stack) {
            _sockets.remove(socket);
            AppLogger.instance.event(
              LogEvents.toolsHarnessDegraded,
              fields: {'operation': LogValue.token('simulated_realtime')},
              error: error,
            );
          },
        ),
      );
      return socket;
    }

    return IOWebSocketChannel(connect());
  }

  void _logDrop() {
    const error = SocketException('Synthetic network drop');
    AppLogger.instance.event(
      LogEvents.toolsHarnessDegraded,
      fields: {
        'operation': LogValue.token('network_simulator'),
        'phase': LogValue.token('request_dropped'),
        ...asyncFailureFields(
          error,
          source: 'network_simulator',
          operation: 'request_dropped',
          category: 'agent',
        ),
      },
      error: error,
      releaseVisible: true,
    );
  }

  /// Arm a drop rule for [target] (substring matched against the absolute
  /// request URL — `supabase`, `openrouter`, or any path fragment) for
  /// [durationMs] milliseconds.
  ///
  /// Returns the auto-disarm timestamp so the agent can compute when it
  /// is safe to expect requests to succeed again.
  DateTime arm({required String target, required int durationMs}) {
    if (target.isEmpty) throw 'NetworkSimulator.arm: target required';
    final clamped = durationMs.clamp(50, 60000);
    final disarmAt = DateTime.now().add(Duration(milliseconds: clamped));
    final rule = _DropRule(target: target, disarmAt: disarmAt);
    _rules.add(rule);
    for (final entry in _sockets.entries.toList()) {
      if (_shouldDrop(entry.value.toString())) {
        _logDrop();
        // Closing the actual socket exercises the SDK's reconnect path.
        unawaited(entry.key.close());
      }
    }
    AppLogger.instance.event(
      LogEvents.toolsHarnessTrace,
      fields: {
        'operation': LogValue.token('network_simulator'),
        'phase': LogValue.token('armed'),
        'elapsedMs': LogValue.elapsed(Duration(milliseconds: clamped)),
      },
    );
    Timer(Duration(milliseconds: clamped), () {
      _rules.remove(rule);
      AppLogger.instance.event(
        LogEvents.toolsHarnessTrace,
        fields: {
          'operation': LogValue.token('network_simulator'),
          'phase': LogValue.token('auto_disarmed'),
        },
      );
    });
    return disarmAt;
  }

  /// Drop all active rules immediately. Returns count of rules cleared.
  int clear() {
    final n = _rules.length;
    _rules.clear();
    if (n > 0) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessTrace,
        fields: {
          'operation': LogValue.token('network_simulator'),
          'phase': LogValue.token('cleared'),
          'ruleCount': LogValue.count(n),
        },
      );
    }
    return n;
  }

  /// Snapshot of currently-armed rules (for inspection/diagnostics).
  List<Map<String, dynamic>> describe() => _rules
      .where((r) => r.disarmAt.isAfter(DateTime.now()))
      .map(
        (r) => {'target': r.target, 'disarmAt': r.disarmAt.toIso8601String()},
      )
      .toList();

  /// Attach the simulator to a Dio client. Cheap to call repeatedly; the
  /// interceptor is a no-op when no rules are armed, so production traffic
  /// in agent-test mode has near-zero overhead.
  void attach(Dio dio) {
    dio.interceptors.add(_NetworkSimulatorInterceptor(this));
  }

  /// Attach the simulator to a Dio client only when the agent-test harness
  /// is active. Mirrors `SessionLogger.attachIfActive` so callers can wire
  /// this in unconditionally without paying any cost in production builds.
  static void attachIfActive(Dio dio) {
    if (!AgentTestConfig.isActive) return;
    instance.attach(dio);
  }

  bool _shouldDrop(String url) {
    final now = DateTime.now();
    for (final r in _rules) {
      if (now.isAfter(r.disarmAt)) continue;
      if (url.contains(r.target)) return true;
    }
    return false;
  }
}

class _DropRule {
  _DropRule({required this.target, required this.disarmAt});
  final String target;
  final DateTime disarmAt;
}

class _NetworkSimulatorInterceptor extends Interceptor {
  _NetworkSimulatorInterceptor(this._sim);
  final NetworkSimulator _sim;

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    final url = options.uri.toString();
    if (_sim._shouldDrop(url)) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessDegraded,
        fields: {
          'operation': LogValue.token('network_simulator'),
          'phase': LogValue.token('request_dropped'),
        },
      );
      handler.reject(
        DioException(
          requestOptions: options,
          type: DioExceptionType.connectionError,
          error: 'NetworkSimulator: synthetic drop',
          message: 'NetworkSimulator: synthetic drop for "$url"',
        ),
      );
      return;
    }
    handler.next(options);
  }
}

class _SimulatedHttpClient extends http.BaseClient {
  _SimulatedHttpClient(this._inner, this._sim);
  final http.Client _inner;
  final NetworkSimulator _sim;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (_sim._shouldDrop(request.url.toString())) {
      _sim._logDrop();
      throw const SocketException('Synthetic network drop');
    }
    return _inner.send(request);
  }

  @override
  void close() => _inner.close();
}
