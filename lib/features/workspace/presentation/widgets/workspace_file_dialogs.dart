// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/capability_tag.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../../shared/widgets/open_rail/kit/sheet_header.dart';
import '../../../chat/presentation/providers/chat_providers.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../../settings/presentation/widgets/settings_text_field.dart';
import '../../../revisions/data/providers/revision_compare_provider.dart';
import '../../../revisions/presentation/widgets/revision_compare_sheet.dart';
import '../../domain/workspace_file_store.dart';
import '../../domain/workspace_path.dart';
import '../providers/workspace_browser_providers.dart';
import '../workspace_labels.dart';

/// Asks for a new name for [file]. Returns the trimmed name, or null.
Future<String?> showWorkspaceRenameDialog(
  BuildContext context,
  WorkspacePath file,
) {
  return showAppDialog<String>(
    context: context,
    builder: (_) => _RenameDialog(file: file),
  );
}

class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.file});

  final WorkspacePath file;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  late final _controller = TextEditingController(text: widget.file.name);

  @override
  void initState() {
    super.initState();
    // Select the stem so typing replaces the name but keeps the extension.
    final dot = widget.file.name.lastIndexOf('.');
    _controller.selection = TextSelection(
      baseOffset: 0,
      extentOffset: dot > 0 ? dot : widget.file.name.length,
    );
    _controller.addListener(_refresh);
  }

  @override
  void dispose() {
    _controller.removeListener(_refresh);
    _controller.dispose();
    super.dispose();
  }

  void _refresh() => setState(() {});

  bool get _valid =>
      WorkspaceFileActions.childPath(widget.file.parent!, _controller.text) !=
      null;

  void _submit() {
    if (!_valid) return;
    final name = _controller.text.trim();
    Navigator.pop(context, name == widget.file.name ? null : name);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final invalid = _controller.text.trim().isNotEmpty && !_valid;
    return AppDialog(
      icon: AppIcons.editOutlined,
      title: l10n.runtimeHomeRenameTitle,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          SettingsTextField(
            controller: _controller,
            hintText: l10n.runtimeHomeNameHint,
            autofocus: true,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _submit(),
          ),
          if (invalid) ...[
            const SizedBox(height: AppSpacing.s),
            Text(
              l10n.runtimeHomeNameInvalid,
              style: AppTypography.supporting.copyWith(
                color: context.chroma.danger,
              ),
            ),
          ],
        ],
      ),
      actions: [
        AppDialogButton(
          label: l10n.cancel,
          variant: AppDialogButtonVariant.ghost,
          onPressed: () => Navigator.pop(context),
        ),
        AppDialogButton(label: l10n.rename, onPressed: _valid ? _submit : null),
      ],
    );
  }
}

/// Confirms deleting a file, or a folder with [fileCount] files in it.
Future<bool> confirmWorkspaceDelete(
  BuildContext context, {
  required WorkspaceEntry entry,
  int? fileCount,
  String? consequence,
}) async {
  final l10n = AppLocalizations.of(context)!;
  final folder = entry.kind == WorkspaceEntryKind.directory;
  final confirmed = await showAppDialog<bool>(
    context: context,
    builder: (dialogContext) => AppDialog(
      icon: AppIcons.deleteOutline,
      iconColor: dialogContext.chroma.danger,
      title: folder
          ? l10n.runtimeHomeDeleteFolderTitle
          : l10n.runtimeHomeDeleteFileTitle,
      body: Text(
        [
          folder
              ? l10n.runtimeHomeDeleteFolderBody(
                  entry.path.name,
                  fileCount ?? 0,
                )
              : l10n.runtimeHomeDeleteFileBody(entry.path.name),
          ?consequence,
        ].join('\n\n'),
        style: AppTypography.supporting.copyWith(
          color: dialogContext.chroma.textSecondary,
          fontSize: 14,
          height: 1.5,
        ),
      ),
      actions: [
        AppDialogButton(
          label: l10n.cancel,
          variant: AppDialogButtonVariant.ghost,
          onPressed: () => Navigator.pop(dialogContext, false),
        ),
        AppDialogButton(
          label: l10n.delete,
          variant: AppDialogButtonVariant.destructive,
          onPressed: () => Navigator.pop(dialogContext, true),
        ),
      ],
    ),
  );
  return confirmed == true;
}

/// Lets the user pick the folder [file] moves into. Returns the folder, or
/// null when cancelled.
Future<WorkspacePath?> showWorkspaceMoveSheet(
  BuildContext context,
  WorkspaceLocation file, {
  required WorkspacePath root,
  required String rootLabel,
}) {
  return showAppSheet<WorkspacePath>(
    context: context,
    isScrollControlled: true,
    builder: (_) => _MoveSheet(file: file, root: root, rootLabel: rootLabel),
  );
}

class _MoveSheet extends ConsumerWidget {
  const _MoveSheet({
    required this.file,
    required this.root,
    required this.rootLabel,
  });

