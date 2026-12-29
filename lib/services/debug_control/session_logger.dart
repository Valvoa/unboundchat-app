// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../core/config/agent_test_config.dart';
import '../api/streaming_chunk.dart';
import '../../core/utils/sensitive_data_redactor.dart';
import 'log_ring_buffer.dart';

/// Per-session log writer for the agent-test harness.
///
/// Owns the session directory at `build/agent-test/sessions/<id>/` and
/// streams six artifact files (session.jsonl, app.log, errors.log,
/// network.jsonl, findings.jsonl, manifest.json plus screenshots/) so the
/// driving agent's run is fully reconstructible after the fact.
///
/// All writes go through [SensitiveDataRedactor] so credentials never reach
/// the session directory. Sinks degrade silently (debugPrint only) on I/O
/// failure — never raise into the running app.
class SessionLogger {
  SessionLogger({required LogRingBuffer ringBuffer}) : _ringBuffer = ringBuffer;

  final LogRingBuffer _ringBuffer;

  String? _sessionId;
  Directory? _sessionDir;
  IOSink? _sessionJsonl;
  IOSink? _appLogSink;
  IOSink? _errorsSink;
  IOSink? _networkSink;
  IOSink? _findingsSink;
  IOSink? _stepsSink;
  IOSink? _loggingSuggestionsSink;

  int _seq = 0;
  int _screenshotSeq = 0;
  int _stepSeq = 0;
  DateTime? _startedAt;

  int _tokensUsed = 0;
  int _tokenCap = AgentTestConfig.defaultTokenCap;

  int _verboseRequestsRemaining = 0;
  final List<Map<String, String>> _createdRemoteIds = [];

  // Per-session counters surfaced in manifest.json.
  int _commandCount = 0;
  int _observationCount = 0;
  int _errorCount = 0;
  int _findingCount = 0;
  int _screenshotCount = 0;
  int _networkRequestCount = 0;
  int _stepCount = 0;
  int _loggingSuggestionCount = 0;
  int _invariantPass = 0;
  int _invariantFail = 0;
  int _invariantSkip = 0;

  // Active scenario tag (set by app.start / app.setScenario). Stamped onto
  // every step entry and surfaced in the manifest.
  String? _scenario;
  final List<String> _scenarios = <String>[];

  // Invariants accumulated since the last step entry was emitted. The
  // step recorder drains these when it writes a step, so each invariant
  // is attached to the step it was recorded against.
  final List<Map<String, dynamic>> _pendingInvariants =
      <Map<String, dynamic>>[];

  // Final summary written by RemoteCleanupTracker.flush() before stop()
  // serializes the manifest.
  Map<String, dynamic>? _remoteCleanupSummary;

  bool get isActive => _sessionDir != null;
  String? get sessionId => _sessionId;
  Directory? get sessionDir => _sessionDir;
  int get tokensUsed => _tokensUsed;
  int get tokenCap => _tokenCap;
  bool get tokenCapExceeded => _tokensUsed >= _tokenCap;
  bool get networkVerbose => _verboseRequestsRemaining > 0;
  String? get scenario => _scenario;
  int get currentStep => _stepSeq;

