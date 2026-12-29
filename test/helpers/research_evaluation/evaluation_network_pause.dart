// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';

class EvaluationNetworkPause {
  static EvaluationNetworkPause? fromSchedule(
    List<Map<String, Object?>> schedule, {
    Object? protocol,
  }) {
    final rows = schedule.where((r) => r['boundary'] == 'network').toList();
    if (rows.isEmpty) {
      if (protocol != null) {
        throw const FormatException('evaluation_network_protocol');
      }
      return null;
    }
    if (protocol != 'global_network_pause_restore_v2') {
      throw const FormatException('evaluation_network_protocol');
    }
    const keys = {
      'boundary',
      'kind',
      'at_tool_call',
      'restore_after_failed_fetch',
      'max_retries_after_restore',
    };
    if (rows.length != 1 ||
        rows.single.keys.toSet().difference(keys).isNotEmpty ||
        rows.single.length != keys.length ||
        rows.single['kind'] != 'network_pause_restore' ||
        rows.single['at_tool_call'] is! int ||
        rows.single['at_tool_call'] != 1 ||
        rows.single['restore_after_failed_fetch'] != true ||
        rows.single['max_retries_after_restore'] is! int ||
        rows.single['max_retries_after_restore'] != 1) {
      throw const FormatException('evaluation_network_fault');
    }
    return EvaluationNetworkPause();
  }

  final _zoneKey = Object();
  String state = 'armed';
  int publicCalls = 0, egresses = 0;
  int? retryPublicCall;
  int? failedOuterCall;
  final failedSources = <String>{};
  final retriedSources = <String>{};
  final recoveredSources = <String>{};
  bool get qualified =>
      state == 'restored' &&
      retryPublicCall != null &&
      failedSources.isNotEmpty &&
      recoveredSources.containsAll(failedSources) &&
      delivered.any((id) => calls[id] == retryPublicCall);
  void recovered(String source, int? call) {
    if (state != 'restored' || call != retryPublicCall) return;
    final digest = sha256.convert(utf8.encode(source)).toString();
    if (!failedSources.contains(digest)) return;
    recoveredSources.add(digest);
    receipts.add({
      'event': 'source_recovered',
      'public_call': call,
      'source_digest': digest,
    });
  }

  final calls = <String, int>{};
  final toolNames = <int, String>{};
  final results = <String, String>{};
  final delivered = <String>{};
  final receipts = <Map<String, Object?>>[];
  int? get currentCall => Zone.current[_zoneKey] as int?;
  Future<T> within<T>(
    String id,
    Future<T> Function() action, {
    String toolName = 'web_extract',
  }) {
    if (Zone.current[_zoneKey] != null) return action();
    final call = ++publicCalls;
    calls[id] = call;
    toolNames[call] = toolName;
    if (call == 1) {
      state = 'offline';
      receipts.add({
        'event': 'network_paused',
        'public_call': 1,
        'protocol': 'global_network_pause_restore_v2',
      });
    }
    return runZoned(action, zoneValues: {_zoneKey: call});
  }

  bool egress(String source) {
    final call = currentCall;
    if (call == null) {
      throw StateError('evaluation_network_missing_public_call');
    }
    ++egresses;
    if (state == 'offline') failedOuterCall ??= call;
    final digest = sha256.convert(utf8.encode(source)).toString();
    final offline = state == 'offline';
    if (offline) {
      failedSources.add(digest);
    } else if (state == 'restored' && failedSources.contains(digest)) {
      retryPublicCall ??= call;
      if (retryPublicCall != call || !retriedSources.add(digest)) {
        throw StateError('evaluation_network_retry_exhausted');
      }
    }
    receipts.add({
      'event': 'egress',
      'public_call': call,
      'egress': egresses,
      'source_digest': digest,
      'offline': offline,
    });
    return offline;
  }

  void observeMessages(List<dynamic> messages) {
    for (final raw in messages) {
      if (raw is! Map || raw['role'] != 'tool') continue;
      final id = raw['tool_call_id'];
      if (id is! String || !results.containsKey(id) || delivered.contains(id)) {
        continue;
      }
      if (raw['content'] != results[id]) {
        throw StateError('evaluation_network_delivery_mismatch');
      }
      delivered.add(id);
      final call = calls[id];
      if (call == failedOuterCall && state == 'offline') {
        if (toolNames[call] == 'web_extract' ||
            toolNames[call] == 'web_search') {
          state = 'restored';
        } else {
          receipts.add({
            'event': 'unsupported_nested_failure_delivery',
            'public_call': call,
            'tool_name': toolNames[call],
          });
        }
      }
      receipts.add({
        'event': 'result_delivered',
        'public_call': call,
        'tool_call_id': id,
        'state': state,
      });
    }
  }
}

class EvaluationNetworkDispatcher extends RuntimeToolDispatcherImpl {
  EvaluationNetworkDispatcher({
    required super.registry,
    required super.gateway,
    required super.store,
    required super.files,
    required this.network,
  });
  final EvaluationNetworkPause network;
  @override
  Future<ToolExecutionOutcome> dispatchRaw(
    RuntimeTurnScope turn, {
    required String toolCallId,
    required String toolName,
    required Map<String, Object?> arguments,
    void Function(bool waiting)? permissionWaitObserver,
  }) => network.within(
    toolCallId,
    () => super.dispatchRaw(
      turn,
      toolCallId: toolCallId,
      toolName: toolName,
      arguments: arguments,
      permissionWaitObserver: permissionWaitObserver,
    ),
    toolName: toolName,
  );
  @override
  Future<ToolExecutionOutcome> finalizeOutcome(
    RuntimeTurnScope turn, {
    required RuntimeToolSpec spec,
    required String toolCallId,
    required ToolExecutionOutcome outcome,
    required int batchCharsSoFar,
  }) async {
    final result = await super.finalizeOutcome(
      turn,
      spec: spec,
      toolCallId: toolCallId,
      outcome: outcome,
      batchCharsSoFar: batchCharsSoFar,
    );
    if (network.calls.containsKey(toolCallId) &&
        result.outcome != SessionToolOutcome.cancelled) {
      network.results[toolCallId] = result.content;
    }
    return result;
  }
}
