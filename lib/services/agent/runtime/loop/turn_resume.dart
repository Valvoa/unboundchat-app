// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../privacy/ai_transfer_client_admission.dart';
import '../contracts/capability_gateway.dart';
import '../contracts/session_store.dart';
import '../contracts/tool_surface.dart';
import '../contracts/turn_types.dart';
import 'loop_nudges.dart';
import '../../trace/agent_fault_classifier.dart';
import 'compound_tool_call_id.dart';
import 'tool_dispatcher.dart';
import 'tool_round_executor.dart';
import 'native_discovery_progress.dart';

/// Restores a valid transcript tail without assuming a side effect failed.
class RuntimeTurnResume {
  const RuntimeTurnResume({
    required this.store,
    required this.gateway,
    required this.dispatcher,
  });
  final SessionStore store;
  final RuntimeCapabilityGateway gateway;
  final RuntimeToolDispatcherImpl dispatcher;

  Future<int> repairInterrupted(RuntimeTurnScope turn) async {
    final rows = await store.activeMessages(turn.session.id);
    final assistantIndex = rows.lastIndexWhere((row) => row.hasToolCalls);
    if (assistantIndex < 0) {
      await store.patchSession(
        turn.session.id,
        const AgentSessionStatePatch(clearActiveTurn: true),
      );
      return 0;
    }
    final assistant = rows[assistantIndex];
    final settled = rows
        .skip(assistantIndex + 1)
        .where((row) => row.role == SessionRole.tool)
        .map((row) => row.toolCallId)
        .toSet();
    var repaired = 0;
    for (final call in assistant.toolCalls) {
      if (settled.contains(call.id)) continue;
      final readOnly = _readOnly(turn, call.name);
      await _appendResult(
        turn,
        call,
        readOnly ? interruptedReadResult : interruptedWriteResult,
        readOnly ? SessionEffect.none : SessionEffect.unknown,
        SessionMessageKind.syntheticToolResult,
      );
      repaired++;
    }
    await store.append(turn.session.id, [
      SessionMessageDraft(
        role: SessionRole.notice,
        kind: SessionMessageKind.notice,
        content: const [SessionTextPart('turn_interrupted')],
        turnRunId: turn.run.id,
        display: const SessionDisplayMetadata(
          hidden: true,
          extra: {'runtimeNoticeKey': 'agentRuntimeTurnInterrupted'},
        ),
      ),
    ]);
    final current = await store.getSession(turn.session.id);
    final batch = current?.state[NativeDiscoveryProgress.stateKey];
    final clearBatch =
        batch is Map &&
        batch['turnRunId'] == turn.run.id &&
        batch['assistantRowId'] == assistant.id &&
        assistant.toolCalls.any(
          (call) =>
              call.id == batch['outerToolCallId'] && call.name == 'tool_call',
        );
    await store.patchSession(
      turn.session.id,
      AgentSessionStatePatch(
        clearActiveTurn: true,
        stateRemovals: {if (clearBatch) NativeDiscoveryProgress.stateKey},
      ),
    );
    return repaired;
  }

