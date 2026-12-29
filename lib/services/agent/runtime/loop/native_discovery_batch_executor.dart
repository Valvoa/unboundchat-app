// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../../../privacy/ai_transfer_client_admission.dart';
import '../contracts/capability_gateway.dart';
import '../contracts/session_store.dart';
import '../contracts/tool_surface.dart';
import '../contracts/turn_types.dart';
import '../tools/native_tool_call_admission.dart';
import '../tools/native_tool_discovery_schemas.dart';
import 'native_discovery_progress.dart';
import 'tool_batch_planner.dart';
import 'tool_dispatcher.dart';
import 'compound_tool_call_id.dart';
import 'tool_guardrails.dart';
import 'browser_progress_guard.dart';
import '../../trace/agent_fault_classifier.dart';

/// Runs one completely admitted native wrapper through ordinary entry execution.
final class NativeDiscoveryBatchExecutor {
  NativeDiscoveryBatchExecutor({
    required this.store,
    required this.dispatcher,
    required this.executeEntry,
    required this.persistOuter,
  });
  final SessionStore store;
  final RuntimeToolDispatcherImpl dispatcher;
  final Future<ToolExecutionOutcome> Function(
    ToolBatchCall,
    RuntimeTurnScope,
    ToolCallGuardrailController,
    void Function(TurnEvent),
  )
  executeEntry;
  final Future<void> Function(
    RuntimeTurnScope,
    SessionToolCall,
    ToolExecutionOutcome,
    void Function(TurnEvent),
  )
  persistOuter;
  Future<ToolExecutionOutcome> execute(
    RuntimeTurnScope turn,
    ToolBatchCall outer,
    ToolCallGuardrailController guard,
    void Function(TurnEvent) emit,
  ) async {
    final calls = admitNativeToolBatch(
      turn.surface,
      outer.arguments,
      maxDelegates: 50,
    );
    final rows = await store.activeMessages(turn.session.id);
    final assistant = rows.reversed.firstWhere(
      (row) =>
          row.turnRunId == turn.run.id &&
          row.hasToolCalls &&
          row.toolCalls.any(
            (call) => call.id == outer.toolCallId && call.name == 'tool_call',
          ),
    );
    final publicCall = assistant.toolCalls.firstWhere(
      (call) => call.id == outer.toolCallId,
    );
    final session = await store.getSession(turn.session.id);
    if (session == null ||
        session.activeTurnRunId != turn.run.id ||
        session.state.containsKey(NativeDiscoveryProgress.stateKey)) {
      throw const SessionPersistenceException('native_batch_unsettled');
    }
    var progress = NativeDiscoveryProgress(
      sessionUuid: turn.session.sessionUuid,
      turnRunId: turn.run.id,
      assistantRowId: assistant.id,
      outerToolCallId: outer.toolCallId,
      surfaceFingerprint: turn.surface.fingerprint,
      argumentsSha256: NativeDiscoveryProgress.argumentsHash(
        publicCall.argumentsJson,
      ),
      entryCount: calls.length,
      nextEntryIndex: 0,
      earlierOutcomeRowIds: const [],
    );
    _startEntries(turn, progress, calls, 0);
    final results = <ToolExecutionOutcome>[];
    var chars = 0;
    for (var i = 0; i < calls.length; i++) {
      turn.token.requirePrivacyCurrent();
      progress.requireIdentity(turn, assistant, publicCall, calls.length);
      progress = progress.begin();
      await store.patchSession(
        turn.session.id,
        AgentSessionStatePatch(
          stateUpdates: {NativeDiscoveryProgress.stateKey: progress.toJson()},
        ),
      );
      turn.token.requirePrivacyCurrent();
      final entry = calls[i];
      final spec = turn.surface.resolve(entry.name)!;
      final raw = await executeEntry(
        ToolBatchCall(
          spec: spec,
          arguments: entry.arguments,
          toolCallId: progress.entryCallId(i),
          previewSafe: false,
        ),
        turn,
        guard,
        emit,
      );
      final visible = await dispatcher.finalizeOutcome(
        turn,
        spec: spec,
        toolCallId: progress.entryCallId(i),
        outcome: raw.withDeferredResultConsumption(),
        batchCharsSoFar: chars,
      );
      dispatcher.finishToolTrace(
        turn,
        progress.entryCallId(i),
        visible,
        originalChars: raw.content.length,
      );
      chars += visible.content.length;
      progress = await saveNativeEntryOutcome(
        store: store,
        turn: turn,
        progress: progress,
        name: entry.name,
        outcome: visible,
      );
      results.add(visible);
      if (visible.admissionFailure != null ||
          visible.outcome == SessionToolOutcome.unknown ||
          visible.effect == SessionEffect.unknown ||
          turn.token.isCancelled) {
        break;
      }
    }
    _finishSkipped(turn, progress, calls, results.length);
    return nativeBatchOutcome(calls, results, turn.surface);
  }

