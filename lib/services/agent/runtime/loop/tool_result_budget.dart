// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:math' as math;

import 'package:uuid/uuid.dart';

import '../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../features/workspace/domain/workspace_path.dart';
import '../contracts/tool_surface.dart';
import '../session/model_tool_text.dart';
import 'public_file_result_projection.dart';

/// Spills large tool output and leaves a small readable preview in the turn.
class ToolResultBudget {
  const ToolResultBudget({
    this.defaultResultChars = modelToolResultChars,
    this.mcpResultChars = 50000,
    this.turnBudgetChars = modelTurnToolChars,
    this.previewChars = 1500,
    this.publicFileResultChars = 12000,
  });
  static final _turns = Expando<_TurnToolText>('turn tool text');

  final int defaultResultChars;
  final int mcpResultChars;
  final int turnBudgetChars;
  final int previewChars;
  final int publicFileResultChars;

  /// [turnOwner] is the turn cancellation token, shared across all rounds.
  /// Raw code RPC deliberately bypasses this model-only projection.
  Future<String> apply({
    required RuntimeToolSpec spec,
    required String toolCallId,
    required String content,
    required int batchCharsSoFar,
    required WorkspaceFileStore files,
    required WorkspaceScopeBinding scope,
    Object? turnOwner,
  }) async {
    if (turnOwner != null) {
      final state = _turns[turnOwner] ??= _TurnToolText();
      final previous = state.tail;
      final released = Completer<void>();
      state.tail = released.future;
      try {
        if (previous != null) await previous;
        state.chars = math.max(batchCharsSoFar, state.chars);
        final output = await _apply(
          spec: spec,
          toolCallId: toolCallId,
          content: content,
          batchCharsSoFar: state.chars,
          files: files,
          scope: scope,
          spillScope: state.spillScope,
        );
        state.chars += output.length + _wrapperReserve(spec);
        return output;
      } finally {
        released.complete();
        if (identical(state.tail, released.future)) state.tail = null;
      }
    }
    return _apply(
      spec: spec,
      toolCallId: toolCallId,
      content: content,
      batchCharsSoFar: batchCharsSoFar,
      files: files,
      scope: scope,
      spillScope: const Uuid().v4(),
    );
  }

  Future<String> _apply({
    required RuntimeToolSpec spec,
    required String toolCallId,
    required String content,
    required int batchCharsSoFar,
    required WorkspaceFileStore files,
    required WorkspaceScopeBinding scope,
    required String spillScope,
  }) async {
    final perResultLimit = math.max(
      0,
      math.min(
        math.min(
          spec.resultSpillChars ?? defaultResultChars,
          modelToolResultChars,
        ),
        spec.name.startsWith('mcp__')
            ? math.min(defaultResultChars, mcpResultChars)
            : defaultResultChars,
      ),
    );
    final target = math.max(
      0,
      math.min(
            perResultLimit,
            math.min(turnBudgetChars, modelTurnToolChars) - batchCharsSoFar,
          ) -
          _wrapperReserve(spec),
    );
    if (spec.name == 'read_file') {
      final projected = projectPublicFileResult(
        content,
        ceilingChars: math.min(publicFileResultChars, perResultLimit),
        remainingChars: target,
      );
      if (projected != null) return projected;
    }
    final sanitized = toolCallId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final safeId = sanitized.substring(0, math.min(80, sanitized.length));
    // A fresh publication lifetime keeps historical references immutable, even
    // when provider IDs repeat across turns or sanitize to the same basename.
    final path = WorkspacePath.parse(
      '/chat/.tool_results/${spillScope}_${safeId}_${const Uuid().v4()}.txt',
    );
    final safe = omitModelBinary(content, reference: path.display);
    if (safe == content && content.length <= target) return content;
    if (scope.conversationId != null) {
      await files.writeText(
        scope,
        path,
        content,
        actor: WorkspaceActor.agent,
        expectation: const WorkspaceFileExpectation.absent(),
      );
    }
    final reference = scope.conversationId == null
        ? 'original tool result (no chat workspace available)'
        : path.display;
    final footer =
        '\n[Full output (${content.length} chars) '
        '${scope.conversationId == null ? 'not saved' : 'saved to $reference'}; '
        'read it with read_file(path, offset, limit)]';
    // Reserve the footer first; previews and metadata cannot exceed the budget.
    final headChars = math.max(
      0,
      math.min(previewChars, target - footer.length),
    );
    final preview = safe.substring(0, math.min(headChars, safe.length));
    return boundModelToolText(
      '$preview$footer',
      limit: target,
      reference: reference,
    );
  }
}

// The dispatcher adds an external-content wrapper and may add an elision note.
// Reserve both before publishing content or crediting file-read receipts.
int _wrapperReserve(RuntimeToolSpec spec) =>
    spec.untrustedOutput ? 1024 + spec.name.length : 0;

/// Serializes admitted results so parallel completions cannot overspend.
class _TurnToolText {
  final spillScope = const Uuid().v4();
  int chars = 0;
  Future<void>? tail;
}