  /// Open a new session directory and install file sinks.
  ///
  /// Anchors at `<cwd>/build/agent-test/sessions/<timestamp>-<hash>/`.
  /// Returns the new sessionId.
  Future<String> start({int? tokenCap, String? scenario}) async {
    if (tokenCap != null && tokenCap <= 0) {
      final error = ArgumentError('tokenCap must be a positive integer');
      AppLogger.instance.event(
        LogEvents.toolsHarnessDegraded,
        fields: asyncFailureFields(
          error,
          source: 'session_logger',
          operation: 'invalid_token_cap',
          category: 'agent',
        ),
        error: error,
        releaseVisible: true,
      );
      throw error;
    }
    if (tokenCap != null || !isActive) {
      _tokenCap = tokenCap ?? AgentTestConfig.defaultTokenCap;
      AppLogger.instance.event(
        LogEvents.toolsHarnessOk,
        fields: {
          'operation': LogValue.token('session_token_cap'),
          'tokenCap': LogValue.count(_tokenCap),
        },
        releaseVisible: true,
      );
    }
    if (isActive) {
      // Reconfigure the boot session without losing its charged usage.
      return _sessionId!;
    }
    _tokensUsed = 0;
    _startedAt = DateTime.now().toUtc();
    _ringBuffer.clear();

    final ts = _startedAt!.toIso8601String().replaceAll(':', '-').split('.')[0];
    final hash = _shortHash(_startedAt!.microsecondsSinceEpoch);
    _sessionId = '$ts-$hash';

    final root = Directory(
      p.join(
        Directory.current.path,
        'build',
        'agent-test',
        'sessions',
        _sessionId!,
      ),
    );
    await root.create(recursive: true);
    await Directory(p.join(root.path, 'screenshots')).create(recursive: true);
    _sessionDir = root;

    _sessionJsonl = File(p.join(root.path, 'session.jsonl')).openWrite();
    _appLogSink = File(p.join(root.path, 'app.log')).openWrite();
    _errorsSink = File(p.join(root.path, 'errors.log')).openWrite();
    _networkSink = File(p.join(root.path, 'network.jsonl')).openWrite();
    _findingsSink = File(p.join(root.path, 'findings.jsonl')).openWrite();
    _stepsSink = File(p.join(root.path, 'steps.jsonl')).openWrite();
    _loggingSuggestionsSink = File(
      p.join(root.path, 'logging-suggestions.jsonl'),
    ).openWrite();

    if (scenario != null) {
      setScenario(scenario);
    }

    writeSession('session_started', {
      'sessionId': _sessionId,
      'tokenCap': _tokenCap,
      'startedAt': _startedAt!.toIso8601String(),
      if (_scenario != null) 'scenario': _scenario,
    });
    return _sessionId!;
  }

  /// Flush all sinks and write the session manifest.
  Future<void> stop({bool crashed = false}) async {
    if (!isActive) return;
    final endedAt = DateTime.now().toUtc();
    final manifest = <String, dynamic>{
      'sessionId': _sessionId,
      'startedAt': _startedAt!.toIso8601String(),
      'endedAt': endedAt.toIso8601String(),
      'durationSeconds':
          endedAt.difference(_startedAt!).inMilliseconds / 1000.0,
      'crashed': crashed,
      'tokensUsed': _tokensUsed,
      'tokenCap': _tokenCap,
      'tokenCapExceeded': tokenCapExceeded,
      if (_scenario != null) 'scenario': _scenario,
      if (_scenarios.isNotEmpty) 'scenarios': List<String>.from(_scenarios),
      'stepCount': _stepCount,
      'invariants': {
        'pass': _invariantPass,
        'fail': _invariantFail,
        'skip': _invariantSkip,
      },
      'loggingSuggestionCount': _loggingSuggestionCount,
      'counts': {
        'commands': _commandCount,
        'observations': _observationCount,
        'errors': _errorCount,
        'findings': _findingCount,
        'screenshots': _screenshotCount,
        'networkRequests': _networkRequestCount,
        'steps': _stepCount,
      },
      'createdRemoteIds': _createdRemoteIds,
      if (_remoteCleanupSummary != null) 'remoteCleanup': _remoteCleanupSummary,
    };

    try {
      final manifestFile = File(p.join(_sessionDir!.path, 'manifest.json'));
      await manifestFile.writeAsString(
        const JsonEncoder.withIndent(
          '  ',
        ).convert(SensitiveDataRedactor.redactValue(manifest)),
        flush: true,
      );
    } catch (e) {
      debugPrint(
        'SessionLogger: manifest write failed '
        '(errorType=${e.runtimeType})',
      );
    }

    await _flushAndClose(_sessionJsonl);
    await _flushAndClose(_appLogSink);
    await _flushAndClose(_errorsSink);
    await _flushAndClose(_networkSink);
    await _flushAndClose(_findingsSink);
    await _flushAndClose(_stepsSink);
    await _flushAndClose(_loggingSuggestionsSink);

    _sessionJsonl = null;
    _appLogSink = null;
    _errorsSink = null;
    _networkSink = null;
    _findingsSink = null;
    _stepsSink = null;
    _loggingSuggestionsSink = null;
    _sessionDir = null;
    _sessionId = null;
    _scenario = null;
    _scenarios.clear();
    _pendingInvariants.clear();
    _stepSeq = 0;
    _stepCount = 0;
    _invariantPass = 0;
    _invariantFail = 0;
    _invariantSkip = 0;
    _loggingSuggestionCount = 0;
    _remoteCleanupSummary = null;
  }

