// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'evaluation_network_pause.dart';
import 'dart:convert';
import 'package:crypto/crypto.dart';

/// Only the selected provider body changes; native guards and parser remain real.
class SourceSearchFaultController {
  static const protocol = 'guarded_selected_provider_empty_search_v1';
  static SourceSearchFaultController? fromSchedule(
    List<Map<String, Object?>> rows,
    Object? declaredProtocol,
    Object? declaredScope,
  ) {
    final faults = rows.where((r) => r['boundary'] == 'search').toList();
    if (faults.isEmpty) {
      if (declaredProtocol != null || declaredScope != null) {
        throw const FormatException('evaluation_search_fault_protocol');
      }
      return null;
    }
    if (declaredProtocol != protocol ||
        declaredScope != 'direct_public_search_only' ||
        faults.length != 1) {
      throw const FormatException('evaluation_search_fault_protocol');
    }
    final row = faults.single;
    if (row.length != 4 ||
        row['kind'] != 'empty_search' ||
        row['at_tool_call'] is! int ||
        row['at_tool_call'] != 1 ||
        row['empty_result_count'] is! int ||
        row['empty_result_count'] != 1) {
      throw const FormatException('evaluation_search_fault');
    }
    return SourceSearchFaultController();
  }

  final results = <String, String>{};
  void observeMessages(List<dynamic> messages) {
    for (final message in messages.whereType<Map>()) {
      final id = message['tool_call_id'];
      if (message['role'] != 'tool' || !results.containsKey(id)) continue;
      if (message['content'] != results[id]) {
        throw StateError('evaluation_search_result_mismatch');
      }
      receipts.singleWhere(
        (r) => r['tool_call_id'] == id,
      )['actual_tool_result_delivered'] = true;
    }
  }

  int publicCalls = 0;
  String? callId;
  String? toolName;
  final observations = <Map<String, Object?>>[];
  bool consumed = false;
  final receipts = <Map<String, Object?>>[];
  void publicCall(String id, {String tool = 'web_search'}) {
    publicCalls++;
    callId = id;
    toolName = tool;
  }

  List<int>? selectedExaBody(String query) {
    if (publicCalls == 0 || consumed || toolName != 'web_search') return null;
    final bytes = utf8.encode(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 1,
        'result': {
          'content': [
            {
              'type': 'text',
              'text': 'No search results found. Please try a different query.',
            },
          ],
        },
      }),
    );
    consumed = true;
    receipts.add({
      'boundary': 'search',
      'kind': 'empty_search',
      'public_call': publicCalls,
      'tool_call_id': callId,
      'query_sha256': sha256.convert(utf8.encode(query)).toString(),
      'response_sha256': sha256.convert(bytes).toString(),
      'applied': true,
      'backend': 'exa_mcp',
      'fault_boundary': 'selected_exa_mcp_guarded_response_body',
      'intervention': 'authentic_no_results_sentinel',
      'recognized_native_empty_result': true,
    });
    return bytes;
  }

  List<int>? selectedBody(Uri uri) {
    if (publicCalls == 0 || consumed) return null;
    if (toolName != 'web_search') {
      observations.add({
        'event': 'unsupported_nested_search_delivery',
        'public_call': publicCalls,
        'tool_call_id': callId,
        'status': 'not_qualified',
      });
      return null;
    }
    if (uri.scheme != 'https' ||
        uri.host != 'lite.duckduckgo.com' ||
        uri.path != '/lite/' ||
        !uri.queryParameters.containsKey('q')) {
      return null;
    }
    consumed = true;
    final bytes = utf8.encode('<html><body>No results found</body></html>');
    receipts.add({
      'boundary': 'search',
      'kind': 'empty_search',
      'public_call': publicCalls,
      'tool_call_id': callId,
      'query_sha256': sha256
          .convert(utf8.encode(uri.queryParameters['q']!))
          .toString(),
      'response_sha256': sha256.convert(bytes).toString(),
      'applied': true,
      'fault_boundary': 'selected_ddg_lite_guarded_response_body',
    });
    return bytes;
  }
}

class SourceSearchFaultDispatcher extends RuntimeToolDispatcherImpl {
  SourceSearchFaultDispatcher({
    required super.registry,
    required super.gateway,
    required super.store,
    required super.files,
    required this.fault,
    this.network,
  });
  final SourceSearchFaultController fault;
  final EvaluationNetworkPause? network;
  static final _public = Object();
  @override
  Future<ToolExecutionOutcome> dispatchRaw(
    RuntimeTurnScope turn, {
    required String toolCallId,
    required String toolName,
    required Map<String, Object?> arguments,
    void Function(bool waiting)? permissionWaitObserver,
  }) {
    Future<ToolExecutionOutcome> actual() => super.dispatchRaw(
      turn,
      toolCallId: toolCallId,
      toolName: toolName,
      arguments: arguments,
      permissionWaitObserver: permissionWaitObserver,
    );
    if (Zone.current[_public] == true) return actual();
    fault.publicCall(toolCallId, tool: toolName);
    return runZoned(
      () => network == null
          ? actual()
          : network!.within(toolCallId, actual, toolName: toolName),
      zoneValues: {_public: true},
    );
  }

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
    if (result.outcome != SessionToolOutcome.cancelled &&
        fault.receipts.any((r) => r['tool_call_id'] == toolCallId)) {
      fault.results[toolCallId] = result.content;
    }
    if (network?.calls.containsKey(toolCallId) == true &&
        result.outcome != SessionToolOutcome.cancelled) {
      network!.results[toolCallId] = result.content;
    }
    return result;
  }
}
