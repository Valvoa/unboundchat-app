// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/database/database.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../providers/runtime_project_providers.dart';
import 'project_picker_sheet.dart';

/// Moves [conversation] into a project, or out of its project, through the
/// project picker (agent runtime v2's replacement for "Move to folder").
Future<void> showMoveToProjectSheet(
  BuildContext context,
  WidgetRef ref,
  Conversation conversation,
) {
  final l10n = AppLocalizations.of(context)!;
  return ProjectPickerSheet.show(
    context: context,
    selectedProjectId: conversation.projectId,
    onSelected: (project) async {
      await ref
          .read(runtimeProjectActionsProvider)
          .moveChat(conversation.id, project?.id);
      final message = project == null
          ? l10n.runtimeProjectsChatRemoved
          : l10n.runtimeProjectsChatMoved(project.name);
      if (context.mounted) AppFeedback.success(context, message);
    },
  );
}