  /// Settles the saved invocation under the current permission decision.
  /// Later effectful calls stay unknown because there is no step lookup API.
  Future<bool> resumeParked(
    RuntimeTurnScope turn,
    RuntimeV2ResumeTicket ticket,
  ) async {
    final continuation = ticket.continuation;
    if (continuation['sessionUuid'] != turn.session.sessionUuid ||
        continuation['promptFingerprint'] !=
            turn.session.frozenPrompt?.fingerprint) {
      return false;
    }
    if (continuation.containsKey('nativeDiscoveryBatch')) {
      final resumed = await ToolRoundExecutor(
        store: store,
        dispatcher: dispatcher,
      ).resumeNativeBatch(turn, ticket);
      if (!resumed) return false;
      final progress = NativeDiscoveryProgress.fromJson(
        (continuation['nativeDiscoveryBatch'] as Map).cast<String, Object?>(),
      );
      final rows = await store.activeMessages(turn.session.id);
      final assistant = rows.firstWhere(
        (row) => row.id == progress.assistantRowId,
      );
      final settled = rows
          .where((row) => row.role == SessionRole.tool)
          .map((row) => row.toolCallId)
          .toSet();
      var batchChars = rows
          .where((row) => row.toolCallId == progress.outerToolCallId)
          .expand((row) => row.content.whereType<SessionTextPart>())
          .fold<int>(0, (count, part) => count + part.text.length);
      for (final call in assistant.toolCalls) {
        if (settled.contains(call.id)) continue;
        if (_readOnly(turn, call.name)) {
          dispatcher.startToolTrace(
            turn,
            call.id,
            call.name,
            _arguments(assistant, call.id),
          );
          final raw = await dispatcher.dispatchRaw(
            turn,
            toolCallId: call.id,
            toolName: call.name,
            arguments: _arguments(assistant, call.id),
          );
          final visible = await dispatcher.finalizeOutcome(
            turn,
            spec: turn.surface.resolve(call.name)!,
            toolCallId: call.id,
            outcome: raw,
            batchCharsSoFar: batchChars,
          );
          batchChars += raw.content.length;
          await _appendOutcome(turn, call, visible);
          if (visible.admissionFailure case final failure?) {
            throw AiTransferAdmissionException(failure);
          }
        } else {
          await _appendResult(
            turn,
            call,
            interruptedWriteResult,
            SessionEffect.unknown,
            SessionMessageKind.syntheticToolResult,
          );
        }
      }
      return true;
    }
    final callId = continuation['toolCallId'];
    final name = continuation['toolName'];
    final rowId = continuation['assistantRowId'];
    final index = continuation['invocationIndex'];
    if (callId is! String ||
        name is! String ||
        rowId is! int ||
        index is! int ||
        index < 0 ||
        ticket.pause.toolCallId != '$callId#$index') {
      return false;
    }
    final codeParent = CompoundToolCallId.codeParent(callId);
    final parentCallId = codeParent ?? callId;
    final rows = await store.activeMessages(turn.session.id);
    final assistantIndex = rows.indexWhere(
      (row) =>
          row.id == rowId &&
          row.hasToolCalls &&
          row.toolCalls.any(
            (call) =>
                call.id == parentCallId &&
                (codeParent == null || call.name == 'execute_code'),
          ),
    );
    if (assistantIndex < 0 ||
        rows
            .skip(assistantIndex + 1)
            .any(
              (row) =>
                  row.role == SessionRole.tool &&
                  row.toolCallId == parentCallId,
            )) {
      return false;
    }
    final parentCall = rows[assistantIndex].toolCalls.firstWhere(
      (call) => call.id == parentCallId,
    );
    final parentSpec = turn.surface.resolve(parentCall.name);
    if (parentSpec == null || (codeParent == null && name != parentCall.name)) {
      return false;
    }
    final parentCapture = dispatcher.startToolTrace(
      turn,
      parentCallId,
      parentCall.name,
      _arguments(rows[assistantIndex], parentCallId),
    );
    final capture = codeParent == null
        ? parentCapture
        : dispatcher.startToolTrace(
            turn,
            callId,
            name,
            Map<String, Object?>.from(ticket.pause.arguments),
          );
    final result = await capture.run(
      () => resumeKernelInvocation(
        gateway,
        turn,
        ticket,
        toolCallId: callId,
        invocationIndex: index,
      ),
    );
    final fault = AgentFaultClassifier.capability(result.result, name);
    if (fault != null) capture.cause(fault, attempt: result.result.attempt);
    if (codeParent != null) {
      dispatcher.finishToolTrace(
        turn,
        callId,
        ToolExecutionOutcome.fromKernel(result),
      );
    }
    final earlier =
        (continuation['earlierInvocationResults'] as List? ?? const [])
            .whereType<Map>()
            .map((item) => item.cast<String, Object?>())
            .toList();
    // Never replay the code cell. Report the one resumed child effect and
    // distinguish unfinished code from outputs not saved before restart.
    final outcome = codeParent != null
        ? ToolExecutionOutcome(
            content: jsonEncode({
              'stdout': '',
              'partial_after_restart': true,
              if (CompoundToolCallId.isOutputChild(callId))
                'remaining_output_files_unknown': true
              else
                'remaining_code_not_run': true,
              CompoundToolCallId.isOutputChild(callId)
                  ? 'resumed_output'
                  : 'resumed_rpc': {
                'tool': name,
                'result': result.result.data,
                if (result.result.error != null) 'error': result.result.error,
              },
            }),
            outcome: SessionToolOutcome.unknown,
            effect: SessionEffect.unknown,
          )
        : await dispatcher.completeAfterRestart(
            turn,
            toolCallId: callId,
            toolName: name,
            arguments: _arguments(rows[assistantIndex], callId),
            pausedInvocationIndex: index,
            pausedResult: result,
            earlierInvocationResults: earlier,
          );
    final nativeAdmissionFailure = result.result.admissionFailure;
    final resumedOutcome =
        outcome.admissionFailure == null && nativeAdmissionFailure != null
        ? ToolExecutionOutcome(
            content: outcome.content,
            images: outcome.images,
            outcome: ToolExecutionOutcome.fromKernel(result).outcome,
            effect: outcome.effect,
            display: outcome.display,
            admissionFailure: nativeAdmissionFailure,
            onResultConsumed: outcome.onResultConsumed,
            onResultPersisted: outcome.onResultPersisted,
          )
        : outcome;
    final visible = await dispatcher.finalizeOutcome(
      turn,
      spec: parentSpec,
      toolCallId: parentCallId,
      outcome: resumedOutcome,
      batchCharsSoFar: 0,
    );
    var batchChars = outcome.content.length;
    await _appendOutcome(turn, parentCall, visible);
    final admissionFailure =
        visible.admissionFailure ?? result.result.admissionFailure;
    if (admissionFailure != null) {
      throw AiTransferAdmissionException(admissionFailure);
    }
    for (final call in rows[assistantIndex].toolCalls) {
      if (call.id == parentCallId ||
          rows
              .skip(assistantIndex + 1)
              .any(
                (row) =>
                    row.role == SessionRole.tool && row.toolCallId == call.id,
              )) {
        continue;
      }
      if (_readOnly(turn, call.name)) {
        dispatcher.startToolTrace(
          turn,
          call.id,
          call.name,
          _arguments(rows[assistantIndex], call.id),
        );
        final next = await dispatcher.dispatchRaw(
          turn,
          toolCallId: call.id,
          toolName: call.name,
          arguments: _arguments(rows[assistantIndex], call.id),
        );
        final nextVisible = await dispatcher.finalizeOutcome(
          turn,
          spec: turn.surface.resolve(call.name)!,
          toolCallId: call.id,
          outcome: next,
          batchCharsSoFar: batchChars,
        );
        batchChars += next.content.length;
        await _appendOutcome(turn, call, nextVisible);
        if (nextVisible.admissionFailure case final failure?) {
          throw AiTransferAdmissionException(failure);
        }
      } else {
        await _appendResult(
          turn,
          call,
          interruptedWriteResult,
          SessionEffect.unknown,
          SessionMessageKind.syntheticToolResult,
        );
      }
    }
    return true;
  }

