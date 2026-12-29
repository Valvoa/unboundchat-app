// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../core/database/database.dart';
import '../../core/database/tables.dart';
import '../../features/agent/data/repositories/agent_run_repository.dart';
import '../../features/agent/domain/agent_external_action_draft.dart';
import '../../features/agent/domain/agent_permission.dart';
import '../agent/agent_orchestrator_models.dart';
import '../agent/agent_permission_service.dart';
import '../agent/agent_run_lifecycle.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// A content-free identity for one displayed binary permission request.
final class AgentPermissionNotificationBinding {
  const AgentPermissionNotificationBinding._(
    this.runSyncId,
    this.requestDigest,
    this.requestedAt,
  );

  final String runSyncId;
  final String requestDigest;
  final int requestedAt;
  static const prefix = 'agentPermission:';

  /// Questions and payloads that need review stay inside the app.
  static AgentPermissionNotificationBinding? fromRun(
    AgentRun run,
    Map<String, dynamic> metadata, {
    DateTime? now,
  }) {
    final at = now ?? DateTime.now();
    if (run.isDeleted ||
        run.syncId == null ||
        !RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(run.syncId!) ||
        (run.status != AgentRunStatus.running &&
            run.status != AgentRunStatus.queued) ||
        run.progressLabel != AgentOrchestratorProgress.waitingForPermission ||
        metadata[AgentRunLifecycle.statusReason] ==
            AgentRunLifecycle.cancelling ||
        AgentExternalActionDraftState.fromRunMetadata(
          metadata,
        ).pendingDrafts(now: at).isNotEmpty) {
      return null;
    }
    final raw = metadata[agentPermissionsMetadataKey];
    final rawPending = raw is Map ? raw['pending'] : null;
    final pending = AgentPermissionState.fromRunMetadata(
      metadata,
    ).pendingRequests;
    if (rawPending is! List || rawPending.length != 1 || pending.length != 1) {
      return null;
    }
    final request = pending.single;
    if (request.capabilityName == 'agent_ask_user' || request.isExpired(at)) {
      return null;
    }
    final scope = request.scope;
    if (scope != null && RegExp(r'^[0-9a-f]{64}$').hasMatch(scope)) {
      final preview = metadata[AgentPermissionService.egressPreviewMetadataKey];
      if (preview is! Map ||
          preview['scope'] != scope ||
          preview['pageRead'] != true ||
          preview['destination'] is! String ||
          preview['action'] is! String ||
          preview['payload'] is! String ||
          preview['bytes'] is! int ||
          preview['truncated'] is! bool) {
        return null;
      }
    }
    return AgentPermissionNotificationBinding._(
      run.syncId!,
      sha256.convert(utf8.encode(request.requestKey)).toString(),
      request.requestedAt.microsecondsSinceEpoch,
    );
  }

  String actionId({required bool allow}) =>
      '$prefix${allow ? 'allow' : 'deny'}:${base64Url.encode(utf8.encode(jsonEncode([runSyncId, requestDigest, requestedAt])))}';

  static ({AgentPermissionNotificationBinding binding, bool allow})? parse(
    String? actionId,
  ) {
    if (actionId == null ||
        !actionId.startsWith(prefix) ||
        actionId.length > 2048) {
      return null;
    }
    final parts = actionId.substring(prefix.length).split(':');
    if (parts.length != 2 || !{'allow', 'deny'}.contains(parts[0])) return null;
    try {
      final values = jsonDecode(utf8.decode(base64Url.decode(parts[1])));
      if (values is! List ||
          values.length != 3 ||
          values[0] is! String ||
          values[1] is! String ||
          values[2] is! int ||
          !RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(values[0] as String) ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(values[1] as String)) {
        return null;
      }
      return (
        binding: AgentPermissionNotificationBinding._(
          values[0] as String,
          values[1] as String,
          values[2] as int,
        ),
        allow: parts[0] == 'allow',
      );
    } on FormatException {
      AppLogger.instance.event(
        LogEvents.agentRunNotificationCleanupDegraded,
        fields: {'phase': LogValue.token('invalid_permission_action')},
      );
      // An invalid native action has no authority to change a run.
      return null;
    }
  }

  bool matches(AgentPermissionNotificationBinding other) =>
      runSyncId == other.runSyncId &&
      requestDigest == other.requestDigest &&
      requestedAt == other.requestedAt;
}

/// Uses the card's permission service, inside the same transaction as the
/// exact-request check. Run watchers wake only after the outer commit.
Future<bool> answerAgentPermissionNotification({
  required AppDatabase database,
  required AgentRunRepository repository,
  required AgentPermissionService permissions,
  required AgentPermissionNotificationBinding binding,
  required bool allow,
  required bool Function() isCurrent,
  required bool Function() actionsAllowed,
}) async {
  if (!repository.ownsDatabase(database)) return false;
  try {
    return await database.transaction(() async {
      if (!isCurrent() || !actionsAllowed()) return false;
      final run = await repository.getRunBySyncId(binding.runSyncId);
      if (run == null || !isCurrent() || !actionsAllowed()) return false;
      final decoded = repository.decodeMetadataWithValidity(run.metadata);
      if (decoded.isMalformed) return false;
      final current = AgentPermissionNotificationBinding.fromRun(
        run,
        decoded.metadata,
      );
      if (current == null || !binding.matches(current)) return false;
      final request = AgentPermissionState.fromRunMetadata(
        decoded.metadata,
      ).pendingRequests.single;
      final result = allow
          ? await permissions.allowOnceForRun(
              runId: run.id,
              category: request.category,
              scope: request.scope,
            )
          : await permissions.denyForRun(
              runId: run.id,
              category: request.category,
              scope: request.scope,
            );
      // Account/lock changes during an await must roll back the whole answer.
      if (!isCurrent() || !actionsAllowed()) throw const _AnswerRetired();
      return result.applied;
    });
  } on _AnswerRetired {
    AppLogger.instance.event(
      LogEvents.agentRunNotificationCleanupDegraded,
      fields: {'phase': LogValue.token('permission_action_retired')},
    );
    return false;
  }
}

final class _AnswerRetired implements Exception {
  const _AnswerRetired();
}
