// SPDX-License-Identifier: MIT
// Evaluation-only exact native invocation provenance, never model arguments.
import 'dart:async';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';

final _invocationKey = Object();

/// Read-only identity populated solely by genuine native lifecycle callbacks.
final class EvaluationInvocationIdentity {
  EvaluationInvocationIdentity._(this._call, this.parentStepId);
  final AgentCapabilityCall _call;
  final int? parentStepId;
  int? _stepId;
  bool _invalid = false;
  bool _closed = false;
  int? get stepId => _invalid || _closed ? null : _stepId;

  bool _matches(AgentCapabilityCall call) =>
      !_closed &&
      !_invalid &&
      call.run.id == _call.run.id &&
      call.name == _call.name &&
      identical(call.arguments, _call.arguments);
}

/// Returns authority only inside the actual owning kernel invocation zone.
EvaluationInvocationIdentity? evaluationInvocationFor(
  AgentCapabilityCall call,
) {
  final value = Zone.current[_invocationKey];
  return value is EvaluationInvocationIdentity && value._matches(call)
      ? value
      : null;
}

/// Transparent kernel subclass: identical native execution and callback owners.
class EvaluationObservedCapabilityKernel extends AgentCapabilityKernel {
  EvaluationObservedCapabilityKernel(
    super.executors, {
    required super.runRepository,
    required super.permissionService,
  });

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final parent = Zone.current[_invocationKey];
    final identity = EvaluationInvocationIdentity._(
      call,
      parent is EvaluationInvocationIdentity &&
              !parent._closed &&
              parent._call.run.id == call.run.id &&
              parent._call.name == 'v2_execute_code'
          ? parent.stepId
          : null,
    );
    final observed = AgentCapabilityCall(
      run: call.run,
      name: call.name,
      arguments: call.arguments,
      executionScope: call.executionScope,
      modelId: call.modelId,
      modelSupportsVision: call.modelSupportsVision,
      modelSupportsFiles: call.modelSupportsFiles,
      modelSupportsZdr: call.modelSupportsZdr,
      zdrEnabled: call.zdrEnabled,
      isCancelled: call.isCancelled,
      cancellationSignal: call.cancellationSignal,
      requestIsCurrent: call.requestIsCurrent,
      requireRequestCurrent: call.requireRequestCurrent,
      transferOperation: call.transferOperation,
      trustedUrlFetchHosts: call.trustedUrlFetchHosts,
      delegateTask: call.delegateTask,
      budgetParent: call.budgetParent,
      preparedEgressBytes: call.preparedEgressBytes,
      onStepStarted: (id) {
        if (identity._stepId != null) identity._invalid = true;
        identity._stepId = id;
        call.onStepStarted?.call(id);
      },
      onStepFinished: (id) {
        if (id != identity._stepId) identity._invalid = true;
        call.onStepFinished?.call(id);
      },
    );
    try {
      return await runZoned(
        () => super.execute(observed),
        zoneValues: {_invocationKey: identity},
      );
    } finally {
      identity._closed = true;
    }
  }
}