  /// Continues only an exact persisted entry after the native pause is claimed.
  Future<bool> resume(
    RuntimeTurnScope turn,
    RuntimeV2ResumeTicket ticket,
  ) async {
    final saved = ticket.continuation['nativeDiscoveryBatch'];
    if (saved is! Map) return false;
    final progress = NativeDiscoveryProgress.fromJson(
      saved.cast<String, Object?>(),
    );
    final session = await store.getSession(turn.session.id);
    if (session == null ||
        session.activeTurnRunId != turn.run.id ||
        session.state[NativeDiscoveryProgress.stateKey] is! Map ||
        jsonEncode(
              NativeDiscoveryProgress.fromJson(
                (session.state[NativeDiscoveryProgress.stateKey] as Map)
                    .cast<String, Object?>(),
              ).toJson(),
            ) !=
            jsonEncode(progress.toJson()) ||
        ticket.run.id != turn.run.id ||
        ticket.pause.runId != turn.run.id ||
        !identical(ticket.token, turn.token)) {
      return false;
    }
    turn.token.requirePrivacyCurrent();
    final rows = await store.activeMessages(turn.session.id);
    final assistant = rows
        .where((r) => r.id == progress.assistantRowId && r.hasToolCalls)
        .firstOrNull;
    if (assistant == null) return false;
    final outer = assistant.toolCalls
        .where((c) => c.id == progress.outerToolCallId && c.name == 'tool_call')
        .firstOrNull;
    if (outer == null ||
        rows.any(
          (r) => r.role == SessionRole.tool && r.toolCallId == outer.id,
        )) {
      return false;
    }
    final args = _args(outer.argumentsJson);
    if (args == null) return false;
    final calls = admitNativeToolBatch(turn.surface, args, maxDelegates: 50);
    progress.requireIdentity(turn, assistant, outer, calls.length);
    final index = progress.inFlightEntryIndex;
    if (index == null || index != progress.nextEntryIndex) return false;
    final entryId = progress.entryCallId(index);
    final callId = ticket.continuation['toolCallId'];
    final invocation = ticket.continuation['invocationIndex'];
    if (callId is! String ||
        invocation is! int ||
        invocation < 0 ||
        ticket.pause.toolCallId != '$callId#$invocation' ||
        (callId != entryId &&
            !CompoundToolCallId.isCodeChildOf(callId, entryId))) {
      return false;
    }
    final entry = calls[index];
    final isCodeChild = callId != entryId;
    final entrySpec = turn.surface.resolve(entry.name)!;
    if (!isCodeChild &&
        !entrySpec.kernelNames.contains(ticket.pause.capability)) {
      return false;
    }

    if ((!isCodeChild && ticket.continuation['toolName'] != entry.name) ||
        (isCodeChild && entry.name != 'execute_code')) {
      return false;
    }
    final prior = <ToolExecutionOutcome>[];
    for (var i = 0; i < progress.earlierOutcomeRowIds.length; i++) {
      final row = rows
          .where((r) => r.id == progress.earlierOutcomeRowIds[i])
          .firstOrNull;
      if (row == null ||
          row.role != SessionRole.notice ||
          row.kind != SessionMessageKind.notice ||
          row.isSentToModel ||
          row.turnRunId != turn.run.id ||
          row.display.extra['nativeDiscoveryOuterCallId'] != outer.id ||
          row.display.extra['nativeDiscoveryEntryIndex'] != i ||
          row.display.extra['nativeDiscoveryToolName'] != calls[i].name ||
          row.display.outcome == null) {
        return false;
      }
      prior.add(
        ToolExecutionOutcome(
          content: row.content
              .whereType<SessionTextPart>()
              .map((p) => p.text)
              .join(),
          images: row.content.whereType<SessionImagePart>().toList(),
          outcome: row.display.outcome!,
          effect: row.effect,
          display: row.display.extra,
        ),
      );
    }
    dispatcher.startToolTrace(turn, outer.id, outer.name, args);
    _startEntries(turn, progress, calls, index);
    final capture = dispatcher.startToolTrace(
      turn,
      isCodeChild ? callId : entryId,
      isCodeChild ? ticket.continuation['toolName'] as String : entry.name,
      isCodeChild
          ? Map<String, Object?>.from(ticket.pause.arguments)
          : entry.arguments,
    );
    final native = await capture.run(
      () => resumeKernelInvocation(
        dispatcher.gateway,
        turn,
        ticket,
        toolCallId: callId,
        invocationIndex: invocation,
      ),
    );
    final fault = AgentFaultClassifier.capability(native.result, entry.name);
    if (fault != null) capture.cause(fault, attempt: native.result.attempt);
    if (isCodeChild) {
      dispatcher.finishToolTrace(
        turn,
        callId,
        ToolExecutionOutcome.fromKernel(native),
      );
    }
    final raw = isCodeChild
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
                'tool': ticket.continuation['toolName'],
                'result': native.result.data,
                if (native.result.error != null) 'error': native.result.error,
              },
            }),
            outcome: SessionToolOutcome.unknown,
            effect: SessionEffect.unknown,
            admissionFailure: native.result.admissionFailure,
          )
        : await dispatcher.completeAfterRestart(
            turn,
            toolCallId: callId,
            toolName: entry.name,
            arguments: entry.arguments,
            pausedInvocationIndex: invocation,
            pausedResult: native,
            earlierInvocationResults:
                (ticket.continuation['earlierInvocationResults'] as List? ??
                        const [])
                    .whereType<Map>()
                    .map((v) => v.cast<String, Object?>())
                    .toList(),
          );
    var chars = prior.fold<int>(0, (sum, r) => sum + r.content.length);
    final resumed = await dispatcher.finalizeOutcome(
      turn,
      spec: turn.surface.resolve(entry.name)!,
      toolCallId: entryId,
      outcome: raw.withDeferredResultConsumption(),
      batchCharsSoFar: chars,
    );
    dispatcher.finishToolTrace(
      turn,
      entryId,
      resumed,
      originalChars: raw.content.length,
    );
    chars += resumed.content.length;
    var advanced = await saveNativeEntryOutcome(
      store: store,
      turn: turn,
      progress: progress,
      name: entry.name,
      outcome: resumed,
    );
    prior.add(resumed);
    final guard = ToolCallGuardrailController(hardStopEnabled: true);
    for (var i = 0; i < prior.length; i++) {
      guard.browserBatch.record(calls[i].name, calls[i].arguments, prior[i]);
      if (isBrowserTool(calls[i].name) &&
          !isBrowserRead(calls[i].name, calls[i].arguments)) {
        // Restart has no live pre-action target proof. Do not carry a queued
        // browser mutation across it, even when the saved click was a no-op.
        guard.browserBatch.record(
          calls[i].name,
          calls[i].arguments,
          const ToolExecutionOutcome(
            content: '{"targets_changed":true}',
            outcome: SessionToolOutcome.ok,
            effect: SessionEffect.none,
          ),
        );
      }
      if (isBrowserTool(calls[i].name)) {
        guard.afterCall(
          calls[i].name,
          calls[i].arguments,
          ToolExecutionOutcomeView(
            prior[i].content,
            prior[i].outcome,
            browserGuard: prior[i].display['browserGuard'] is Map
                ? Map<String, Object?>.from(
                    prior[i].display['browserGuard'] as Map,
                  )
                : const {},
          ),
        );
      }
    }
    if (resumed.admissionFailure == null &&
        resumed.outcome != SessionToolOutcome.unknown &&
        resumed.effect != SessionEffect.unknown) {
      for (var i = advanced.nextEntryIndex; i < calls.length; i++) {
        turn.token.requirePrivacyCurrent();
        advanced = advanced.begin();
        await store.patchSession(
          turn.session.id,
          AgentSessionStatePatch(
            stateUpdates: {NativeDiscoveryProgress.stateKey: advanced.toJson()},
          ),
        );
        turn.token.requirePrivacyCurrent();
        final next = calls[i];
        final spec = turn.surface.resolve(next.name)!;
        final result = await executeEntry(
          ToolBatchCall(
            spec: spec,
            arguments: next.arguments,
            toolCallId: advanced.entryCallId(i),
            previewSafe: false,
          ),
          turn,
          guard,
          (_) {},
        );
        final visible = await dispatcher.finalizeOutcome(
          turn,
          spec: spec,
          toolCallId: advanced.entryCallId(i),
          outcome: result.withDeferredResultConsumption(),
          batchCharsSoFar: chars,
        );
        dispatcher.finishToolTrace(
          turn,
          advanced.entryCallId(i),
          visible,
          originalChars: result.content.length,
        );
        chars += visible.content.length;
        advanced = await saveNativeEntryOutcome(
          store: store,
          turn: turn,
          progress: advanced,
          name: next.name,
          outcome: visible,
        );
        prior.add(visible);
        if (visible.admissionFailure != null ||
            visible.outcome == SessionToolOutcome.unknown ||
            visible.effect == SessionEffect.unknown) {
          break;
        }
      }
    }
    _finishSkipped(turn, progress, calls, prior.length);
    final aggregate = nativeBatchOutcome(calls, prior, turn.surface);
    final visible = await dispatcher.finalizeOutcome(
      turn,
      spec: turn.surface.resolve('tool_call')!,
      toolCallId: outer.id,
      outcome: aggregate,
      batchCharsSoFar: 0,
    );
    await persistOuter(turn, outer, visible, (_) {});
    if (visible.admissionFailure case final failure?) {
      throw AiTransferAdmissionException(failure);
    }
    return true;
  }

  void _startEntries(
    RuntimeTurnScope turn,
    NativeDiscoveryProgress progress,
    List<NativeDiscoveredCall> calls,
    int first,
  ) {
    for (var i = first; i < calls.length; i++) {
      dispatcher.startToolTrace(
        turn,
        progress.entryCallId(i),
        calls[i].name,
        calls[i].arguments,
      );
    }
  }

  void _finishSkipped(
    RuntimeTurnScope turn,
    NativeDiscoveryProgress progress,
    List<NativeDiscoveredCall> calls,
    int first,
  ) {
    for (var i = first; i < calls.length; i++) {
      dispatcher.finishToolTrace(
        turn,
        progress.entryCallId(i),
        const ToolExecutionOutcome(
          content: '{"status":"skipped","reason":"earlier_call_unsettled"}',
          outcome: SessionToolOutcome.cancelled,
          effect: SessionEffect.none,
        ),
      );
    }
  }
}

