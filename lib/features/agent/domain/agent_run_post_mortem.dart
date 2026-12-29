// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import 'agent_failure_taxonomy.dart';
import 'agent_run_vitals.dart';

enum AgentPostMortemAction {
  retry,
  continueMoreSteps,
  connectAccount,
  checkConnection,
  openModelSettings,
  steerNextTime,
}

/// Persisted-safe, parse-only summary of why a terminal run stopped.
///
/// This deliberately excludes prompts, results, and raw error text. The only
/// strings retained are machine status tokens and values already approved for
/// audit UI (capability, host, and routed model identifier).
class AgentRunPostMortem {
  const AgentRunPostMortem({
    required this.category,
    required this.statusReason,
    required this.failingCapability,
    required this.failingHost,
    required this.modelUsed,
    required this.stepsCompleted,
    required this.elapsed,
    required this.artifactsWritten,
    required this.recommendedActions,
    required this.connectorRecoveryHandled,
    required this.toolIterationLimit,
  });

  static AgentRunPostMortem? fromRun(
    AgentRun run,
    List<AgentRunStep> steps, {
    bool connectorRecoveryHandled = false,
  }) {
    final metadata = _decodeMap(run.metadata);
    final vitals = AgentRunVitals.fromRun(run, steps);
    final statusReason = _safeToken(metadata?['statusReason']);
    final interrupted =
        statusReason == 'interrupted' && metadata?['recoverable'] == true;
    final iterationLimited =
        statusReason == 'tool_iteration_limit' ||
        vitals.toolIterationLimitReached;
    final eligible =
        run.status == AgentRunStatus.failed || interrupted || iterationLimited;
    if (!eligible || (run.status == AgentRunStatus.cancelled && !interrupted)) {
      return null;
    }

    AgentRunStep? failingStep;
    for (final step in steps) {
      if (step.status != AgentRunStepStatus.failed) continue;
      final current = failingStep;
      if (current == null ||
          step.stepIndex > current.stepIndex ||
          step.stepIndex == current.stepIndex && step.id > current.id) {
        failingStep = step;
      }
    }
    final failingAudit = _decodeMap(failingStep?.outputJson);
    final safeResultFields = failingAudit?['safeResultFields'];
    final host = safeResultFields is Map
        ? _safeHost(safeResultFields['host'])
        : null;
    final category = vitals.failureCategory;
    final actions = _actionsFor(
      category: category,
      statusReason: statusReason,
      interrupted: interrupted,
      iterationLimited: iterationLimited,
      connectorRecoveryHandled: connectorRecoveryHandled,
    );

    return AgentRunPostMortem(
      category: category,
      statusReason: statusReason,
      failingCapability: _safeCapability(failingStep?.capability),
      failingHost: host,
      modelUsed: _safeModel(metadata?['tierModelUsed']),
      stepsCompleted: steps
          .where((step) => step.status == AgentRunStepStatus.completed)
          .length,
      elapsed: vitals.elapsed,
      artifactsWritten: steps
          .where(
            (step) =>
                step.status == AgentRunStepStatus.completed &&
                _isArtifactWriter(step),
          )
          .length,
      recommendedActions: actions,
      connectorRecoveryHandled: connectorRecoveryHandled,
      toolIterationLimit: vitals.maxToolIterations,
    );
  }

  final AgentFailureCategory? category;
  final String? statusReason;
  final String? failingCapability;
  final String? failingHost;
  final String? modelUsed;
  final int stepsCompleted;
  final Duration elapsed;
  final int artifactsWritten;
  final List<AgentPostMortemAction> recommendedActions;
  final bool connectorRecoveryHandled;
  final int? toolIterationLimit;

  static List<AgentPostMortemAction> _actionsFor({
    required AgentFailureCategory? category,
    required String? statusReason,
    required bool interrupted,
    required bool iterationLimited,
    required bool connectorRecoveryHandled,
  }) {
    if (iterationLimited) {
      return const [AgentPostMortemAction.continueMoreSteps];
    }
    if (interrupted || category == AgentFailureCategory.interrupted) {
      return const [AgentPostMortemAction.retry];
    }
    if (statusReason?.contains('provider') == true ||
        statusReason?.contains('model') == true) {
      return const [
        AgentPostMortemAction.openModelSettings,
        AgentPostMortemAction.retry,
      ];
    }
    return switch (category) {
      AgentFailureCategory.network => const [
        AgentPostMortemAction.checkConnection,
        AgentPostMortemAction.retry,
      ],
      AgentFailureCategory.rateLimited => const [
        AgentPostMortemAction.openModelSettings,
        AgentPostMortemAction.retry,
      ],
      AgentFailureCategory.blockedLogin || AgentFailureCategory.scopeMissing =>
        connectorRecoveryHandled
            ? const <AgentPostMortemAction>[]
            : const [AgentPostMortemAction.connectAccount],
      AgentFailureCategory.permissionDenied => const [
        AgentPostMortemAction.retry,
      ],
      AgentFailureCategory.captchaRequired ||
      AgentFailureCategory.confirmationRequired => const [
        AgentPostMortemAction.steerNextTime,
        AgentPostMortemAction.retry,
      ],
      AgentFailureCategory.missingInput ||
      AgentFailureCategory.ambiguousTarget ||
      AgentFailureCategory.unsupportedOperation ||
      AgentFailureCategory.staleRevision ||
      null => const [AgentPostMortemAction.retry],
      AgentFailureCategory.interrupted => const [AgentPostMortemAction.retry],
    };
  }

  static Map<String, dynamic>? _decodeMap(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        throw const FormatException('Expected post-mortem metadata object');
      }
      return decoded.map((key, value) => MapEntry(key.toString(), value));
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentPostMortemMetadataDegraded,
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  static String? _safeToken(Object? raw) {
    final value = raw?.toString().trim();
    if (value == null || !RegExp(r'^[a-z][a-z0-9_]{0,79}$').hasMatch(value)) {
      return null;
    }
    return value;
  }

  static String? _safeCapability(Object? raw) {
    final value = raw?.toString().trim();
    if (value == null || !RegExp(r'^[A-Za-z0-9_.:-]{1,120}$').hasMatch(value)) {
      return null;
    }
    return value;
  }

  static String? _safeHost(Object? raw) {
    final value = raw?.toString().trim();
    if (value == null ||
        !RegExp(r'^[A-Za-z0-9.-]{1,253}$').hasMatch(value) ||
        value.contains('..')) {
      return null;
    }
    return value;
  }

  static String? _safeModel(Object? raw) {
    final value = raw?.toString().trim();
    if (value == null ||
        !RegExp(r'^[A-Za-z0-9_./:-]{1,160}$').hasMatch(value)) {
      return null;
    }
    return value;
  }

  static bool _isArtifactWriter(AgentRunStep step) {
    final capability = step.capability;
    if (capability == 'agent_workspace_create_artifact' ||
        capability == 'agent_workspace_create_text_artifact' ||
        capability?.startsWith('agent_workspace_write_') == true &&
            capability?.endsWith('_artifact') == true) {
      return true;
    }
    final audit = _decodeMap(step.outputJson);
    return audit?['category'] == 'workspace_artifact_write';
  }
}
