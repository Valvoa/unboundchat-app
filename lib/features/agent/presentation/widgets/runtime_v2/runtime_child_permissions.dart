// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/database/database.dart';
import '../../../data/providers/agent_run_state_provider.dart';
import '../../../domain/agent_permission.dart';
import '../agent_run_timeline.dart';

/// Addresses a native child's exact pending request from every runtime view.
///
/// Roots retain their existing actions. A child without saved lineage refuses
/// the action instead of exposing conversation-wide trust controls.
Future<bool> Function(bool allow)? runtimeDelegatedPermissionDecision(
  WidgetRef ref,
  AgentRun run,
  AgentPermissionRequest request,
) {
  if (run.runType != 'agent_v2_child') return null;
  final parentRunId = run.parentRunId;
  if (parentRunId == null) return (_) async => false;
  return (allow) => ref
      .read(agentRunPermissionActionsProvider)
      .resolveDelegatedRequest(
        runId: run.id,
        parentRunId: parentRunId,
        request: request,
        allow: allow,
      );
}

/// Existing approval controls addressed to the delegated run that is waiting.
class RuntimeChildPermissions extends ConsumerWidget {
  /// Creates delegated approval rows without combining their grants.
  const RuntimeChildPermissions({super.key, required this.children});

  /// Current children with a live permission request.
  final List<AgentRunTimelineState> children;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final child in children) ...[
        Text(
          '${AppLocalizations.of(context)!.agentRunPaneSubtask}: '
          '${child.run!.title}',
          style: AppTypography.controlValue.copyWith(
            color: context.chroma.textSecondary,
          ),
        ),
        for (final request in child.permissionState.pendingRequests)
          AgentPermissionRequestRow(
            key: ValueKey(
              '${child.syncId}:${request.requestKey}:${request.requestedAt}',
            ),
            runId: child.run!.id,
            request: request,
            conversationId: child.run!.conversationId,
            onDecision: runtimeDelegatedPermissionDecision(
              ref,
              child.run!,
              request,
            ),
          ),
      ],
    ],
  );
}
