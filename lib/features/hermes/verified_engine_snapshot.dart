// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../../services/e2e/agent_profile.dart';
import '../../services/logging/log_event.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';

/// Presentation evidence only. It carries no routing or capability authority.
final class VerifiedEngineSnapshot {
  const VerifiedEngineSnapshot(this.engineKind, this.verifiedAt);

  static const settingsKey = 'verifiedEngine';
  final AgentEngineKind engineKind;
  final DateTime verifiedAt;

  Map<String, dynamic> toJson() => {
    'engineKind': engineKind.name,
    'verifiedAt': verifiedAt.toUtc().toIso8601String(),
  };

  AgentProfile get presentationProfile => AgentProfile(
    engine: engineKind,
    state: AgentProfileState.unreachable,
    capabilities: engineKind == AgentEngineKind.openclaw
        ? AgentCapabilities.openclaw
        : AgentCapabilities.hermes,
  );

  /// Invalid data propagates to the caller's diagnostic boundary.
  static VerifiedEngineSnapshot? parse(String? raw) {
    if (raw == null) return null;
    final settings = jsonDecode(raw) as Map<String, dynamic>;
    final value = settings[settingsKey];
    if (value == null) return null;
    final snapshot = value as Map<String, dynamic>;
    if (snapshot.length != 2) throw const FormatException('snapshot_shape');
    return VerifiedEngineSnapshot(
      AgentEngineKind.values.byName(snapshot['engineKind'] as String),
      DateTime.parse(snapshot['verifiedAt'] as String),
    );
  }
}

void engineSnapshotDiagnostic(
  String reason, {
  required void Function(LogEvent, {required Map<String, LogValue> fields})
  emit,
  AgentEngineKind? engine,
  Object? error,
  int count = 0,
  String? gatewayId,
  Duration? elapsed,
}) {
  final degraded = error != null || reason == 'missing_snapshot';
  emit(
    reason == 'started'
        ? LogEvents.apiAgentProfileStarted
        : reason == 'snapshot_store_failed'
        ? LogEvents.apiAgentProfileFailed
        : degraded
        ? LogEvents.apiAgentProfileDegraded
        : LogEvents.apiAgentProfileOk,
    fields: {
      'operation': LogValue.token('conversation_engine_snapshot'),
      'reason': LogValue.token(reason),
      if (engine != null) 'engine': LogValue.token(engine.name),
      'count': LogValue.count(count),
      if (gatewayId != null) 'gateway': LogValue.ref(LogRef.gateway(gatewayId)),
      if (elapsed != null) 'elapsedMs': LogValue.elapsed(elapsed),
      if (degraded) ...{
        'errorRuntimeType': LogValue.errorType(
          error ?? StateError('missing_snapshot'),
        ),
        'errorCode': LogValue.errorCode(
          reason == 'missing_snapshot'
              ? AppErrorCode.agentEngineSnapshotMissing
              : reason == 'snapshot_store_failed'
              ? AppErrorCode.agentEngineSnapshotStoreFailed
              : AppErrorCode.agentEngineSnapshotInvalid,
        ),
      },
    },
  );
}