/// Preserves ordinary finalized entry bodies and commits read authority only
/// with the one public wrapper result. Restarted entries have no old callbacks.
ToolExecutionOutcome nativeBatchOutcome(
  List<NativeDiscoveredCall> calls,
  List<ToolExecutionOutcome> results,
  ToolSurface surface,
) {
  final content = jsonEncode({
    'results': [
      for (var i = 0; i < results.length; i++)
        {
          'name': calls[i].name,
          'outcome': results[i].outcome.name,
          'result': results[i].content,
        },
      for (var i = results.length; i < calls.length; i++)
        {
          'name': calls[i].name,
          'outcome': SessionToolOutcome.cancelled.name,
          'effect': SessionEffect.none.name,
          'result': jsonEncode({
            'status': 'skipped',
            'reason': results.lastOrNull?.admissionFailure != null
                ? 'privacy_refusal'
                : results.lastOrNull?.outcome == SessionToolOutcome.cancelled
                ? 'cancelled'
                : 'earlier_call_unsettled',
          }),
        },
    ],
    if (results.length < calls.length)
      'remaining_not_run': calls.length - results.length,
  });
  final effects = results.map((r) => r.effect).toSet();
  final effect = effects.contains(SessionEffect.unknown)
      ? SessionEffect.unknown
      : effects.contains(SessionEffect.executed)
      ? SessionEffect.executed
      : SessionEffect.none;
  final failures = results.where((r) => r.admissionFailure != null);
  return ToolExecutionOutcome(
    content: content,
    images: results.expand((r) => r.images).toList(),
    outcome:
        results.every((r) => r.outcome == SessionToolOutcome.ok) &&
            results.length == calls.length
        ? SessionToolOutcome.ok
        : SessionToolOutcome.unknown,
    effect: effect,
    admissionFailure: failures.isEmpty ? null : failures.first.admissionFailure,
    onResultPersisted: (delivered, commit) async {
      // An outer spill/clip means these exact entry bodies were not delivered.
      if (delivered != content) {
        await commit(const {});
        return;
      }
      final updates = <String, Object?>{};
      for (var i = 0; i < results.length; i++) {
        final result = results[i];
        final hook = result.onResultPersisted;
        if (hook == null) continue;
        final spec = surface.resolve(calls[i].name)!;
        if (spec.binding is! KernelAdapterBinding) {
          throw StateError('native_batch_consumption_binding');
        }
        final ns = spec.familyId == 'files'
            ? 'files'
            : (spec.binding as KernelAdapterBinding).adapterId;
        final stage = result.stageResultPersistence;
        if (stage != null) {
          final prefix = 'adapter.$ns.';
          final prior = <String, Object?>{
            for (final entry in updates.entries)
              if (entry.key.startsWith(prefix))
                entry.key.substring(prefix.length): entry.value,
          };
          final next = await stage(result.content, Map.unmodifiable(prior));
          for (final entry in next.entries) {
            updates['$prefix${entry.key}'] = entry.value;
          }
          continue;
        }
        var staged = false;
        await hook(result.content, (values) async {
          if (staged) throw StateError('native_batch_consumption_repeated');
          staged = true;
          for (final entry in values.entries) {
            final key = 'adapter.$ns.${entry.key}';
            if (updates.containsKey(key) &&
                jsonEncode(updates[key]) != jsonEncode(entry.value)) {
              throw StateError('native_batch_consumption_conflict');
            } else {
              updates[key] = entry.value;
            }
          }
        });
        if (!staged) throw StateError('native_batch_consumption_missing');
      }
      await commit(updates);
      for (final result in results) {
        if (result.onResultPersisted == null &&
            result.stageResultPersistence == null) {
          await result.onResultConsumed?.call(result.content);
        }
      }
    },
  );
}

Map<String, Object?>? _args(String raw) {
  try {
    final value = jsonDecode(raw);
    return value is Map<String, dynamic> ? value : null;
  } on FormatException catch (error) {
    AppLogger.instance.event(
      LogEvents.agentOrchestratorRunDegraded,
      fields: {'failureType': LogValue.errorType(error)},
    );
    return null;
  }
}
