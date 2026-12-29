// SPDX-License-Identifier: MIT
import 'evaluation_owned_reasoner.dart';
// Replaces model transport only. Tool execution stays in the production runtime.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'evaluation_context_compressor.dart';
import 'evaluation_tool_binding_turn.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';

import 'package:flutter_test/flutter_test.dart' show Fake;
import 'package:dio/dio.dart' show CancelToken;
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';

/// Receives exact production model input, including advertised function schemas.
typedef EvaluationReasoner =
    Future<Map<String, Object?>> Function(Map<String, Object?> request);

/// An external reasoner has retired; production retry admission must fail fast.
class EvaluationReasonerTerminated implements Exception {
  const EvaluationReasonerTerminated(this.code);
  final String code;
  @override
  String toString() => 'EvaluationReasonerTerminated($code)';
}

/// File transport for an own-auth reasoner; never connects to a model provider.
class AtomicEvaluationReasoner {
  AtomicEvaluationReasoner(
    this.directory, {
    this.timeout = const Duration(seconds: 90),
  });
  final Directory directory;
  final Duration timeout;

  Future<void> publish(String name, Map<String, Object?> value) async {
    await directory.create(recursive: true);
    final temporary = File('${directory.path}/$name.tmp');
    await temporary.writeAsString(jsonEncode(value), flush: true);
    await temporary.rename('${directory.path}/$name');
  }