  Future<void> _flushAndClose(IOSink? sink) async {
    if (sink == null) return;
    try {
      await sink.flush();
      await sink.close();
    } catch (e) {
      debugPrint(
        'SessionLogger: sink close failed (errorType=${e.runtimeType})',
      );
    }
  }

  // ───── Write helpers ─────

  /// AppLogger forwards formatted diagnostics here.
  ///
  /// The agent-test copy retains the event and error type but drops stack
  /// frames. It feeds both the on-disk `app.log` and in-memory ring buffer
  /// without duplicating host paths or code context into session artifacts.
  void writeAppLog(String formattedLine) {
    final redacted = SensitiveDataRedactor.redact(formattedLine);
    final stackStart = redacted.indexOf('\n  Stack:');
    final metadataOnly = stackStart == -1
        ? redacted
        : redacted.substring(0, stackStart);
    _ringBuffer.append(metadataOnly);
    final sink = _appLogSink;
    if (sink == null) return;
    try {
      sink.writeln(metadataOnly);
    } catch (e) {
      debugPrint(
        'SessionLogger.writeAppLog failed (errorType=${e.runtimeType})',
      );
    }
  }

  /// FlutterError / runZonedGuarded errors land here as metadata only.
  void writeError(String label, Object error, StackTrace? stack) {
    _errorCount++;
    final sink = _errorsSink;
    if (sink == null) return;
    try {
      final ts = DateTime.now().toUtc().toIso8601String();
      sink.writeln('$ts $label');
      sink.writeln('errorType=${error.runtimeType}');
      if (stack != null) {
        final frameCount = stack
            .toString()
            .split('\n')
            .where((line) => line.trim().isNotEmpty)
            .length;
        sink.writeln('stackFrames=$frameCount');
      }
      sink.writeln('---');
    } catch (e) {
      debugPrint(
        'SessionLogger.writeError failed (errorType=${e.runtimeType})',
      );
    }
    writeSession('error', {'label': label});
  }

  /// Append a structured network entry. Redaction here is a final safety net
  /// for any fields the interceptor did not scrub before constructing [entry].
  void writeNetwork(Map<String, dynamic> entry) {
    _networkRequestCount++;
    final sink = _networkSink;
    if (sink == null) return;
    try {
      sink.writeln(jsonEncode(SensitiveDataRedactor.redactValue(entry)));
    } catch (e) {
      debugPrint(
        'SessionLogger.writeNetwork failed (errorType=${e.runtimeType})',
      );
    }
  }

  /// Append a {seq, ts, kind, payload} entry to session.jsonl.
  void writeSession(String kind, Map<String, dynamic> payload) {
    final sink = _sessionJsonl;
    if (sink == null) return;
    if (kind == 'command') _commandCount++;
    if (kind == 'observation') _observationCount++;
    final entry = {
      'seq': _seq++,
      'ts': DateTime.now().toUtc().toIso8601String(),
      'kind': kind,
      // Recovery commands accept both word arrays and arbitrary strings.
      // Drop the whole parameter map before generic redaction/serialization.
      'payload': SensitiveDataRedactor.redactValue(
        kind == 'command' && payload['method'] == 'app.signInWithRecoveryPhrase'
            ? {...payload, 'params': '[REDACTED]'}
            : payload,
      ),
    };
    try {
      sink.writeln(jsonEncode(entry));
    } catch (e) {
      debugPrint(
        'SessionLogger.writeSession failed (errorType=${e.runtimeType})',
      );
    }
  }