  Map<String, Object?> _arguments(SessionMessage assistant, String callId) {
    final raw = assistant.toolCalls
        .firstWhere((call) => call.id == callId)
        .argumentsJson;
    try {
      final value = jsonDecode(raw);
      return value is Map<String, dynamic> ? value : const {};
    } on FormatException {
      throw const FormatException('resume_arguments_invalid');
    }
  }

  bool _readOnly(RuntimeTurnScope turn, String name) {
    final spec = turn.surface.resolve(name);
    if (spec?.binding is NativeDiscoveryBinding) {
      return name == 'tool_search' || name == 'tool_describe';
    }
    return spec != null &&
        spec.kernelNames.isNotEmpty &&
        spec.kernelNames.every(
          (kernel) =>
              gateway.definition(kernel)?.purity ==
              AgentCapabilityPurity.pureRead,
        );
  }

  Future<void> _appendOutcome(
    RuntimeTurnScope turn,
    SessionToolCall call,
    ToolExecutionOutcome outcome,
  ) async {
    dispatcher.startToolTrace(turn, call.id, call.name, const {});
    final visible = await dispatcher.persistOutcome(
      turn,
      spec: turn.surface.resolve(call.name),
      outcome: outcome,
      persist: (visible, patch) async {
        await store.append(turn.session.id, [
          SessionMessageDraft(
            role: SessionRole.tool,
            kind: turn.token.isCancelled
                ? SessionMessageKind.syntheticToolResult
                : SessionMessageKind.normal,
            content: [SessionTextPart(visible.content), ...visible.images],
            toolCallId: call.id,
            toolName: call.name,
            turnRunId: turn.run.id,
            effect: visible.effect,
            display: SessionDisplayMetadata(
              outcome: visible.outcome,
              durationMs: visible.display['durationMs'] as int? ?? 0,
              rpcCalls:
                  (visible.display['rpcCalls'] as List?)
                      ?.map((entry) => (entry as Map).cast<String, Object?>())
                      .toList() ??
                  const [],
              extra: Map<String, Object?>.from(visible.display)
                ..addAll({
                  if (visible.admissionFailure != null)
                    'privacyAdmissionFailure': visible.admissionFailure!.name,
                })
                ..remove('rpcCalls')
                ..remove('durationMs'),
            ),
          ),
        ], statePatch: patch == null ? null : (_) => patch);
      },
    );
    dispatcher.finishToolTrace(turn, call.id, visible);
  }

  Future<void> _appendResult(
    RuntimeTurnScope turn,
    SessionToolCall call,
    String text,
    SessionEffect effect,
    SessionMessageKind kind,
  ) async {
    dispatcher.startToolTrace(turn, call.id, call.name, const {});
    await store.append(turn.session.id, [
      SessionMessageDraft(
        role: SessionRole.tool,
        kind: kind,
        content: [SessionTextPart(text)],
        toolCallId: call.id,
        toolName: call.name,
        turnRunId: turn.run.id,
        effect: effect,
      ),
    ]);
    dispatcher.finishToolTrace(
      turn,
      call.id,
      ToolExecutionOutcome(
        content: text,
        outcome: SessionToolOutcome.unknown,
        effect: effect,
      ),
    );
  }
}