  Future<Map<String, Object?>> call(Map<String, Object?> request) async {
    final sequence = request['sequence'] as int;
    final stem = 'model-${sequence.toString().padLeft(6, '0')}';
    final response = File('${directory.path}/$stem.response.json');
    if (await response.exists()) throw StateError('evaluation_stale_response');
    await _checkReasonerTerminal(request['run_id']);
    await publish('$stem.request.json', request);
    final elapsed = Stopwatch()..start();
    while (!await response.exists()) {
      await _checkReasonerTerminal(
        request['run_id'],
        committedResponse: response,
      );
      if (await response.exists()) break;
      if (await File('${directory.path}/terminal.json').exists()) {
        throw const AgentRunCancelledException();
      }
      if (elapsed.elapsed >= timeout) {
        throw TimeoutException('evaluation_reasoner_deadline');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    if (await response.length() > 1024 * 1024) {
      throw StateError('evaluation_response_bound');
    }
    Object? decoded;
    try {
      decoded = jsonDecode(await response.readAsString());
    } on FormatException {
      throw const FormatException('evaluation_response_json');
    }
    if (decoded is! Map ||
        decoded['version'] != 1 ||
        decoded['run_id'] != request['run_id'] ||
        decoded['sequence'] != sequence ||
        decoded['operation'] != 'model_response' ||
        decoded['payload'] is! Map) {
      throw StateError('evaluation_response_identity');
    }
    return (decoded['payload'] as Map).cast<String, Object?>();
  }

  Future<void> _checkReasonerTerminal(
    Object? runId, {
    File? committedResponse,
  }) async {
    final terminal = File('${directory.path}/reasoner-terminal.json');
    if (!await terminal.exists()) return;
    String code = 'evaluation_reasoner_terminated';
    if (await terminal.length() > 65536) {
      code = 'evaluation_reasoner_terminal_bound';
    } else {
      try {
        final value = jsonDecode(await terminal.readAsString());
        if (value is! Map ||
            value['version'] != 1 ||
            value['run_id'] != runId ||
            value['operation'] != 'reasoner_terminal' ||
            value['payload'] is! Map ||
            (value['payload'] as Map)['fatal'] != true) {
          code = 'evaluation_reasoner_terminal_identity';
        }
      } on FormatException {
        code = 'evaluation_reasoner_terminal_json';
      }
    }
    // The producer commits its final response before retiring. Recheck after
    // terminal I/O so that a response racing this poll keeps its actual result.
    if (committedResponse != null && await committedResponse.exists()) return;
    throw EvaluationReasonerTerminated(code);
  }
}

/// Immutable observation created only after actual owned response/ACK validation.
final class EvaluationRetiredModelResponse {
  EvaluationRetiredModelResponse._(
    this.request,
    this.response,
    this.turn,
    this.ack,
  );
  final Map<String, Object?> request;
  final Map<String, Object?> response;
  final TurnRequest turn;
  final Map<String, Object?> ack;
}

/// Returns copied content only; tools, completion and usage remain native.
typedef EvaluationResponseTransform =
    Future<String?> Function(EvaluationRetiredModelResponse observation);

class EvaluationModelService extends Fake implements AgentModelService {
  EvaluationModelService({
    required this.reasoner,
    required this.runId,
    this.maxCalls = 24,
    this.faults = const {},
    this.observeOutgoingMessages,
    this.beforeReasonerRequest,
    this.ownedReasoner,
    this.afterOwnedResponse,
  });
  final EvaluationResponseTransform? afterOwnedResponse;
  final EvaluationReasoner reasoner;
  final EvaluationOwnedReasoner? ownedReasoner;
  final String runId;
  final int maxCalls;
  final Map<int, String> faults;
  final void Function(List<dynamic>)? observeOutgoingMessages;
  final Future<void> Function(Map<String, Object?>, TurnRequest?)?
  beforeReasonerRequest;
  final faultReceipts = <Map<String, Object?>>[];
  final requests = <Map<String, Object?>>[];
  final usageReceipts = <Map<String, Object?>>[];
  final _reasonerCalls = <Future<Map<String, Object?>>>{};

  /// Joins controlled callbacks even after their native request was cancelled.
  Future<void> settleReasonerCallbacks() async {
    await Future.wait(_reasonerCalls.toList());
  }

  Future<Map<String, Object?>> _callReasoner(Map<String, Object?> request) {
    late final Future<Map<String, Object?>> pending;
    pending = Future.sync(() => reasoner(request)).whenComplete(() {
      _reasonerCalls.remove(pending);
    });
    _reasonerCalls.add(pending);
    return pending;
  }

  @override
  Stream<StreamingChunk> streamMessage({
    required String modelId,
    required List<ChatMessage> messages,
    dynamic transferPurpose,
    dynamic transferOperation,
    bool Function()? requestIsCurrent,
    String? freeTierPurpose,
    double? temperature,
    int? maxTokens,
    String? reasoningEffort,
    double? topP,
    int? topK,
    double? minP,
    double? topA,
    double? frequencyPenalty,
    double? presencePenalty,
    double? repetitionPenalty,
    int? seed,
    List<String>? stopSequences,
    bool supportsImageGeneration = false,
    bool zdrEnabled = false,
    bool webSearchEnabled = false,
    dynamic webSearchSettings,
    List<Map<String, dynamic>>? tools,
    dynamic serverTools,
    dynamic onServerToolActivity,
    dynamic promptCache,
    bool captureProviderReplay = false,
    dynamic cancelToken,
  }) {
    return _reply(
      messages,
      tools,
      cancelToken is CancelToken ? cancelToken : null,
      maxTokens,
      evaluationModelRequestKind,
      evaluationToolBindingTurn,
    );
  }

  Stream<StreamingChunk> _reply(
    List<ChatMessage> messages,
    List<Map<String, dynamic>>? tools,
    CancelToken? cancellation,
    int? maxTokens,
    String requestKind,
    TurnRequest? actualTurn,
  ) async* {
    void Function()? release;
    if (ownedReasoner != null) {
      if (cancellation == null || actualTurn == null) {
        throw StateError('evaluation_owned_reasoner_native_context');
      }
      release = await ownedReasoner!.acquire(cancellation, actualTurn);
    }
    try {
      if (maxTokens != null && (maxTokens < 1 || maxTokens > 1000000)) {
        throw const FormatException('evaluation_native_output_reservation');
      }
      if (requests.length >= maxCalls) {
        throw StateError('evaluation_model_call_bound');
      }
      if (ownedReasoner != null) {
        if (cancellation == null ||
            actualTurn == null ||
            !identical(actualTurn, evaluationToolBindingTurn) ||
            requestKind != evaluationModelRequestKind ||
            !ownedReasoner!.phases.contains(requestKind) ||
            (requestKind.startsWith('aux_') &&
                !evaluationAuxiliaryPhaseIsCurrent(requestKind))) {
          throw StateError('evaluation_owned_reasoner_native_provenance');
        }
        actualTurn.scope.token.requirePrivacyCurrent();
      }
      final sequence = requests.length + 1;
      final request = <String, Object?>{
        'version': 1,
        'run_id': runId,
        'sequence': sequence,
        'operation': 'model_request',
        'payload': {
          'run_id': runId,
          'request_kind': requestKind,
          if (ownedReasoner != null)
            'reasoner_transport': ownedReasonerTransport,
          'model_request_seq': sequence,
          'messages': [for (final message in messages) message.toJson()],
          'tools': tools ?? const [],
          // Descriptive native reservation; the own CLI does not enforce this cap.
          'max_tokens': ?maxTokens,
        },
      };
      await beforeReasonerRequest?.call(request, actualTurn);
      if (beforeReasonerRequest != null &&
          (cancellation?.isCancelled ?? false)) {
        throw const AgentRunCancelledException();
      }
      observeOutgoingMessages?.call(
        (request['payload'] as Map)['messages'] as List,
      );
      requests.add(request);
      final fault = faults[sequence];
      if (fault != null) {
        faultReceipts.add({
          'model_request_seq': sequence,
          'kind': fault,
          'applied': false,
        });
      }
      if (fault == 'offline_before_request') {
        faultReceipts.last['applied'] = true;
        throw const SocketException('evaluation_model_offline_before_request');
      }
      late final Map<String, Object?> response;
      try {
        response = ownedReasoner != null
            ? await ownedReasoner!.requestOwned(
                request,
                cancellation: cancellation!,
                actualTurn: actualTurn!,
              )
            : await (cancellation == null
                  ? _callReasoner(request)
                  : Future.any<Map<String, Object?>>([
                      _callReasoner(request),
                      cancellation.whenCancel.then<Map<String, Object?>>(
                        (_) => throw const AgentRunCancelledException(),
                      ),
                    ]));
      } on EvaluationOwnedReasonerAdmissionRefusal catch (refusal) {
        final measured = refusal.usage;
        usageReceipts.add(measured);
        yield StreamingChunk(
          usage: TokenUsage(
            promptTokens: measured['input_tokens'] as int,
            completionTokens: measured['output_tokens'] as int,
            totalTokens:
                (measured['input_tokens'] as int) +
                (measured['output_tokens'] as int),
            cachedTokens: measured['cached_input_tokens'] as int,
          ),
        );
        Error.throwWithStackTrace(refusal.cause, refusal.stackTrace);
      }
      if (fault == 'offline_after_response') {
        faultReceipts.last['applied'] = true;
        throw const SocketException('evaluation_model_offline_after_response');
      }
      if (response.containsKey('failure')) {
        throw StateError('evaluation_reasoner_failed');
      }
      final content = response['content'];
      final rawCalls = response['tool_calls'];
      if (content is! String ||
          rawCalls is! List ||
          response['complete'] is! bool) {
        throw const FormatException('evaluation_response_shape');
      }
      final calls = <Map<String, dynamic>>[];
      for (var index = 0; index < rawCalls.length; index++) {
        final raw = rawCalls[index];
        if (raw is! Map ||
            raw['name'] is! String ||
            raw['arguments_json'] is! String) {
          throw const FormatException('evaluation_tool_shape');
        }
        calls.add({
          'id': raw['id'] ?? 'eval-$sequence-$index',
          'type': 'function',
          'function': {'name': raw['name'], 'arguments': raw['arguments_json']},
        });
      }
      TokenUsage? usage;
      final rawUsage = response['usage'];
      if (rawUsage != null) {
        if (rawUsage is! Map ||
            rawUsage['input_tokens'] is! int ||
            rawUsage['output_tokens'] is! int ||
            rawUsage['cached_input_tokens'] is! int ||
            (rawUsage['input_tokens'] as int) < 0 ||
            (rawUsage['output_tokens'] as int) < 0 ||
            (rawUsage['cached_input_tokens'] as int) < 0 ||
            (rawUsage['cached_input_tokens'] as int) >
                (rawUsage['input_tokens'] as int)) {
          throw const FormatException('evaluation_usage_shape');
        }
        usageReceipts.add(rawUsage.cast<String, Object?>());
        usage = TokenUsage(
          promptTokens: rawUsage['input_tokens'] as int,
          completionTokens: rawUsage['output_tokens'] as int,
          totalTokens:
              (rawUsage['input_tokens'] as int) +
              (rawUsage['output_tokens'] as int),
          cachedTokens: rawUsage['cached_input_tokens'] as int,
        );
      }
      // Measured owned usage survives post-ACK transformation/refusal.
      // Native failure settlement consumes this chunk even without content.
      if (usage != null) yield StreamingChunk(usage: usage);
      // Resuming an accounting-only yield is a fresh authority boundary,
      // including ordinary owned responses without a transformation callback.
      actualTurn?.scope.token.requirePrivacyCurrent();
      if (cancellation?.isCancelled ?? false) {
        throw const AgentRunCancelledException();
      }
      var deliveredContent = content;
      if (afterOwnedResponse != null) {
        if (ownedReasoner == null ||
            actualTurn == null ||
            cancellation == null) {
          throw StateError('evaluation_child_fault_requires_owned_response');
        }
        final matches = ownedReasoner!.receipts.where(
          (row) =>
              row['sequence'] == sequence &&
              row['native_run_id'] == actualTurn.scope.run.id &&
              row['native_session_uuid'] ==
                  actualTurn.scope.session.sessionUuid,
        );
        if (matches.length != 1 || matches.single['failure'] != null) {
          throw StateError('evaluation_child_fault_ack_identity');
        }
        actualTurn.scope.token.requirePrivacyCurrent();
        if (cancellation.isCancelled || actualTurn.scope.token.isCancelled) {
          throw const AgentRunCancelledException();
        }
        deliveredContent =
            await afterOwnedResponse!(
              EvaluationRetiredModelResponse._(
                Map.unmodifiable(
                  (jsonDecode(jsonEncode(request)) as Map)
                      .cast<String, Object?>(),
                ),
                Map.unmodifiable(
                  (jsonDecode(jsonEncode(response)) as Map)
                      .cast<String, Object?>(),
                ),
                actualTurn,
                Map.unmodifiable(
                  (jsonDecode(jsonEncode(matches.single)) as Map)
                      .cast<String, Object?>(),
                ),
              ),
            ) ??
            content;
        actualTurn.scope.token.requirePrivacyCurrent();
        if (cancellation.isCancelled || actualTurn.scope.token.isCancelled) {
          throw const AgentRunCancelledException();
        }
      }
      if (calls.isNotEmpty) requireCompletedFunctionToolCalls(calls);
      if (fault == 'duplicate_ids' && calls.isNotEmpty) {
        faultReceipts.last['applied'] = true;
        final duplicate = Map<String, dynamic>.from(calls.first);
        calls.add(duplicate);
      }
      if (fault == 'truncated_arguments' && calls.isNotEmpty) {
        faultReceipts.last['applied'] = true;
        final function = calls.first['function'] as Map<String, dynamic>;
        final args = function['arguments'] as String;
        function['arguments'] = args.substring(0, args.length - 1);
      }
      if (calls.isEmpty && response['complete'] != true) {
        throw const FormatException('evaluation_no_progress');
      }
      yield StreamingChunk(
        content: deliveredContent,
        toolCalls: calls.isEmpty ? null : calls,
        finishReason: fault == 'offline_after_tool_delivery'
            ? null
            : calls.isEmpty
            ? 'stop'
            : 'tool_calls',
      );
      if (fault == 'offline_after_tool_delivery') {
        faultReceipts.last['applied'] = calls.isNotEmpty;
        throw const SocketException(
          'evaluation_model_offline_after_tool_delivery',
        );
      }
    } finally {
      release?.call();
    }
  }
}