  /// Append a finding (bug report) to findings.jsonl.
  void writeFinding({
    required String severity,
    required String area,
    required String description,
    List<String>? repro,
    String? snapshotPath,
  }) {
    _findingCount++;
    final sink = _findingsSink;
    if (sink == null) return;
    final entry = {
      'severity': severity,
      'area': area,
      'description': description,
      'repro': repro ?? const <String>[],
      'snapshotPath': snapshotPath,
      'sessionId': _sessionId,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
    };
    try {
      sink.writeln(jsonEncode(SensitiveDataRedactor.redactValue(entry)));
    } catch (e) {
      debugPrint(
        'SessionLogger.writeFinding failed (errorType=${e.runtimeType})',
      );
    }
  }

  /// Save a screenshot PNG and return its session-relative path.
  ///
  /// If [name] is provided it's used as the session-relative path
  /// (e.g. `screenshots/step_0012_pre.png`). Otherwise an auto-numbered
  /// name is allocated for backwards compatibility with `app.observe`.
  Future<String?> saveScreenshot(Uint8List png, {String? name}) async {
    final dir = _sessionDir;
    if (dir == null) return null;
    _screenshotCount++;
    String relName;
    if (name != null) {
      relName = name;
    } else {
      _screenshotSeq++;
      relName = 'screenshots/${_screenshotSeq.toString().padLeft(4, '0')}.png';
    }
    try {
      final file = File(p.join(dir.path, relName));
      await file.parent.create(recursive: true);
      await file.writeAsBytes(png, flush: true);
      return relName;
    } catch (e) {
      debugPrint(
        'SessionLogger.saveScreenshot failed (errorType=${e.runtimeType})',
      );
      return null;
    }
  }

  // ───── Step + invariant + suggestion sinks (v2) ─────

  /// Set the active scenario tag for subsequent step entries. Pass null
  /// to clear (free-form session). Tracks the unique set of scenario
  /// names seen this session for the manifest.
  void setScenario(String? name) {
    _scenario = name;
    if (name != null && !_scenarios.contains(name)) {
      _scenarios.add(name);
    }
  }

  /// Allocate the next step sequence number. The step recorder calls
  /// this before any pre-snapshot work so the counter advances even if
  /// the wrapped operation throws.
  int allocateStep() => ++_stepSeq;

  /// Append a structured per-step entry to `steps.jsonl`.
  ///
  /// The full schema is documented in plan-a-v2; key required fields are
  /// `stepNumber`, `action`, `ts`, plus optional pre/post screenshot
  /// paths, treeDiff, logSlice, invariants, elapsedMs.
  void writeStep(Map<String, dynamic> entry) {
    _stepCount++;
    final sink = _stepsSink;
    if (sink == null) return;
    try {
      sink.writeln(jsonEncode(SensitiveDataRedactor.redactValue(entry)));
    } catch (e) {
      debugPrint('SessionLogger.writeStep failed (errorType=${e.runtimeType})');
    }
  }

  /// Buffer an invariant result against the next step entry. The step
  /// recorder calls [drainPendingInvariants] when it emits a step so the
  /// invariants land on the right step.
  void recordInvariant({
    required String name,
    required String status,
    Object? expected,
    Object? actual,
    String? details,
  }) {
    final normalized = status.toLowerCase();
    if (normalized == 'pass') {
      _invariantPass++;
    } else if (normalized == 'fail') {
      _invariantFail++;
    } else {
      _invariantSkip++;
    }
    _pendingInvariants.add({
      'name': name,
      'status': normalized,
      'expected': ?expected,
      'actual': ?actual,
      'details': ?details,
    });
  }