  final WorkspaceLocation file;
  final WorkspacePath root;
  final String rootLabel;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final tree = ref.watch(workspaceTreeProvider(file.at(root)));
    final current = file.path.parent;
    return _SheetFrame(
      title: l10n.runtimeHomeMoveTitle(file.path.name),
      child: tree.view(
        data: (entries) {
          final folders = <WorkspacePath>{root};
          for (final entry in entries) {
            var parent = entry.path.parent;
            while (parent != null && parent.isWithin(root)) {
              folders.add(parent);
              if (parent == root) break;
              parent = parent.parent;
            }
          }
          final sorted = folders.toList()
            ..sort((a, b) => a.relative.compareTo(b.relative));
          return ListView(
            shrinkWrap: true,
            children: [
              for (final folder in sorted)
                Interactive(
                  style: InteractiveStyle.row,
                  enabled: folder != current,
                  onTap: () => Navigator.pop(context, folder),
                  semanticLabel: folder == root ? rootLabel : folder.relative,
                  child: Row(
                    children: [
                      Icon(
                        folder == root
                            ? AppIcons.folderOpenOutlined
                            : AppIcons.folderOutlined,
                        size: 18,
                        color: folder == current
                            ? chroma.textDisabled
                            : chroma.accentInk,
                      ),
                      const SizedBox(width: AppSpacing.m),
                      Expanded(
                        child: Text(
                          folder == root ? rootLabel : folder.relative,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: AppTypography.settingsTitle.copyWith(
                            color: folder == current
                                ? chroma.textDisabled
                                : chroma.textPrimary,
                          ),
                        ),
                      ),
                      if (folder == current)
                        Text(
                          l10n.runtimeHomeCurrentFolder,
                          style: AppTypography.supporting.copyWith(
                            color: chroma.textTertiary,
                          ),
                        ),
                    ],
                  ),
                ),
            ],
          );
        },
        event: LogEvents.agentRuntimeWorkspaceBrowseDegraded,
        style: AsyncErrorStyle.panel,
        onRetry: () => ref.invalidate(workspaceTreeProvider(file.at(root))),
      ),
    );
  }
}

/// Shows [file]'s revisions; [onOpen] previews one and [onRestore] makes it
/// the current version again.
Future<void> showWorkspaceRevisionsSheet(
  BuildContext context,
  WorkspaceLocation file, {
  required WorkspaceEntry entry,
  required void Function(int revision) onOpen,
  required Future<void> Function(int revision) onRestore,
}) {
  return showAppSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (_) => _RevisionsSheet(
      file: file,
      entry: entry,
      onOpen: onOpen,
      onRestore: onRestore,
    ),
  );
}

class _RevisionsSheet extends ConsumerWidget {
  const _RevisionsSheet({
    required this.file,
    required this.entry,
    required this.onOpen,
    required this.onRestore,
  });

  final WorkspaceLocation file;
  final WorkspaceEntry entry;
  final void Function(int revision) onOpen;
  final Future<void> Function(int revision) onRestore;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final now = ref.watch(chatNowProvider);
    final revisions = ref.watch(workspaceRevisionsProvider(file));
    return _SheetFrame(
      title: l10n.runtimeHomeVersionHistory,
      subtitle: entry.path.name,
      child: revisions.view(
        data: (items) {
          final newest = items.reversed.toList();
          return ListView.builder(
            shrinkWrap: true,
            itemCount: newest.length,
            itemBuilder: (context, index) {
              final revision = newest[index];
              final current = revision.revision == entry.revision;
              return Interactive(
                style: InteractiveStyle.row,
                onTap: () => onOpen(revision.revision),
                semanticLabel: l10n.runtimeHomeVersionLabel(revision.revision),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  l10n.runtimeHomeVersionLabel(
                                    revision.revision,
                                  ),
                                  style: AppTypography.settingsTitle.copyWith(
                                    color: chroma.textPrimary,
                                  ),
                                ),
                              ),
                              if (current) ...[
                                const SizedBox(width: AppSpacing.s),
                                CapabilityTag(
                                  label: l10n.runtimeHomeCurrentVersion,
                                  variant: CapabilityTagVariant.accent,
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            [
                              workspaceActorLabel(l10n, revision.actor),
                              workspaceWhenLabel(
                                context,
                                revision.createdAt,
                                now,
                              ),
                              formatWorkspaceBytes(revision.sizeBytes),
                            ].join(' · '),
                            style: AppTypography.supporting.copyWith(
                              fontSize: 11.5,
                              color: chroma.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Semantics(
                      button: true,
                      label: l10n.revisionCompareOpenSemantic(entry.path.name),
                      child: IconButton(
                        tooltip: l10n.revisionCompareTitle,
                        icon: const Icon(AppIcons.history),
                        onPressed: () => RevisionCompareSheet.show(
                          context: context,
                          target: captureWorkspaceRevisionCompareTarget(
                            ref,
                            scope: file.scope,
                            path: file.path,
                            fileUuid: entry.fileUuid,
                          ),
                          initialBaseRevision: index + 1 < newest.length
                              ? newest[index + 1].revision
                              : revision.revision,
                          initialTargetRevision: revision.revision,
                        ),
                      ),
                    ),
                    if (!current)
                      PillChip(
                        icon: AppIcons.restore,
                        label: l10n.restore,
                        onTap: () => onRestore(revision.revision),
                      ),
                  ],
                ),
              );
            },
          );
        },
        event: LogEvents.agentRuntimeWorkspaceBrowseDegraded,
        style: AsyncErrorStyle.panel,
        onRetry: () => ref.invalidate(workspaceRevisionsProvider(file)),
      ),
    );
  }
}

class _SheetFrame extends StatelessWidget {
  const _SheetFrame({required this.title, required this.child, this.subtitle});

  final String title;
  final String? subtitle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.8,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          OpenRailSheetHeader(
            title: title,
            subtitle: subtitle,
            closeLabel: l10n.close,
            onClose: () => Navigator.pop(context),
          ),
          Flexible(child: child),
          const SizedBox(height: AppSpacing.m),
        ],
      ),
    );
  }
}
