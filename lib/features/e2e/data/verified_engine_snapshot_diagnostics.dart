// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/database_provider.dart';
import '../../../core/errors/exceptions.dart';
import '../../../services/e2e/agent_profile.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../hermes/verified_engine_snapshot.dart';

export '../../hermes/verified_engine_snapshot.dart';

/// Presentation may retain history with absent or malformed old metadata.
/// The data kernel uses the throwing parser and its injected diagnostic sink.
VerifiedEngineSnapshot? readVerifiedEngineSnapshot(String? raw) {
  try {
    return VerifiedEngineSnapshot.parse(raw);
  } on Object catch (error) {
    AppLogger.instance.event(
      LogEvents.apiAgentProfileDegraded,
      fields: {
        'operation': LogValue.token('conversation_engine_snapshot'),
        'reason': LogValue.token('invalid_snapshot'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          AppErrorCode.agentEngineSnapshotInvalid,
        ),
      },
    );
    return null;
  }
}

/// The database owner scopes observations across conversation provider rebuilds.
final engineSnapshotDiagnosticsProvider = Provider<EngineSnapshotDiagnostics>((
  ref,
) {
  ref.watch(databaseProvider);
  return EngineSnapshotDiagnostics();
});

/// Keep persistent fallback visibility without reporting every poll as new.
/// Expire retired observations only after the reminder interval; an eviction
/// must never make an unchanged agent report early.
class EngineSnapshotDiagnostics {
  EngineSnapshotDiagnostics({DateTime Function()? now})
    : _now = now ?? DateTime.now;

  static const repeatInterval = Duration(hours: 6);
  final DateTime Function() _now;
  final _observations =
      <(String?, int), ({String state, DateTime observedAt})>{};
  final _reports = <(String?, String), DateTime>{};
  final _lastReports = <String?, ({String state, DateTime reportedAt})>{};

  void observe(
    String? gatewayId, {
    required int conversationId,
    AgentProfile? live,
    VerifiedEngineSnapshot? snapshot,
  }) {
    final state = live != null
        ? 'live_${live.engine.name}'
        : snapshot != null
        ? 'retained_${snapshot.engineKind.name}'
        : 'missing';
    final now = _now();
    _observations.removeWhere(
      (_, observation) =>
          now.difference(observation.observedAt) >= repeatInterval,
    );
    _reports.removeWhere(
      (_, reportedAt) => now.difference(reportedAt) >= repeatInterval,
    );
    _lastReports.removeWhere(
      (_, report) => now.difference(report.reportedAt) >= repeatInterval,
    );
    final key = (gatewayId, conversationId);
    final previous = _observations[key];
    _observations[key] = (state: state, observedAt: now);
    // Different chats can have different retained metadata. Alternating their
    // unchanged observations is not a transition. Real row/profile changes
    // can report again, with simultaneous changes coalesced per agent.
    final transitioned = previous != null && previous.state != state;
    final report =
        !_reports.containsKey((gatewayId, state)) ||
        (transitioned && _lastReports[gatewayId]?.state != state);
    if (!report) return;
    _reports[(gatewayId, state)] = now;
    _lastReports[gatewayId] = (state: state, reportedAt: now);
    engineSnapshotDiagnostic(
      live != null
          ? 'live_profile'
          : snapshot == null
          ? 'missing_snapshot'
          : 'retained_snapshot',
      emit: AppLogger.instance.event,
      engine: live?.engine ?? snapshot?.engineKind,
      gatewayId: gatewayId,
    );
  }
}
