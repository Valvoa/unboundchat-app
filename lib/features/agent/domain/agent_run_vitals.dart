// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../core/database/database.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import 'agent_failure_taxonomy.dart';
import 'agent_run_usage.dart';

enum AgentRunSelfCheckVerdict { pass, revise }

class AgentRunVitals {
  const AgentRunVitals({
    required this.elapsed,
    required this.stepCount,
    required this.totalTokens,
    required this.totalCost,
    required this.selfCheckVerdict,
    required this.failureCategory,
    required this.childRunCount,
    required this.toolIterationsUsed,
    required this.maxToolIterations,
    required this.toolIterationLimitReached,
  });

  factory AgentRunVitals.fromRun(AgentRun run, List<AgentRunStep> steps) {
    final metadata = _decodeMetadata(run.metadata);
    final usage = AgentRunUsage.fromMetadata(metadata);
    final selfCheck = metadata?['agentSelfCheck'];
    final verdict = selfCheck is Map
        ? switch (selfCheck['verdict']?.toString().trim()) {
            'pass' => AgentRunSelfCheckVerdict.pass,
            'revise' => AgentRunSelfCheckVerdict.revise,
            _ => null,
          }
        : null;
    final end = run.completedAt ?? run.updatedAt;
    return AgentRunVitals(
      elapsed: end.isBefore(run.createdAt)
          ? Duration.zero
          : end.difference(run.createdAt),
      stepCount: steps.length,
      totalTokens: usage.totalTokens,
      totalCost: usage.totalCost,
      selfCheckVerdict: verdict,
      failureCategory: AgentFailureCategory.fromJson(
        metadata?[agentFailureCategoryMetadataKey],
      ),
      childRunCount: steps
          .where((step) => step.capability == 'delegate_task')
          .length,
      toolIterationsUsed: _readInt(metadata?['toolIterationsUsed']),
      maxToolIterations: _readInt(metadata?['maxToolIterations']),
      toolIterationLimitReached: metadata?['toolIterationLimitReached'] == true,
    );
  }

  final Duration elapsed;
  final int stepCount;
  final int totalTokens;
  final double totalCost;
  final AgentRunSelfCheckVerdict? selfCheckVerdict;
  final AgentFailureCategory? failureCategory;
  final int childRunCount;
  final int? toolIterationsUsed;
  final int? maxToolIterations;
  final bool toolIterationLimitReached;

  int? get remainingToolIterations {
    final used = toolIterationsUsed;
    final cap = maxToolIterations;
    if (used == null || cap == null) return null;
    return cap - used;
  }

  static int? _readInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '');
  }

  static Map<String, dynamic>? _decodeMetadata(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        throw const FormatException('Expected run vitals metadata object');
      }
      return decoded.map((key, value) => MapEntry(key.toString(), value));
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentRunVitalsMetadataTrace,
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }
}
