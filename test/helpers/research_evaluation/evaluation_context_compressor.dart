// SPDX-License-Identifier: MIT
// Transparent phase provenance around the unchanged native compressor.
import 'dart:async';
import 'package:unboundchat/services/agent/ocr/agent_ocr_capabilities.dart'
    show ocrEgressHandle;
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/services/agent/runtime/compression/context_compressor.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'evaluation_tool_binding_turn.dart';

final Object _compressionPhase = Object();
final Object _auxiliaryPhase = Object();
String get evaluationModelRequestKind {
  final auxiliary = Zone.current[_auxiliaryPhase];
  if (auxiliary is _AuxiliaryInvocation) return auxiliary.kind;
  return Zone.current[_compressionPhase] == true ? 'compression' : 'main';
}

class _AuxiliaryInvocation {
  _AuxiliaryInvocation(this.kind, this.call, this.requireCurrent);
  final String kind;
  final AgentCapabilityCall call;
  final void Function() requireCurrent;
  bool active = true;
}

/// Provenance installed only around the real admitted native OCR/UI executor.
Future<T> evaluationNativeAuxiliaryInvocation<T>({
  required AgentCapabilityCall call,
  required String kind,
  required Future<T> Function() invoke,
}) {
  final allowed = switch (kind) {
    'aux_ocr' => const {
      'agent_workspace_extract_ocr',
      'agent_project_extract_ocr',
    },
    'aux_ui' => const {
      'agent_workspace_annotate_ui_screenshot',
      'agent_project_annotate_ui_screenshot',
    },
    _ => const <String>{},
  };
  final turn = evaluationToolBindingTurn;
  void requireCurrent() {
    call.throwIfCancelled();
    call.requireRequestCurrent?.call();
    final operation = call.transferOperation;
    final identity = turn?.scope.token.localDataIdentity;
    if (!allowed.contains(call.name) ||
        turn == null ||
        call.run.id != turn.scope.run.id ||
        call.executionScope?.advertises(call.name) != true ||
        !identical(operation, turn.scope.token.transferOperation) ||
        operation is! AiTransferConsentOperation ||
        identity == null ||
        !operation.isCurrentFor(identity) ||
        call.requestIsCurrent?.call() != true ||
        !turn.scope.token.requestIsCurrent) {
      throw StateError('evaluation_auxiliary_native_authority');
    }
    turn.scope.token.requirePrivacyCurrent();
  }

  requireCurrent();
  final invocation = _AuxiliaryInvocation(kind, call, requireCurrent);
  return runZoned(
    () => Future<T>.sync(invoke).whenComplete(() => invocation.active = false),
    zoneValues: {_auxiliaryPhase: invocation},
  );
}

/// Rejects phase strings or stale authority without actual invocation provenance.
bool evaluationAuxiliaryPhaseIsCurrent(String kind) {
  final invocation = Zone.current[_auxiliaryPhase];
  if (invocation is! _AuxiliaryInvocation ||
      !invocation.active ||
      invocation.kind != kind) {
    return false;
  }
  invocation.requireCurrent();
  return true;
}

/// Binds transferred bytes and opaque authority to this exact native call.
bool evaluationAuxiliarySourceMatches(Object? operation, List<int> bytes) {
  final invocation = Zone.current[_auxiliaryPhase];
  if (invocation is! _AuxiliaryInvocation ||
      !evaluationAuxiliaryPhaseIsCurrent(invocation.kind) ||
      !identical(operation, invocation.call.transferOperation)) {
    return false;
  }
  final source =
      invocation.call.preparedEgressBytes[ocrEgressHandle(invocation.call)];
  if (source == null || source.length != bytes.length) return false;
  for (var index = 0; index < bytes.length; index++) {
    if (source[index] != bytes[index]) return false;
  }
  return true;
}

class EvaluationContextCompressor extends ContextCompressor {
  EvaluationContextCompressor({required super.texts});

  @override
  Future<CompressionResult> compress({
    required SessionStore store,
    required AgentSessionRecord session,
    required List<SessionMessage> active,
    required CompressionSummarizer summarizer,
    required int contextLength,
    bool force = false,
    String? focusTopic,
    String? modelKey,
    int fixedTokens = 0,
    int? maxOutputTokens,
    void Function()? requireCurrent,
  }) => runZoned(
    () => super.compress(
      store: store,
      session: session,
      active: active,
      summarizer: summarizer,
      contextLength: contextLength,
      force: force,
      focusTopic: focusTopic,
      modelKey: modelKey,
      fixedTokens: fixedTokens,
      maxOutputTokens: maxOutputTokens,
      requireCurrent: requireCurrent,
    ),
    zoneValues: {_compressionPhase: true},
  );
}
