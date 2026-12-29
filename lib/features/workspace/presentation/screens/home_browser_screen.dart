// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/page_transitions.dart';
import '../../../../shared/widgets/open_rail/kit/note.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../../domain/workspace_path.dart';
import '../providers/workspace_browser_providers.dart';
import '../widgets/workspace_browser_view.dart';

/// Opens the Home browser above the current route.
Future<void> openHomeBrowser(BuildContext context) {
  return Navigator.of(
    context,
  ).push<void>(platformPageRoute(builder: (_) => const HomeBrowserScreen()));
}

/// Browse `/home`: the files the agent keeps across every chat — trackers,
/// the memory archive, scheduled-task state and its identity (SOUL.md).
class HomeBrowserScreen extends StatelessWidget {
  /// Creates the screen.
  const HomeBrowserScreen({super.key});

  /// The Home mount root.
  static const root = WorkspaceLocation.home(
    WorkspacePath.root(WorkspaceMount.home),
  );

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsScaffold(
      title: l10n.runtimeHomeTitle,
      child: WorkspaceBrowserView(
        root: root,
        rootLabel: l10n.runtimeHomeTitle,
        deleteConsequence: l10n.runtimeHomeDeleteConsequence,
        emptyTitle: l10n.runtimeHomeEmptyHomeTitle,
        emptyBody: l10n.runtimeHomeEmptyHomeBody,
        header: OpenRailNote(l10n.runtimeHomeIntro),
      ),
    );
  }
}