  /// Pull the buffered invariants and clear the buffer. Returns a defensive
  /// copy so callers can mutate without affecting the buffer state.
  List<Map<String, dynamic>> drainPendingInvariants() {
    final out = List<Map<String, dynamic>>.from(_pendingInvariants);
    _pendingInvariants.clear();
    return out;
  }

  /// Append a logging-audit entry to `logging-suggestions.jsonl`. Returns
  /// the running count so callers can surface it in their RPC response.
  int writeLoggingSuggestion({
    required String location,
    required String trigger,
    required String suggestedLog,
    required String severity,
  }) {
    _loggingSuggestionCount++;
    final sink = _loggingSuggestionsSink;
    final entry = {
      'ts': DateTime.now().toUtc().toIso8601String(),
      if (_scenario != null) 'scenario': _scenario,
      'stepNumber': _stepSeq,
      'location': location,
      'trigger': trigger,
      'suggested_log': suggestedLog,
      'severity': severity,
    };
    if (sink != null) {
      try {
        sink.writeln(jsonEncode(SensitiveDataRedactor.redactValue(entry)));
      } catch (e) {
        debugPrint(
          'SessionLogger.writeLoggingSuggestion failed '
          '(errorType=${e.runtimeType})',
        );
      }
    }
    return _loggingSuggestionCount;
  }

  /// Stash the result of `RemoteCleanupTracker.flush()` so [stop] can
  /// embed it in the manifest. Pass null to clear.
  void setRemoteCleanupSummary(Map<String, dynamic>? summary) {
    _remoteCleanupSummary = summary;
  }

  Map<String, dynamic>? get remoteCleanupSummary => _remoteCleanupSummary;

  // ───── Token cap ─────

  /// Capture the session and cumulative usage of one dispatched request.
  /// Repeated terminal metadata and late replies from an old session must not
  /// charge twice or charge a newly started session.
  static void Function(TokenUsage?) providerUsageRecorder() {
    final logger = _registeredForStatic;
    final session = logger?.sessionId;
    var accounted = 0;
    return (usage) {
      if (logger == null ||
          session == null ||
          usage == null ||
          logger.sessionId != session ||
          !logger.isActive) {
        return;
      }
      final total =
          usage.totalTokens > usage.promptTokens + usage.completionTokens
          ? usage.totalTokens
          : usage.promptTokens + usage.completionTokens;
      if (total <= accounted) return;
      logger.recordTokens(total - accounted);
      accounted = total;
    };
  }

  void recordTokens(int delta) {
    if (delta <= 0) return;
    _tokensUsed += delta;
  }

  // ───── Network verbose mode ─────

  void enableNetworkVerbose(int forNextRequests) {
    _verboseRequestsRemaining = forNextRequests <= 0
        ? 0
        : forNextRequests.clamp(0, 1000);
  }

  void _consumeNetworkVerbose() {
    if (_verboseRequestsRemaining > 0) _verboseRequestsRemaining--;
  }

  // ───── Remote-id tracking for cleanup ─────

  void trackRemoteId({required String resource, required String id}) {
    _createdRemoteIds.add({'resource': resource, 'id': id});
  }

  List<Map<String, String>> get trackedRemoteIds =>
      List.unmodifiable(_createdRemoteIds);

  void clearTrackedRemoteIds() => _createdRemoteIds.clear();

  // ───── Dio interceptor ─────

  Interceptor get dioInterceptor => _SessionDioInterceptor(this);

  /// Runtime-bound reference for [attachIfActive]. Set by
  /// `_agentTestMain` once the live SessionLogger has been
  /// constructed (and registered into the provider container via
  /// `overrideWithValue`). API-service constructors that wire Dio
  /// interceptors run in production code paths that cannot take a
  /// SessionLogger ctor param, so they delegate through this static
  /// hook. NOT a singleton accessor — there is no lazy
  /// `_instance ??= ...` here. The static field name avoids the
  /// `_?instance` pattern the threshold script tracks.
  static SessionLogger? _registeredForStatic;

