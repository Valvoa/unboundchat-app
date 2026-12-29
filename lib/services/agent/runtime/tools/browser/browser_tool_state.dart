// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'package:crypto/crypto.dart';

import '../../../../../core/utils/sensitive_data_redactor.dart';
import '../../../../../features/agent/domain/runtime/session_message.dart';
import '../../contracts/capability_gateway.dart';
import '../../contracts/tool_surface.dart';
import '../../tool_schemas/browser_tool_schemas.dart';
import '../../loop/browser_progress_guard.dart';

/// Stores redacted model notes that may paraphrase page content for this run.
Future<ToolExecutionOutcome> saveBrowserCheckpoint(
  ToolInvocationContext ctx,
) async {
  if (!validBrowserToolArguments(ctx.toolName, ctx.arguments) ||
      ctx.state.read('memoryRunId') != ctx.turn.run.id) {
    return ToolExecutionOutcome.error(
      'Invalid checkpoint or run owner.',
      code: 'browser_invalid_request',
    );
  }
  final observed = ctx.state.read('evidenceIds');
  final ids = ctx.arguments['evidence_ids'] as List;
  if (observed is! List || ids.any((id) => !observed.contains(id))) {
    return ToolExecutionOutcome.error(
      'Evidence IDs must come from this run.',
      code: 'browser_invalid_request',
    );
  }
  final checkpoint = <String, Object?>{
    'run_id': ctx.turn.run.id,
    'session_id': ctx.state.read('sessionId'),
    'untrusted_notes': true,
    for (final key in ['evaluation_previous_goal', 'memory', 'next_goal'])
      key: SensitiveDataRedactor.redactBounded(
        ctx.arguments[key] as String,
        maxChars: 1000,
      ),
    'evidence_ids': ids,
    'unknown_effects': ctx.state.read('unknownEffects') == true,
  };
  await ctx.state.write('checkpoint', checkpoint);
  return ToolExecutionOutcome(
    content: jsonEncode(checkpoint),
    outcome: SessionToolOutcome.ok,
    effect: SessionEffect.none,
  );
}

/// Keeps evidence and unknown effects separate from model-written memory.
Future<ToolExecutionOutcome> browserKernelOutcome(
  ToolInvocationContext ctx,
  KernelInvocationResult result,
) async {
  final outcome = ToolExecutionOutcome.fromKernel(result);
  // A refused call never observed a page. Keep its permission response intact
  // and do not let a checkpoint cite it as browser evidence.
  if (outcome.outcome == SessionToolOutcome.denied) {
    return outcome;
  }
  if (browserCanSubmit(ctx.toolName, ctx.arguments) &&
      (outcome.effect == SessionEffect.unknown ||
          outcome.outcome == SessionToolOutcome.unknown)) {
    await ctx.state.write('unknownEffects', true);
  }
  final previous = ctx.state.read('evidenceIds');
  await ctx.state.write(
    'evidenceIds',
    [
      ...?(previous is List ? previous.whereType<String>().toList() : null),
      browserEvidenceId(ctx),
    ].reversed.take(30).toList().reversed.toList(),
  );
  return ToolExecutionOutcome.fromKernel(
    result,
    mapData: (data) => {
      ...data,
      'evidence_id': browserEvidenceId(ctx),
      'unknown_effects': ctx.state.read('unknownEffects') == true,
    },
  );
}

/// Retiring a session cannot erase an unknown effect from the same run.
Future<void> initializeBrowserRunState(ToolInvocationContext ctx) async {
  if (ctx.state.read('memoryRunId') == ctx.turn.run.id) return;
  await ctx.state.write('checkpoint', null);
  await ctx.state.write('evidenceIds', <String>[]);
  await ctx.state.write('unknownEffects', false);
  await ctx.state.write('memoryRunId', ctx.turn.run.id);
}

/// Bounds provider-created call IDs without storing an unbounded state value.
String browserEvidenceId(ToolInvocationContext ctx) =>
    ctx.toolCallId.isNotEmpty && ctx.toolCallId.length <= 120
    ? ctx.toolCallId
    : 'evidence-${sha256.convert(utf8.encode(ctx.toolCallId))}';
