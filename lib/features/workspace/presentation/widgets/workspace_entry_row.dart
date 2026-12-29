// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/circular_icon_button.dart';
import '../../domain/workspace_file_store.dart';
import '../workspace_labels.dart';

/// What a workspace row's menu asked for.
enum WorkspaceEntryAction {
  /// Open the file preview.
  preview,

  /// Rename the file.
  rename,

  /// Move the file to another folder.
  move,

  /// Show the file's revisions.
  history,

  /// Save or share a copy.
  export,

  /// Delete the file or folder.
  delete,
}

/// The Open Rail file glyph: a folded-corner page carrying the extension.
class WorkspaceFileGlyph extends StatelessWidget {
  /// Creates the glyph for [name].
  const WorkspaceFileGlyph({super.key, required this.name});

  /// File name; its extension is printed on the page.
  final String name;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return ExcludeSemantics(
      child: Container(
        width: 36,
        height: 40,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: chroma.surfaceRaised,
          borderRadius: const BorderRadiusDirectional.only(
            topStart: Radius.circular(6),
            topEnd: Radius.circular(12),
            bottomStart: Radius.circular(6),
            bottomEnd: Radius.circular(6),
          ).resolve(Directionality.of(context)),
          border: Border.all(color: chroma.borderSubtle),
        ),
        child: Text(
          workspaceExtensionLabel(name),
          maxLines: 1,
          style: AppTypography.metaMono.copyWith(
            fontSize: 9,
            fontWeight: FontWeight.w700,
            color: chroma.accentInk,
          ),
        ),
      ),
    );
  }
}

/// A folder tile matching [WorkspaceFileGlyph]'s footprint.
class WorkspaceFolderGlyph extends StatelessWidget {
  /// Creates the tile.
  const WorkspaceFolderGlyph({super.key});

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return ExcludeSemantics(
      child: Container(
        width: 36,
        height: 40,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: chroma.accentContainer,
          borderRadius: BorderRadius.circular(AppRadius.tile),
          border: Border.all(color: chroma.accentBorder),
        ),
        child: Icon(AppIcons.folderOutlined, size: 18, color: chroma.accentInk),
      ),
    );
  }
}

/// One file or folder in a workspace browser.
class WorkspaceEntryRow extends StatelessWidget {
  /// Creates a row.
  const WorkspaceEntryRow({
    super.key,
    required this.entry,
    required this.now,
    required this.onOpen,
    required this.onAction,
    this.hint,
    this.childCount,
  });

  /// The file or folder.
  final WorkspaceEntry entry;

  /// Presentation clock for modification times.
  final DateTime now;

  /// Open the folder or preview the file.
  final VoidCallback onOpen;

  /// A menu action.
  final ValueChanged<WorkspaceEntryAction> onAction;

  /// Plain-language description replacing the metadata line.
  final String? hint;

  /// Files inside a folder, when known.
  final int? childCount;

  bool get _folder => entry.kind == WorkspaceEntryKind.directory;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final String meta;
    if (hint != null) {
      meta = hint!;
    } else if (_folder) {
      meta = childCount == null
          ? l10n.runtimeHomeFolder
          : l10n.runtimeHomeFileCount(childCount!);
    } else {
      meta = [
        formatWorkspaceBytes(entry.sizeBytes),
        workspaceWhenLabel(context, entry.updatedAt, now),
        workspaceActorLabel(l10n, entry.lastWriter),
      ].join(' · ');
    }
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onLongPressStart: (details) => _menu(context, details.globalPosition),
      onSecondaryTapDown: (details) => _menu(context, details.globalPosition),
      child: Interactive(
        style: InteractiveStyle.settingsRow,
        onTap: onOpen,
        semanticLabel: _folder
            ? l10n.runtimeHomeFolderLabel(entry.path.name)
            : entry.path.name,
        padding: const EdgeInsetsDirectional.fromSTEB(
          AppSpacing.l,
          10,
          AppSpacing.xs,
          10,
        ),
        child: Row(
          children: [
            if (_folder)
              const WorkspaceFolderGlyph()
            else
              WorkspaceFileGlyph(name: entry.path.name),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    entry.path.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.settingsTitle.copyWith(
                      color: chroma.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    meta,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.supporting.copyWith(
                      fontSize: 11.5,
                      color: chroma.textTertiary,
                    ),
                  ),
                ],
              ),
            ),
            Builder(
              builder: (buttonContext) => CircularIconButton(
                icon: AppIcons.moreVert,
                tooltip: l10n.runtimeHomeMoreActions(entry.path.name),
                onPressed: () {
                  final box = buttonContext.findRenderObject() as RenderBox?;
                  _menu(
                    context,
                    box == null
                        ? Offset.zero
                        : box.localToGlobal(box.size.bottomRight(Offset.zero)),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _menu(BuildContext context, Offset position) async {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    PopupMenuItem<WorkspaceEntryAction> item(
      WorkspaceEntryAction value,
      IconData icon,
      String label, {
      bool danger = false,
    }) => PopupMenuItem(
      value: value,
      child: Row(
        children: [
          Icon(
            icon,
            size: 20,
            color: danger ? chroma.danger : chroma.textSecondary,
          ),
          const SizedBox(width: AppSpacing.m),
          Flexible(
            child: Text(
              label,
              style: AppTypography.controlValue.copyWith(
                fontSize: 14,
                color: danger ? chroma.danger : chroma.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
    final selected = await showAppMenu<WorkspaceEntryAction>(
      context: context,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        position.dx + 1,
        position.dy + 1,
      ),
      items: [
        if (!_folder) ...[
          item(
            WorkspaceEntryAction.preview,
            AppIcons.visibilityOutlined,
            l10n.runtimeHomePreview,
          ),
          item(WorkspaceEntryAction.rename, AppIcons.editOutlined, l10n.rename),
          item(
            WorkspaceEntryAction.move,
            AppIcons.driveFileMove,
            l10n.runtimeHomeMove,
          ),
          item(
            WorkspaceEntryAction.history,
            AppIcons.history,
            l10n.runtimeHomeVersionHistory,
          ),
          item(
            WorkspaceEntryAction.export,
            AppIcons.shareOutlined,
            l10n.runtimeHomeExport,
          ),
          const PopupMenuDivider(),
        ],
        item(
          WorkspaceEntryAction.delete,
          AppIcons.deleteOutline,
          l10n.delete,
          danger: true,
        ),
      ],
    );
    if (selected != null) onAction(selected);
  }
}
