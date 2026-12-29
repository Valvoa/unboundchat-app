// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/loop/tool_dispatcher.dart';
import 'evaluation_network_pause.dart';

class EvaluationDispatcherFault {
  EvaluationDispatcherFault._(this.kind, this.urls);
  static const protocol = 'native_public_dispatcher_arguments_v1';
  static EvaluationDispatcherFault? fromSchedule(
    List<Map<String, Object?>> schedule, {
    Object? declaredProtocol,
    Object? declaredUrls,
    List<String> knownUrls = const [],
  }) {
    final rows = schedule.where((r) => r['boundary'] == 'dispatcher').toList();
    if (rows.isEmpty) {
      if (declaredProtocol != null || declaredUrls != null) {
        throw const FormatException('evaluation_dispatcher_fault_protocol');
      }
      return null;
    }
    if (declaredProtocol != protocol || rows.length != 1) {
      throw const FormatException('evaluation_dispatcher_fault_protocol');
    }
    final row = rows.single;
    if (row.length != 3 ||
        !row.keys.toSet().containsAll({
          'boundary',
          'kind',
          'public_dispatcher_validation',
        }) ||
        !{
          'invalid_optional_argument',
          'excessive_batch',
        }.contains(row['kind']) ||
        row['public_dispatcher_validation'] != true) {
      throw const FormatException('evaluation_dispatcher_fault');
    }
    final kind = row['kind'] as String;
    final urls = <String>[];
    if (kind == 'excessive_batch') {
      if (declaredUrls is! List ||
          declaredUrls.length != 6 ||
          declaredUrls.any((u) => u is! String || !knownUrls.contains(u)) ||
          declaredUrls.toSet().length != 6) {
        throw const FormatException('evaluation_dispatcher_fault_authority');
      }
      urls.addAll(declaredUrls.cast<String>());
    } else if (declaredUrls != null) {
      throw const FormatException('evaluation_dispatcher_fault_authority');
    }
    return EvaluationDispatcherFault._(kind, urls);
  }

  final String kind;
  final List<String> urls;
  final receipts = <Map<String, Object?>>[];
  final results = <String, String>{};
  int calls = 0;
  bool applied = false;
  String digest(Object? value) =>
      sha256.convert(utf8.encode(jsonEncode(value))).toString();
  Map<String, Object?> before(
    String name,
    Map<String, Object?> arguments,
    String id,
  ) {
    calls++;
    if (applied ||
        name !=
            (kind == 'invalid_optional_argument'
                ? 'read_file'
                : 'web_extract')) {
      return arguments;
    }
    final changed = (jsonDecode(jsonEncode(arguments)) as Map)
        .cast<String, Object?>();
    if (kind == 'invalid_optional_argument') {
      changed['offset'] = 'not_an_integer';
    } else {
      changed['urls'] = List<String>.of(urls);
    }
    applied = true;
    receipts.add({
      'boundary': 'dispatcher',
      'kind': kind,
      'applied': digest(arguments) != digest(changed),
      'argument_origin': digest(arguments) != digest(changed)
          ? 'injected'
          : 'model_already_faulty',
      'public_call': calls,
      'tool_call_id': id,
      'raw_model_arguments_sha256': digest(arguments),
      'dispatched_arguments_sha256': digest(changed),
      'injection_origin': 'declared_evaluation_boundary',
      'activation': 'first_matching_outer_public_dispatch',
      'original_tool_body_unchanged': true,
    });
    return changed;
  }

  void observeMessages(List<dynamic> messages) {
    for (final message in messages.whereType<Map>()) {
      final id = message['tool_call_id'];
      if (message['role'] != 'tool' || !results.containsKey(id)) continue;
      if (message['content'] != results[id]) {
        throw StateError('evaluation_dispatcher_result_mismatch');
      }
      receipts.singleWhere(
        (r) => r['tool_call_id'] == id,
      )['actual_tool_result_delivered'] = true;
    }
  }
}

class EvaluationArgumentDispatcher extends RuntimeToolDispatcherImpl {
  EvaluationArgumentDispatcher({
    required super.registry,
    required super.gateway,
    required super.store,
    required super.files,
    required this.fault,
    this.network,
  });
  static final _publicInvocation = Object();
  final EvaluationDispatcherFault fault;
  final EvaluationNetworkPause? network;
  @override
  Future<ToolExecutionOutcome> dispatchRaw(
    RuntimeTurnScope turn, {
    required String toolCallId,
    required String toolName,
    required Map<String, Object?> arguments,
    void Function(bool waiting)? permissionWaitObserver,
  }) {
    if (Zone.current[_publicInvocation] == true) {
      return super.dispatchRaw(
        turn,
        toolCallId: toolCallId,
        toolName: toolName,
        arguments: arguments,
        permissionWaitObserver: permissionWaitObserver,
      );
    }
    final changed = fault.before(toolName, arguments, toolCallId);
    Future<ToolExecutionOutcome> actual() => super.dispatchRaw(
      turn,
      toolCallId: toolCallId,
      toolName: toolName,
      arguments: changed,
      permissionWaitObserver: permissionWaitObserver,
    );
    return runZoned(
      () => network == null
          ? actual()
          : network!.within(toolCallId, actual, toolName: toolName),
      zoneValues: {_publicInvocation: true},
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
    if (result.outcome != SessionToolOutcome.cancelled) {
      if (fault.receipts.any((r) => r['tool_call_id'] == toolCallId)) {
        fault.results[toolCallId] = result.content;
        final receipt = fault.receipts.singleWhere(
          (r) => r['tool_call_id'] == toolCallId,
        );
        receipt['actual_dispatch_returned'] = true;
        receipt['actual_result_sha256'] = fault.digest(result.content);
      }
      if (network?.calls.containsKey(toolCallId) == true) {
        network!.results[toolCallId] = result.content;
      }
    }
    return result;
  }
}
