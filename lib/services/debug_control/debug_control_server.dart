// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_web_socket/shelf_web_socket.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../core/config/agent_test_config.dart';
import '../../core/database/cascade_delete.dart';
import '../../core/database/database_provider.dart';
import '../../core/utils/log_ref.dart';
import '../../features/agent/data/repositories/agent_run_repository.dart';
import '../../features/agent/domain/agent_permission.dart';
import '../../features/chat/presentation/widgets/system_prompt_selector.dart';
import '../../features/models/data/repositories/model_repository.dart';
import '../../features/onboarding/presentation/screens/onboarding_screen.dart';
import '../../features/settings/presentation/providers/system_prompt_provider.dart';
import '../agent/agent_permission_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../sync/sync_providers.dart';
import '../sync/sync_service.dart';
import 'account_lifecycle_handler.dart';
import 'backup_test_handler.dart';
import 'chat_lifecycle_handler.dart';
import 'input_dispatcher.dart';
import 'log_ring_buffer.dart';
import 'network_simulator.dart';
import 'remote_cleanup_tracker.dart';
import 'session_logger.dart';
import 'state_inspector.dart';
import 'step_recorder.dart';
import 'usage_handler.dart';
import 'widget_inspector.dart' as agent_inspector;

@visibleForTesting
Map<String, dynamic> debugForceSyncResultPayload(
  SyncResult result, {
  required int durationMs,
  required String finalState,
}) {
  return {
    'success': result.success,
    'pushed': result.pushedCount,
    'pulled': result.pulledCount,
    'conflicts': result.conflictCount,
    'durationMs': durationMs,
    'finalState': finalState,
    if (result.reason != null) 'reason': result.reason!.code,
    if (result.remainingPendingCount > 0)
      'remainingPendingCount': result.remainingPendingCount,
    if (result.error != null) 'error': result.error,
  };
}

final class _ClearStateDatabaseException implements Exception {
  const _ClearStateDatabaseException(this.errorType);

  final String errorType;

  @override
  String toString() =>
      'clearState database clear failed (errorType=$errorType)';
}

/// JSON-RPC over WebSocket on 127.0.0.1:8765.
///
/// The Flutter app is the source of truth for the agent-test protocol; the
/// Python MCP server is just a translation layer for the driving agent. This
/// keeps Flutter state, screenshots, and the session log on the same side
/// of the wire.
class DebugControlServer {
  DebugControlServer({
    required this.container,
    required this.widgetInspector,
    required this.stateInspector,
    required this.inputDispatcher,
    required this.accountLifecycleHandler,
    required this.stepRecorder,
    required this.sessionLogger,
    required this.ringBuffer,
    ChatLifecycleHandler? chatLifecycleHandler,
    UsageHandler? usageHandler,
    BackupTestHandler? backupTestHandler,
  }) : chatLifecycleHandler =
           chatLifecycleHandler ?? ChatLifecycleHandler(container: container),
       usageHandler = usageHandler ?? UsageHandler(container: container),
       backupTestHandler =
           backupTestHandler ?? BackupTestHandler(container: container);

  final ProviderContainer container;
  final agent_inspector.WidgetInspector widgetInspector;
  final StateInspector stateInspector;
  final InputDispatcher inputDispatcher;
  final AccountLifecycleHandler accountLifecycleHandler;
  final StepRecorder stepRecorder;
  final SessionLogger sessionLogger;
  final LogRingBuffer ringBuffer;
  final ChatLifecycleHandler chatLifecycleHandler;
  final UsageHandler usageHandler;
  final BackupTestHandler backupTestHandler;

  HttpServer? _httpServer;
  WebSocketChannel? _activeChannel;
  StreamSubscription<dynamic>? _activeSub;

  bool get isListening => _httpServer != null;

  Future<void> start() async {
    if (!AgentTestConfig.isActive) {
      throw StateError(
        'DebugControlServer.start called outside agent_test mode',
      );
    }
    if (_httpServer != null) return;

    final handler = webSocketHandler(_onSocket);
    _httpServer = await shelf_io.serve(
      handler,
      InternetAddress.loopbackIPv4,
      AgentTestConfig.controlPort,
    );
    AppLogger.instance.event(
      LogEvents.toolsHarnessTrace,
      fields: {
        'operation': LogValue.token('control_server'),
        'phase': LogValue.token('listening'),
        'port': LogValue.number(AgentTestConfig.controlPort),
      },
    );
  }

  Future<void> stop() async {
    await _activeSub?.cancel();
    _activeSub = null;
    await _activeChannel?.sink.close();
    _activeChannel = null;
    await _httpServer?.close(force: true);
    _httpServer = null;
  }

  void _onSocket(WebSocketChannel channel, String? subprotocol) {
    if (_activeChannel != null) {
      channel.sink.add(
        jsonEncode({
          'error': {
            'code': 'session_busy',
            'message': 'another control session is active',
          },
        }),
      );
      channel.sink.close();
      return;
    }
    _activeChannel = channel;
    AppLogger.instance.event(
      LogEvents.toolsHarnessTrace,
      fields: {
        'operation': LogValue.token('control_socket'),
        'phase': LogValue.token('connected'),
      },
    );

    _activeSub = channel.stream.listen(
      (raw) => _handleFrame(channel, raw),
      onDone: () {
        AppLogger.instance.event(
          LogEvents.toolsHarnessTrace,
          fields: {
            'operation': LogValue.token('control_socket'),
            'phase': LogValue.token('disconnected'),
          },
        );
        _activeChannel = null;
        _activeSub = null;
      },
      onError: (e, st) {
        AppLogger.instance.event(
          LogEvents.toolsHarnessDegraded,
          fields: {'operation': LogValue.token('control_socket')},
          error: e,
        );
      },
      cancelOnError: false,
    );
  }