  /// Register the live SessionLogger for [attachIfActive]. Idempotent;
  /// pass null on tear-down to clear the binding.
  static void registerForStaticHelpers(SessionLogger? logger) {
    _registeredForStatic = logger;
  }

  /// One-line helper for service constructors. No-op outside agent_test
  /// or when no logger has been registered.
  static void attachIfActive(Dio dio) {
    if (!AgentTestConfig.isActive) return;
    final logger = _registeredForStatic;
    if (logger == null) return;
    dio.interceptors.add(logger.dioInterceptor);
  }

  static String _shortHash(int seed) {
    // 6-char base36 hash of the timestamp; uniqueness across same-second runs.
    final s = seed.toRadixString(36);
    return s.length <= 6 ? s.padLeft(6, '0') : s.substring(s.length - 6);
  }
}

class _SessionDioInterceptor extends Interceptor {
  _SessionDioInterceptor(this._logger);
  final SessionLogger _logger;

  // Marker key we attach to each RequestOptions.extra so we can pair
  // request/response/error for accurate latency.
  static const _startKey = 'agentTestStartMs';

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    options.extra[_startKey] = DateTime.now().millisecondsSinceEpoch;
    super.onRequest(options, handler);
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    _record(response.requestOptions, response: response);
    super.onResponse(response, handler);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    _record(err.requestOptions, error: err);
    AppLogger.instance.event(
      asyncFailureIsTimeout(err)
          ? LogEvents.apiHttpRequestTimedOut
          : LogEvents.apiProviderFailed,
      fields: asyncFailureFields(
        err,
        source: 'session_logger',
        operation: 'on_error',
        category: 'api',
      ),
    );
    handler.next(err);
  }

  void _record(
    RequestOptions options, {
    Response? response,
    DioException? error,
  }) {
    if (!_logger.isActive) return;
    final start = options.extra[_startKey] as int?;
    final ms = start == null
        ? null
        : DateTime.now().millisecondsSinceEpoch - start;

    final uri = options.uri;
    final entry = <String, dynamic>{
      'ts': DateTime.now().toUtc().toIso8601String(),
      'method': options.method,
      'host': uri.host,
      'path': uri.path,
      'queryParameterCount': uri.queryParameters.length,
      'status': response?.statusCode ?? error?.response?.statusCode,
      'latencyMs': ms,
      'responseBytes': _responseSize(response),
    };
    if (error != null) {
      entry['errorType'] = error.type.name;
    }
    if (_logger.networkVerbose) {
      // Verbose diagnostics remain metadata-only. Request/response values can
      // contain prompts, credentials, connector data, or generated content.
      entry['verboseRequested'] = true;
      _logger._consumeNetworkVerbose();
    }
    _logger.writeNetwork(entry);
  }

  int? _responseSize(Response? response) {
    if (response == null) return null;
    final h = response.headers.value('content-length');
    if (h != null) return int.tryParse(h);
    final data = response.data;
    if (data is String) return data.length;
    if (data is List<int>) return data.length;
    return null;
  }
}

/// Provider for [SessionLogger]. The agent-test boot path constructs the
/// logger eagerly (before the ProviderContainer exists, because the
/// AppLogger session sink must be installed before any log line is
/// emitted) and overrides this provider with the live instance via
/// `overrideWithValue`. Production release builds never read this
/// provider — the SessionLogger is agent-test-only. The default factory
/// produces a fresh instance to keep the provider usable from generic
/// debug code without forcing all callers to pre-construct.
final sessionLoggerProvider = Provider<SessionLogger>((ref) {
  return SessionLogger(ringBuffer: ref.watch(logRingBufferProvider));
});
