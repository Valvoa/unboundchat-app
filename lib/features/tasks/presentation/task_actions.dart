// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../core/config/interaction_budgets.dart';
import '../../../core/async/bounded.dart';
import '../../../core/errors/exceptions.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../shared/utils/guarded_action.dart';
import '../../../shared/widgets/app_feedback.dart';
import '../data/tasks_providers.dart';
import '../domain/task_item.dart';
import 'widgets/task_labels.dart';

/// Applies [operations] as the user and reports the outcome on screen.
///
/// Returns the committed outcome, or null when nothing was saved: the write
/// failed or the repository refused the batch (a refusal names
/// its reason in a message instead of a log line, since it is not a fault).
/// A committed batch whose reminder could not be scheduled still returns its
/// outcome, with a warning.
Future<TaskBatchOutcome?> applyUserTaskOperations(
  BuildContext context,
  WidgetRef ref,
  List<TaskOperation> operations, {
  required String action,
}) async {
  if (!context.mounted) return null;
  // A deadline cannot establish whether storage committed. Retain this exact
  // batch through reminder settlement, including a human-paced OS permission
  // prompt, so the editor/quick-add busy guard cannot enable a duplicate retry.
  final repository = ref.read(tasksRepositoryProvider);
  final pending = Future<TaskBatchOutcome>.sync(
    () => repository.apply(operations, actor: TaskActor.user),
  );
  late TaskBatchOutcome outcome;
  try {
    try {
      outcome = await bounded(
        pending,
        within: InteractionBudgets.storage,
        onTimeout: LogEvents.agentRuntimeTasksSaveFailed,
        fields: {'action': LogValue.token(action)},
      );
    } on TimeoutException {
      try {
        outcome = await pending;
      } catch (error, stackTrace) {
        reportActionFailure(
          event: LogEvents.agentRuntimeTasksSaveFailed,
          errorCode: AppErrorCode.boundedOperationFailed,
          error: error,
          stackTrace: stackTrace,
          fields: {'action': LogValue.token(action)},
        );
        rethrow;
      }
    }
    // bounded owns initial failure diagnostics; late failures are reported
    // above because the deadline has already returned its unknown outcome.
  } catch (error) {
    if (context.mounted) {
      AppFeedback.error(
        context,
        AppLocalizations.of(context)!.runtimeTasksErrorSave,
      );
    }
    return null;
  }
  if (!context.mounted) return null;
  final l10n = AppLocalizations.of(context)!;
  if (!outcome.success) {
    AppFeedback.error(context, taskErrorMessage(l10n, outcome.error));
    return null;
  }
  if (outcome.error != null) {
    AppFeedback.warning(context, taskErrorMessage(l10n, outcome.error));
  }
  return outcome;
}

/// Marks [task] done or open again. Completing offers Undo.
Future<void> toggleTaskDone(
  BuildContext context,
  WidgetRef ref,
  TaskItem task,
) async {
  final completing = task.status != TaskStatus.done;
  final outcome = await applyUserTaskOperations(context, ref, [
    completing ? TaskComplete(task.uuid) : TaskReopen(task.uuid),
  ], action: completing ? 'complete' : 'reopen');
  if (outcome == null || !completing || !context.mounted) return;
  final l10n = AppLocalizations.of(context)!;
  AppFeedback.show(
    context,
    message: l10n.runtimeTasksCompleted,
    level: FeedbackLevel.success,
    actionLabel: l10n.runtimeTasksUndo,
    onAction: () {
      if (!context.mounted) return;
      unawaited(
        applyUserTaskOperations(context, ref, [
          TaskReopen(task.uuid),
        ], action: 'reopen'),
      );
    },
  );
}