  Future<void> _handleFrame(WebSocketChannel channel, dynamic raw) async {
    Map<String, dynamic>? request;
    var requestError = false;
    try {
      request =
          (raw is String ? jsonDecode(raw) : null) as Map<String, dynamic>?;
    } on FormatException {
      // Malformed agent-test request payload; null triggers error reply.
      requestError = true;
      request = null;
    } on TypeError {
      requestError = true;
      request = null;
    }
    if (request == null || requestError) {
      channel.sink.add(
        jsonEncode({
          'error': {'code': 'bad_request', 'message': 'invalid JSON frame'},
        }),
      );
      return;
    }

    channel.sink.add(jsonEncode(await _handleRequest(request)));
  }

  @visibleForTesting
  Future<Map<String, dynamic>> handleRequestForTesting(
    Map<String, dynamic> request,
  ) {
    return _handleRequest(request);
  }

  Future<Map<String, dynamic>> _handleRequest(
    Map<String, dynamic> request,
  ) async {
    final id = request['id'];
    final rawMethod = request['method'];
    final rawParams = request['params'];
    if (rawMethod is! String ||
        rawMethod.isEmpty ||
        (rawParams != null && rawParams is! Map<String, dynamic>)) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessDegraded,
        fields: asyncFailureFields(
          const FormatException('Invalid RPC envelope'),
          source: 'debug_control_server',
          operation: 'invalid_rpc_envelope',
          category: 'agent',
        ),
        error: const FormatException('Invalid RPC envelope'),
        releaseVisible: true,
      );
      return {
        'id': id,
        'error': {'code': 'bad_request', 'message': 'invalid RPC envelope'},
      };
    }
    final method = rawMethod;
    final params =
        rawParams as Map<String, dynamic>? ?? const <String, dynamic>{};

    sessionLogger.writeSession('command', {
      'id': id,
      'method': method,
      'params': params,
    });

    if (_isMutating(method) && sessionLogger.tokenCapExceeded) {
      return {
        'id': id,
        'error': {
          'code': 'token_cap_exceeded',
          'message':
              'session token cap reached (${sessionLogger.tokensUsed} / ${sessionLogger.tokenCap})',
        },
      };
    }

    try {
      final result = await _dispatch(method, params);
      final resultSummary = result is Map<String, dynamic>
          ? _sessionResultSummary(method, result)
          : null;
      sessionLogger.writeSession('response', {
        'id': id,
        'method': method,
        'ok': true,
        'resultSummary': ?resultSummary,
      });
      return {'id': id, 'result': result};
    } catch (e, st) {
      final message = e.toString();
      sessionLogger.writeSession('response', {
        'id': id,
        'method': method,
        'ok': false,
        'error': message,
      });
      if (kDebugMode) debugPrintStack(stackTrace: st, label: 'DebugControl');
      return {
        'id': id,
        'error': {'code': 'method_failed', 'message': message},
      };
    }
  }

  bool _isMutating(String? method) {
    return method == 'app.tap' ||
        method == 'app.type' ||
        method == 'app.key' ||
        method == 'app.scroll' ||
        method == 'app.route' ||
        method == 'app.rapidTap' ||
        method == 'app.createAnonAccount' ||
        method == 'app.signOut' ||
        method == 'app.signInWithRecoveryPhrase' ||
        method == 'app.deleteAccount' ||
        method == 'app.forceSync' ||
        method == 'app.setActiveModel' ||
        method == 'app.createSystemPrompt' ||
        method == 'app.setAgentPermission' ||
        method == 'app.setAgentAutonomy' ||
        method == 'app.cancelStream' ||
        method == 'app.createBackup' ||
        method == 'app.restoreBackup' ||
        method == 'app.simulateNetworkDrop';
  }

  Future<Object?> _dispatch(String? method, Map<String, dynamic> params) async {
    switch (method) {
      case 'app.start':
        return _appStart(params);
      case 'app.stop':
        return _appStop();
      case 'app.observe':
        return _appObserve(params);
      case 'app.tap':
        return _appTap(params);
      case 'app.type':
        return _appType(params);
      case 'app.key':
        return _appKey(params);
      case 'app.scroll':
        return _appScroll(params);
      case 'app.route':
        return _appRoute(params);
      case 'app.read':
        return _appRead(params);
      case 'app.networkRecord':
        return _appNetworkRecord(params);
      case 'app.clearState':
        return _appClearState();
      case 'app.cleanupRemoteState':
        return _appCleanupRemoteState();
      case 'app.reportFinding':
        return _appReportFinding(params);
      // ───── v2 additions ─────
      case 'app.setScenario':
        return _appSetScenario(params);
      case 'app.recordInvariant':
        return _appRecordInvariant(params);
      case 'app.readLogSlice':
        return _appReadLogSlice(params);
      case 'app.reportLoggingSuggestion':
        return _appReportLoggingSuggestion(params);
      case 'app.createAnonAccount':
        return _appCreateAnonAccount();
      case 'app.signOut':
        return _appSignOut(params);
      case 'app.signInWithRecoveryPhrase':
        return _appSignInWithRecoveryPhrase(params);
      case 'app.getRecoveryPhrase':
        return _appGetRecoveryPhrase();
      case 'app.deleteAccount':
        return _appDeleteAccount(params);
      case 'app.forceSync':
        return _appForceSync(params);
      case 'app.waitFor':
        return _appWaitFor(params);
      // ───── v3 additions ─────
      case 'app.readToolData':
        return _appReadToolData(params);
      case 'app.readCostEvents':
        return _appReadCostEvents(params);
      case 'app.sumCostEvents':
        return _appSumCostEvents(params);
      case 'app.fetchAccountUsage':
        return _appFetchAccountUsage();
      case 'app.fetchGenerationInfo':
        return _appFetchGenerationInfo(params);
      case 'app.rapidTap':
        return _appRapidTap(params);
      case 'app.setActiveModel':
        return _appSetActiveModel(params);
      case 'app.setActiveModelByKey':
        return _appSetActiveModelByKey(params);
      case 'app.createSystemPrompt':
        return _appCreateSystemPrompt(params);
      case 'app.setAgentPermission':
        return _appSetAgentPermission(params);
      case 'app.setAgentAutonomy':
        return _appSetAgentAutonomy(params);
      case 'app.cancelStream':
        return _appCancelStream(params);
      case 'app.createBackup':
        return _appCreateBackup(params);
      case 'app.restoreBackup':
        return _appRestoreBackup(params);
      case 'app.simulateNetworkDrop':
        return _appSimulateNetworkDrop(params);
      default:
        throw 'unknown method: $method';
    }
  }

  // ───── Method handlers ─────

  Future<Map<String, dynamic>> _appStart(Map<String, dynamic> params) async {
    final reset = params['reset'] == true;
    final tokenCap = params['tokenCap'];
    if (tokenCap != null && tokenCap is! int) {
      const error = FormatException('tokenCap must be a positive integer');
      AppLogger.instance.event(
        LogEvents.toolsHarnessDegraded,
        fields: asyncFailureFields(
          error,
          source: 'debug_control_server',
          operation: 'invalid_token_cap',
          category: 'agent',
        ),
        error: error,
        releaseVisible: true,
      );
      throw error;
    }
    final scenario = params['scenario'] as String?;
    if (!sessionLogger.isActive) stepRecorder.clearLogBounds();
    final id = await sessionLogger.start(
      tokenCap: tokenCap as int?,
      scenario: scenario,
    );
    if (scenario != null && sessionLogger.scenario != scenario) {
      // Session was already running (multi-call to start), but caller
      // wants a different scenario — update tag for subsequent steps.
      sessionLogger.setScenario(scenario);
    }
    if (reset) {
      await _clearStateInternal();
      // Let Riverpod's invalidations + Drift's listeners settle before
      // returning. Without this, an immediate `app.observe` can snapshot
      // the previous scenario's sidebar (the conversation list still
      // holds cached rows for one frame). Two frames matches the
      // settle pattern in `WidgetInspector.snapshot()`.
      await WidgetsBinding.instance.endOfFrame;
      await WidgetsBinding.instance.endOfFrame;
    }
    return {
      'sessionId': id,
      'tokenCap': sessionLogger.tokenCap,
      'resetPerformed': reset,
      'scenario': sessionLogger.scenario,
    };
  }

  Future<Map<String, dynamic>> _appStop() async {
    // Auto-flush remote cleanup unless someone already ran it. This is
    // best-effort: if the network is gone the flush surfaces an error
    // but `app.stop` still completes so the manifest gets written.
    if (RemoteCleanupTracker.instance.hasAnythingToCleanUp &&
        !RemoteCleanupTracker.instance.hasBeenFlushed) {
      try {
        await RemoteCleanupTracker.instance.flush(
          auth: container.read(syncAuthProvider),
        );
      } catch (e) {
        AppLogger.instance.event(
          LogEvents.toolsHarnessDegraded,
          fields: {
            'operation': LogValue.token('app_stop'),
            'phase': LogValue.token('remote_cleanup'),
          },
          error: e,
        );
      }
    }
    accountLifecycleHandler.clearActivePhrase();
    await sessionLogger.stop();
    return {'ok': true};
  }

  Future<Map<String, dynamic>> _appObserve(Map<String, dynamic> params) async {
    final tree = params['includeTree'] != false;
    final shot = params['includeScreenshot'] != false;
    final snap = await widgetInspector.snapshot(
      withTree: tree,
      withScreenshot: shot,
    );
    sessionLogger.writeSession('observation', snap);
    return {
      'sessionId': sessionLogger.sessionId,
      'tokensUsed': sessionLogger.tokensUsed,
      'tokenCap': sessionLogger.tokenCap,
      'tokenCapExceeded': sessionLogger.tokenCapExceeded,
      ...snap,
    };
  }

  Future<Map<String, dynamic>> _appTap(Map<String, dynamic> params) async {
    final by = (params['by'] as String?) ?? 'key';
    final value = (params['value'] as String?) ?? '';
    if (value.isEmpty) throw 'tap.value required';
    await stepRecorder.run(
      action: 'tap',
      target: {'by': by, 'value': value},
      perform: () => inputDispatcher.tap(by: by, value: value),
    );
    return {'ok': true};
  }

  Future<Map<String, dynamic>> _appType(Map<String, dynamic> params) async {
    final text = (params['text'] as String?) ?? '';
    final submit = params['submit'] == true;
    await stepRecorder.run(
      action: 'type',
      target: {'length': text.length, 'submit': submit},
      perform: () => inputDispatcher.type(text: text, submit: submit),
    );
    return {'ok': true};
  }

  Future<Map<String, dynamic>> _appKey(Map<String, dynamic> params) async {
    final name = (params['key'] as String?) ?? '';
    if (name.isEmpty) throw 'key.key required';
    await stepRecorder.run(
      action: 'key',
      target: {'key': name},
      perform: () => inputDispatcher.key(name),
    );
    return {'ok': true};
  }

  Future<Map<String, dynamic>> _appScroll(Map<String, dynamic> params) async {
    final at = params['at'] as Map?;
    final delta = params['delta'] as Map?;
    if (at == null || delta == null) {
      throw 'scroll.at and scroll.delta required';
    }
    final atOffset = Offset(
      (at['x'] as num).toDouble(),
      (at['y'] as num).toDouble(),
    );
    final deltaOffset = Offset(
      (delta['x'] as num).toDouble(),
      (delta['y'] as num).toDouble(),
    );
    await stepRecorder.run(
      action: 'scroll',
      target: {
        'at': {'x': atOffset.dx, 'y': atOffset.dy},
        'delta': {'x': deltaOffset.dx, 'y': deltaOffset.dy},
      },
      perform: () => inputDispatcher.scroll(at: atOffset, delta: deltaOffset),
    );
    return {'ok': true};
  }

  Future<Map<String, dynamic>> _appRoute(Map<String, dynamic> params) async {
    final name = (params['name'] as String?) ?? '';
    if (name.isEmpty) throw 'route.name required';
    await stepRecorder.run(
      action: 'route',
      target: {'name': name},
      perform: () => inputDispatcher.route(name),
    );
    return {'ok': true};
  }

  Map<String, dynamic>? _sessionResultSummary(
    String? method,
    Map<String, dynamic> result,
  ) {
    final summary = <String, dynamic>{};
    switch (method) {
      case 'app.read':
        final db = result['db'];
        if (db is Map) {
          summary['dbTable'] = db['table']?.toString();
          final rows = db['rows'];
          if (rows is List) summary['rowCount'] = rows.length;
        }
        if (result.containsKey('provider')) {
          summary['providerReturned'] = true;
        }
        final pref = result['pref'];
        if (pref is Map) {
          summary['prefKey'] = pref['key']?.toString();
          summary['prefReturned'] = pref.containsKey('value');
        }
        final secureStorage = result['secureStorage'];
        if (secureStorage is Map) {
          final names = secureStorage['names'];
          if (names is List) summary['secureStorageNameCount'] = names.length;
        }
      case 'app.readToolData':
      case 'app.readCostEvents':
        final count = result['count'];
        if (count is num) {
          summary['rowCount'] = count.toInt();
        } else if (result['rows'] is List) {
          summary['rowCount'] = (result['rows'] as List).length;
        }
      case 'app.sumCostEvents':
        for (final key in const ['count', 'cost', 'searchCost', 'totalCost']) {
          final value = result[key];
          if (value is num) summary[key] = value;
        }
      case 'app.fetchAccountUsage':
        for (final key in const [
          'available',
          'reason',
          'usage',
          'usageDaily',
          'availableBalance',
        ]) {
          final value = result[key];
          if (value == null ||
              value is num ||
              value is bool ||
              value is String) {
            summary[key] = value;
          }
        }
      default:
        return null;
    }
    summary.removeWhere((_, value) => value == null);
    return summary.isEmpty ? null : summary;
  }

  Future<Map<String, dynamic>> _appRead(Map<String, dynamic> params) async {
    final result = <String, dynamic>{};
    final providerName = params['provider'] as String?;
    final dbTable = params['dbTable'] as String?;
    final prefKey = params['prefKey'] as String?;
    final secureStorageNames = params['secureStorageNames'] == true;

    if (providerName != null) {
      result['provider'] = await stateInspector.readProvider(providerName);
    }
    if (dbTable != null) {
      final limit = (params['limit'] as num?)?.toInt() ?? 50;
      result['db'] = {
        'table': dbTable,
        'rows': await stateInspector.queryDb(dbTable, limit: limit),
      };
    }
    if (prefKey != null) {
      result['pref'] = {
        'key': prefKey,
        'value': await stateInspector.readPref(prefKey),
      };
    }
    if (secureStorageNames) {
      result['secureStorageProviders'] = await stateInspector
          .listConfiguredProviders();
    }
    return result;
  }

  Future<Map<String, dynamic>> _appNetworkRecord(
    Map<String, dynamic> params,
  ) async {
    final verbose = params['verbose'] == true;
    final n = (params['forNextRequests'] as num?)?.toInt() ?? 0;
    sessionLogger.enableNetworkVerbose(verbose ? n : 0);
    return {'verbose': verbose, 'forNextRequests': verbose ? n : 0};
  }

  Future<Map<String, dynamic>> _appClearState() async {
    await _clearStateInternal();
    return {'ok': true};
  }

  Future<void> _clearStateInternal() async {
    final db = container.read(databaseProvider);
    // Use typed deletes (not customStatement) so Drift's update notifier
    // fires and any active `query.watch()` streams — including the
    // sidebar's conversationsProvider — re-emit empty lists. Raw SQL
    // through customStatement bypasses the notifier and leaves stale
    // cached values in the UI. Order respects FK cascades.
    await db
        .transaction(() async {
          await db.delete(db.costEvents).go();
          await db.delete(db.subscriptionCache).go();
          await db.delete(db.syncQueue).go();
          await db.delete(db.syncState).go();
          await db.deleteAllConversationDataCascade();
          await db.delete(db.systemPrompts).go();
          await db.delete(db.folders).go();
        })
        .onError(
          (error, stackTrace) => Error.throwWithStackTrace(
            _ClearStateDatabaseException(error.runtimeType.toString()),
            stackTrace,
          ),
        );

    final prefs = await SharedPreferences.getInstance();
    await prefs.clear();

    // Invalidate the in-memory state holders that don't auto-rebind
    // after prefs.clear(). Stream/family providers backed by the DB
    // refresh themselves through the typed-delete notifications above
    // and don't need explicit invalidation.
    container.invalidate(onboardingCompletedProvider);
    container.invalidate(selectedModelKeyProvider);
    container.invalidate(lastUsedModelProvider);
    container.invalidate(recentModelsProvider);
    container.invalidate(pendingSystemPromptProvider);
    container.invalidate(defaultSystemPromptProvider);

    AppLogger.instance.event(
      LogEvents.toolsHarnessOk,
      fields: {
        'operation': LogValue.token('state_clear'),
        'phase': LogValue.token('database_and_preferences'),
      },
    );
  }

  Future<Map<String, dynamic>> _appCleanupRemoteState() async {
    final tracker = RemoteCleanupTracker.instance;
    if (!tracker.hasAnythingToCleanUp) {
      AppLogger.instance.event(
        LogEvents.toolsHarnessTrace,
        fields: {
          'operation': LogValue.token('remote_cleanup'),
          'phase': LogValue.token('nothing_tracked'),
        },
      );
      return {'attempted': false, 'reason': 'nothing_tracked'};
    }
    final summary = await tracker.flush(auth: container.read(syncAuthProvider));
    AppLogger.instance.event(
      LogEvents.toolsHarnessOk,
      fields: {
        'operation': LogValue.token('remote_cleanup'),
        'succeeded': LogValue.flag(summary['succeeded'] == true),
        'verified': LogValue.flag(summary['verified'] == true),
      },
    );
    return summary;
  }

  Future<Map<String, dynamic>> _appReportFinding(
    Map<String, dynamic> params,
  ) async {
    sessionLogger.writeFinding(
      severity: (params['severity'] as String?) ?? 'minor',
      area: (params['area'] as String?) ?? 'unspecified',
      description: (params['description'] as String?) ?? '',
      repro: (params['repro'] as List?)?.map((e) => e.toString()).toList(),
      snapshotPath: params['snapshotPath'] as String?,
    );
    return {'ok': true};
  }

  // ───── v2 method handlers ─────

  Future<Map<String, dynamic>> _appSetScenario(
    Map<String, dynamic> params,
  ) async {
    final name = params['name'] as String?;
    sessionLogger.setScenario(name);
    return {'ok': true, 'scenario': sessionLogger.scenario};
  }

  Future<Map<String, dynamic>> _appRecordInvariant(
    Map<String, dynamic> params,
  ) async {
    final name = (params['name'] as String?) ?? '';
    if (name.isEmpty) throw 'recordInvariant.name required';
    final status = (params['status'] as String?) ?? 'pass';
    if (!{'pass', 'fail', 'skip'}.contains(status.toLowerCase())) {
      throw 'recordInvariant.status must be pass | fail | skip';
    }
    sessionLogger.recordInvariant(
      name: name,
      status: status,
      expected: params['expected'],
      actual: params['actual'],
      details: params['details'] as String?,
    );
    return {'ok': true, 'attachedToStep': sessionLogger.currentStep + 1};
  }

  Future<Map<String, dynamic>> _appReadLogSlice(
    Map<String, dynamic> params,
  ) async {
    final fromStep = (params['fromStepNumber'] as num?)?.toInt();
    final toStep = (params['toStepNumber'] as num?)?.toInt();
    final maxLines = (params['maxLines'] as num?)?.toInt() ?? 200;
    final start = fromStep == null ? null : stepRecorder.logStart(fromStep);
    final end = toStep == null ? null : stepRecorder.logEnd(toStep);
    if ((fromStep != null && start == null) ||
        (toStep != null && end == null) ||
        (fromStep != null && toStep != null && fromStep > toStep)) {
      throw ArgumentError('Unknown or reversed step range');
    }
    final result = ringBuffer.slice(
      fromSeq: start,
      toSeq: end,
      maxLines: maxLines,
    );
    return {'lines': result.lines, 'truncated': result.truncated};
  }

  Future<Map<String, dynamic>> _appReportLoggingSuggestion(
    Map<String, dynamic> params,
  ) async {
    final location = (params['location'] as String?) ?? '';
    final trigger = (params['trigger'] as String?) ?? '';
    final suggested = (params['suggested_log'] as String?) ?? '';
    final severity = (params['severity'] as String?) ?? 'minor';
    if (location.isEmpty || trigger.isEmpty || suggested.isEmpty) {
      throw 'reportLoggingSuggestion.{location, trigger, suggested_log} required';
    }
    final count = sessionLogger.writeLoggingSuggestion(
      location: location,
      trigger: trigger,
      suggestedLog: suggested,
      severity: severity,
    );
    return {'ok': true, 'count': count};
  }

  Future<Map<String, dynamic>> _appCreateAnonAccount() async {
    return await stepRecorder.run(
          action: 'createAnonAccount',
          perform: () => accountLifecycleHandler.createAnonAccount(),
        )
        as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _appSignOut(Map<String, dynamic> params) async {
    final global = params['global'] == true;
    return await stepRecorder.run(
          action: 'signOut',
          target: {'global': global},
          perform: () => accountLifecycleHandler.signOut(global: global),
        )
        as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _appSignInWithRecoveryPhrase(
    Map<String, dynamic> params,
  ) async {
    final phrase = params['phrase'];
    if (phrase == null) throw 'signInWithRecoveryPhrase.phrase required';
    return await stepRecorder.run(
          action: 'signInWithRecoveryPhrase',
          target: {'phrase': '[REDACTED 12 words]'},
          perform: () =>
              accountLifecycleHandler.signInWithRecoveryPhrase(phrase: phrase),
        )
        as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _appGetRecoveryPhrase() async {
    // Not run through step recorder — purely a read, never mutates state,
    // and we don't want the phrase to land in screenshots/log slice.
    return accountLifecycleHandler.getRecoveryPhrase();
  }

  Future<Map<String, dynamic>> _appDeleteAccount(
    Map<String, dynamic> params,
  ) async {
    final wipeRemote = params['wipeRemote'] != false;
    final verify = params['verify'] != false;
    return await stepRecorder.run(
          action: 'deleteAccount',
          target: {'wipeRemote': wipeRemote, 'verify': verify},
          perform: () => accountLifecycleHandler.deleteAccount(
            wipeRemote: wipeRemote,
            verify: verify,
            onLocalClear: _clearStateInternal,
          ),
        )
        as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _appForceSync(
    Map<String, dynamic> params,
  ) async {
    final timeoutMs = (params['timeoutMs'] as num?)?.toInt() ?? 30000;
    return await stepRecorder.run(
          action: 'forceSync',
          target: {'timeoutMs': timeoutMs},
          perform: () => _runForceSync(timeoutMs: timeoutMs),
        )
        as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _runForceSync({required int timeoutMs}) async {
    final syncService = container.read(syncServiceProvider);
    final start = DateTime.now().millisecondsSinceEpoch;
    final result = await syncService.sync().timeout(
      Duration(milliseconds: timeoutMs),
      onTimeout: () => throw 'forceSync: timed out after ${timeoutMs}ms',
    );
    final durationMs = DateTime.now().millisecondsSinceEpoch - start;
    return debugForceSyncResultPayload(
      result,
      durationMs: durationMs,
      finalState: syncService.currentStatus.state.name,
    );
  }

  Future<Map<String, dynamic>> _appWaitFor(Map<String, dynamic> params) async {
    final predicate = (params['predicate'] as String?) ?? '';
    final timeoutMs = (params['timeoutMs'] as num?)?.toInt() ?? 10000;
    final start = DateTime.now().millisecondsSinceEpoch;
    final deadline = start + timeoutMs;

    Future<bool> checkOnce() async {
      switch (predicate) {
        case 'sync_idle':
          final state = container
              .read(syncServiceProvider)
              .currentStatus
              .state
              .name;
          return state == 'idle';
        case 'route_is':
          final expected = (params['route'] as String?) ?? '';
          final snap = await widgetInspector.snapshot(
            withTree: false,
            withScreenshot: false,
          );
          return snap['route'] == expected;
        case 'text_visible':
          final expected = (params['text'] as String?) ?? '';
          return widgetInspector.containsText(expected);
        case 'widget_appeared':
          final expectedKey = (params['key'] as String?) ?? '';
          return widgetInspector.containsKey(expectedKey);
        default:
          throw 'waitFor: unknown predicate "$predicate"';
      }
    }

    while (DateTime.now().millisecondsSinceEpoch < deadline) {
      final hit = await checkOnce();
      if (hit) {
        return {
          'ok': true,
          'durationMs': DateTime.now().millisecondsSinceEpoch - start,
        };
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    return {
      'ok': false,
      'durationMs': DateTime.now().millisecondsSinceEpoch - start,
      'reason': 'timeout',
    };
  }

  // ───── v3 method handlers ─────

  Future<Map<String, dynamic>> _appReadToolData(
    Map<String, dynamic> params,
  ) async {
    final convId = (params['conversationId'] as num?)?.toInt();
    final category = params['category'] as String?;
    final includeDeleted = params['includeDeleted'] == true;
    final limit = (params['limit'] as num?)?.toInt() ?? 50;
    final rows = await stateInspector.readToolData(
      conversationId: convId,
      category: category,
      includeDeleted: includeDeleted,
      limit: limit,
    );
    return {'rows': rows, 'count': rows.length};
  }

  Future<Map<String, dynamic>> _appReadCostEvents(
    Map<String, dynamic> params,
  ) async {
    final convSyncId = params['conversationSyncId'] as String?;
    final msgSyncId = params['messageSyncId'] as String?;
    final genId = params['generationId'] as String?;
    final modelId = params['modelId'] as String?;
    final limit = (params['limit'] as num?)?.toInt() ?? 50;
    final rows = await stateInspector.readCostEvents(
      conversationSyncId: convSyncId,
      messageSyncId: msgSyncId,
      generationId: genId,
      modelId: modelId,
      limit: limit,
    );
    return {'rows': rows, 'count': rows.length};
  }

  Future<Map<String, dynamic>> _appSumCostEvents(
    Map<String, dynamic> params,
  ) async {
    final convSyncId = params['conversationSyncId'] as String?;
    final sinceIso = params['sinceCreatedAt'] as String?;
    DateTime? since;
    if (sinceIso != null && sinceIso.isNotEmpty) {
      since = DateTime.tryParse(sinceIso);
      if (since == null) {
        throw 'sumCostEvents.sinceCreatedAt: invalid ISO-8601 timestamp';
      }
    }
    return stateInspector.sumCostEvents(
      conversationSyncId: convSyncId,
      sinceCreatedAt: since,
    );
  }

  Future<Map<String, dynamic>> _appFetchAccountUsage() async {
    return usageHandler.fetchAccountUsage();
  }

  Future<Map<String, dynamic>> _appFetchGenerationInfo(
    Map<String, dynamic> params,
  ) async {
    final id = (params['generationId'] as String?) ?? '';
    if (id.isEmpty) throw 'fetchGenerationInfo.generationId required';
    return usageHandler.fetchGenerationInfo(id);
  }

  Future<Map<String, dynamic>> _appRapidTap(Map<String, dynamic> params) async {
    final by = (params['by'] as String?) ?? 'key';
    final value = (params['value'] as String?) ?? '';
    if (value.isEmpty) throw 'rapidTap.value required';
    final count = (params['count'] as num?)?.toInt() ?? 3;
    final delayMs = (params['delayMs'] as num?)?.toInt() ?? 50;
    await stepRecorder.run(
      action: 'rapidTap',
      target: {'by': by, 'value': value, 'count': count, 'delayMs': delayMs},
      perform: () => inputDispatcher.rapidTap(
        by: by,
        value: value,
        count: count,
        delayMs: delayMs,
      ),
    );
    return {'ok': true};
  }

  Future<Map<String, dynamic>> _appSetActiveModel(
    Map<String, dynamic> params,
  ) async {
    final convId = (params['conversationId'] as num?)?.toInt();
    final modelId = (params['modelId'] as String?) ?? '';
    final providerId = (params['providerId'] as String?) ?? '';
    if (convId == null) throw 'setActiveModel.conversationId required';
    if (modelId.isEmpty) throw 'setActiveModel.modelId required';
    if (providerId.isEmpty) throw 'setActiveModel.providerId required';
    return await stepRecorder.run(
          action: 'setActiveModel',
          target: {
            'conversationId': convId,
            'modelId': modelId,
            'providerId': providerId,
          },
          perform: () => chatLifecycleHandler.setActiveModel(
            conversationId: convId,
            modelId: modelId,
            providerId: providerId,
          ),
        )
        as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _appSetActiveModelByKey(
    Map<String, dynamic> params,
  ) async {
    final modelKey = (params['modelKey'] as String?) ?? '';
    if (modelKey.isEmpty) throw 'setActiveModelByKey.modelKey required';
    return await stepRecorder.run(
          action: 'setActiveModelByKey',
          target: {'modelKey': modelKey},
          perform: () =>
              chatLifecycleHandler.setActiveModelByKey(modelKey: modelKey),
        )
        as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _appCreateSystemPrompt(
    Map<String, dynamic> params,
  ) async {
    final name = (params['name'] as String?) ?? '';
    final content = (params['content'] as String?) ?? '';
    return await stepRecorder.run(
          action: 'createSystemPrompt',
          target: {'name': name, 'contentLength': content.length},
          perform: () => chatLifecycleHandler.createSystemPrompt(
            name: name,
            content: content,
            icon: params['icon'] as String?,
          ),
        )
        as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _appSetAgentPermission(
    Map<String, dynamic> params,
  ) async {
    final runId = (params['runId'] as num?)?.toInt();
    final category = agentPermissionCategoryFromJson(
      params['category']?.toString(),
    );
    final decision = params['decision']?.toString();
    if (runId == null) throw 'setAgentPermission.runId required';
    if (category == null) {
      throw 'setAgentPermission.category must be a known agent permission';
    }
    if (decision != 'allow' && decision != 'deny') {
      throw 'setAgentPermission.decision must be allow | deny';
    }
    return await stepRecorder.run(
          action: 'setAgentPermission',
          target: {
            'runId': runId,
            'category': category.jsonName,
            'decision': decision,
          },
          perform: () async {
            final service = container.read(agentPermissionServiceProvider);
            final result = decision == 'allow'
                ? await service.allowOnceForRun(
                    runId: runId,
                    category: category,
                  )
                : await service.denyForRun(runId: runId, category: category);
            final metadata = container
                .read(agentRunRepositoryProvider)
                .decodeMetadata(result.run.metadata);
            final state = AgentPermissionState.fromRunMetadata(metadata);
            AppLogger.instance.event(
              LogEvents.toolsHarnessOk,
              fields: {
                'operation': LogValue.token('agent_permission_set'),
                'runRef': LogValue.ref(LogRef.rowId(runId)),
                'permissionCategory': LogValue.token(category.jsonName),
                'decision': LogValue.token(decision!),
                'applied': LogValue.flag(result.applied),
                'status': LogValue.name(result.status),
              },
            );
            return {
              'ok': true,
              'runId': result.run.id,
              'category': category.jsonName,
              'decision': decision,
              'applied': result.applied,
              'status': result.status.name,
              'grants': state.grants.map((item) => item.jsonName).toList()
                ..sort(),
              'denials': state.denials.map((item) => item.jsonName).toList()
                ..sort(),
              'pending': state.pendingRequests
                  .map((request) => request.category.jsonName)
                  .toList(growable: false),
            };
          },
        )
        as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _appSetAgentAutonomy(
    Map<String, dynamic> params,
  ) async {
    final runId = (params['runId'] as num?)?.toInt();
    final mode = AgentAutonomyMode.tryFromJson(params['mode']);
    if (runId == null) throw 'setAgentAutonomy.runId required';
    if (mode == null) throw 'setAgentAutonomy.mode must be a known mode';
    return await stepRecorder.run(
          action: 'setAgentAutonomy',
          target: {'runId': runId, 'mode': mode.jsonName},
          perform: () async {
            final repository = container.read(agentRunRepositoryProvider);
            final run = await repository.getRun(runId);
            final old = AgentPermissionState.fromRunMetadata(
              repository.decodeMetadata(run.metadata),
            );
            final seed = agentPermissionStateForAutonomy(mode);
            final updated = await repository.updatePermissionState(
              id: runId,
              permissionState: AgentPermissionState(
                autonomy: mode,
                grants: seed.grants,
                askFirst: seed.askFirst,
                denials: old.denials,
                scopedGrants: old.scopedGrants,
                scopedDenials: old.scopedDenials,
                pendingRequests: old.pendingRequests,
              ),
            );
            return {'ok': true, 'runId': updated.id, 'mode': mode.jsonName};
          },
        )
        as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _appCancelStream(
    Map<String, dynamic> params,
  ) async {
    final convId = (params['conversationId'] as num?)?.toInt();
    if (convId == null) throw 'cancelStream.conversationId required';
    return await stepRecorder.run(
          action: 'cancelStream',
          target: {'conversationId': convId},
          perform: () =>
              chatLifecycleHandler.cancelStream(conversationId: convId),
        )
        as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _appCreateBackup(
    Map<String, dynamic> params,
  ) async {
    final destination = (params['destination'] as String?) ?? '';
    return await stepRecorder.run(
          action: 'createBackup',
          target: {
            'destination': destination,
            'includeApiKeys': params['includeApiKeys'] == true,
            'includeAttachments': params['includeAttachments'] != false,
            'includeSettings': params['includeSettings'] != false,
            'encrypted':
                (params['securityKey'] as String?)?.isNotEmpty ?? false,
          },
          perform: () => backupTestHandler.createBackup(
            destination: destination,
            includeApiKeys: params['includeApiKeys'] == true,
            includeAttachments: params['includeAttachments'] != false,
            includeSettings: params['includeSettings'] != false,
            includeSystemPrompts: params['includeSystemPrompts'] != false,
            includeConversations: params['includeConversations'] != false,
            securityKey: params['securityKey'] as String?,
          ),
        )
        as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _appRestoreBackup(
    Map<String, dynamic> params,
  ) async {
    final src = (params['sourcePath'] as String?) ?? '';
    return await stepRecorder.run(
          action: 'restoreBackup',
          target: {
            'sourcePath': src,
            'encrypted':
                (params['securityKey'] as String?)?.isNotEmpty ?? false,
          },
          perform: () => backupTestHandler.restoreBackup(
            sourcePath: src,
            securityKey: params['securityKey'] as String?,
          ),
        )
        as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _appSimulateNetworkDrop(
    Map<String, dynamic> params,
  ) async {
    final target = (params['target'] as String?) ?? '';
    if (target.isEmpty) throw 'simulateNetworkDrop.target required';
    final clear = params['clear'] == true;
    if (clear) {
      final cleared = NetworkSimulator.instance.clear();
      return {'ok': true, 'cleared': cleared};
    }
    final durationMs = (params['durationMs'] as num?)?.toInt() ?? 5000;
    final disarmAt = NetworkSimulator.instance.arm(
      target: target,
      durationMs: durationMs,
    );
    return {
      'ok': true,
      'target': target,
      'durationMs': durationMs,
      'disarmAt': disarmAt.toIso8601String(),
      'activeRules': NetworkSimulator.instance.describe(),
    };
  }
}
