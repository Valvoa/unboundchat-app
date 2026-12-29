// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../domain/workspace_path.dart';

/// Human file size: "812 B", "4.2 KB", "13 MB".
String formatWorkspaceBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB'];
  var value = bytes / 1024;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  final digits = value >= 10 ? 0 : 1;
  return '${value.toStringAsFixed(digits)} ${units[unit]}';
}

/// Uppercase extension shown on a file glyph ("CSV", "MD"), or "FILE".
String workspaceExtensionLabel(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot == name.length - 1) return 'FILE';
  final extension = name.substring(dot + 1).toUpperCase();
  return extension.length > 4 ? extension.substring(0, 4) : extension;
}

/// Who last wrote a file or revision.
String workspaceActorLabel(AppLocalizations l10n, WorkspaceActor? actor) =>
    switch (actor) {
      WorkspaceActor.user || null => l10n.runtimeHomeActorYou,
      WorkspaceActor.agent => l10n.runtimeHomeActorAgent,
      WorkspaceActor.backgroundReview ||
      WorkspaceActor.curator => l10n.runtimeHomeActorLearning,
      WorkspaceActor.migration => l10n.runtimeHomeActorUpgrade,
      WorkspaceActor.sync => l10n.runtimeHomeActorSync,
    };

/// A modification time as a date, with the time of day when it is today.
String workspaceWhenLabel(BuildContext context, DateTime value, DateTime now) {
  final locale = Localizations.localeOf(context).toString();
  final local = value.toLocal();
  final sameDay =
      local.year == now.year &&
      local.month == now.month &&
      local.day == now.day;
  if (sameDay) return DateFormat.jm(locale).format(local);
  if (local.year == now.year) return DateFormat.MMMd(locale).format(local);
  return DateFormat.yMMMd(locale).format(local);
}

/// A plain-language hint for the files the runtime itself reads (Home's
/// identity, archive, trackers and schedules; a project's `AGENTS.md`), so a
/// user browsing a mount knows what they are looking at.
String? workspacePathHint(AppLocalizations l10n, WorkspacePath path) {
  if (path.mount == WorkspaceMount.project) {
    return path.relative == 'AGENTS.md'
        ? l10n.runtimeProjectsInstructionsTitle
        : null;
  }
  if (path.mount != WorkspaceMount.home) return null;
  return switch (path.relative) {
    'SOUL.md' => l10n.runtimeHomeHintSoul,
    'memory-archive.md' => l10n.runtimeHomeHintMemoryArchive,
    'trackers' => l10n.runtimeHomeHintTrackers,
    'cron' => l10n.runtimeHomeHintCron,
    _ => null,
  };
}
