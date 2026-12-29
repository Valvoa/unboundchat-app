// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/open_rail/kit/empty_state.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../agent/data/providers/agent_artifacts_provider.dart';
import '../../../chat/presentation/providers/chat_providers.dart';
import '../../../settings/presentation/widgets/settings_card.dart';
import '../../domain/workspace_file_store.dart';
import '../../domain/workspace_path.dart';
import '../providers/workspace_browser_providers.dart';
import '../screens/workspace_file_viewer_screen.dart';
import '../workspace_labels.dart';
import 'workspace_entry_row.dart';
import 'workspace_file_dialogs.dart';

/// A folder browser over one workspace mount (a project's files, or Home):
/// breadcrumbs, upload, and per-file preview, rename, move, version history,
/// save/share and delete. The listing is live, so files the agent writes
/// appear while the browser is open.
class WorkspaceBrowserView extends ConsumerStatefulWidget {
  /// Creates a browser rooted at [root].
  const WorkspaceBrowserView({
    super.key,
    required this.root,
    required this.rootLabel,
    this.header,
    this.deleteConsequence,
    this.emptyTitle,
    this.emptyBody,
    this.active = true,
  });

  /// The mount root the user cannot leave.
  final WorkspaceLocation root;

  /// First breadcrumb ("Files", "Home").
  final String rootLabel;

  /// Shown above the listing at the root only.
  final Widget? header;

  /// Extra sentence in the delete confirmation, e.g. what the agent loses.
  final String? deleteConsequence;

  /// Empty-root title; defaults to a generic "No files yet".
  final String? emptyTitle;

  /// Empty-root explanation.
  final String? emptyBody;

  /// Only the visible browser may handle route Back while tabs stay mounted.
  final bool active;

  /// Key of the upload action.
  static const uploadKey = ValueKey('runtimeHome.upload');

  @override
  ConsumerState<WorkspaceBrowserView> createState() =>
      _WorkspaceBrowserViewState();
}

class _WorkspaceBrowserViewState extends ConsumerState<WorkspaceBrowserView> {
  late WorkspacePath _dir = widget.root.path;

  WorkspaceLocation get _folder => widget.root.at(_dir);

  bool get _atRoot => _dir == widget.root.path;

  void _open(WorkspacePath dir) => setState(() => _dir = dir);

  Future<T?> _guard<T>(String action, Future<T> Function() run) {
    return runGuardedAction<T>(
      context,
      event: LogEvents.agentRuntimeWorkspaceFileActionFailed,
      within: InteractionBudgets.longOperation,
      fields: {'action': LogValue.token(action)},
      failureMessage: (l10n) => l10n.runtimeHomeActionFailed,
      action: run,
    );
  }

  Future<void> _upload() async {
    final l10n = AppLocalizations.of(context)!;
    final result = await _guard(
      'upload',
      () => ref.read(workspaceFileActionsProvider).upload(_folder),
    );
    if (result == null || !mounted) return;
    if (result.added > 0) {
      AppFeedback.success(context, l10n.runtimeHomeUploaded(result.added));
    }
    if (result.rejected > 0) {
      AppFeedback.warning(
        context,
        l10n.runtimeHomeUploadRejected(result.rejected),
      );
    }
  }

  Future<void> _onAction(
    WorkspaceEntry entry,
    WorkspaceEntryAction action,
    List<WorkspaceEntry> siblings,
    List<WorkspaceEntry> tree,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final location = widget.root.at(entry.path);
    final actions = ref.read(workspaceFileActionsProvider);
    switch (action) {
      case WorkspaceEntryAction.preview:
        await openWorkspaceFile(context, location, mimeType: entry.mimeType);
      case WorkspaceEntryAction.rename:
        final name = await showWorkspaceRenameDialog(context, entry.path);
        if (name == null || !mounted) return;
        if (siblings.any((sibling) => sibling.path.name == name)) {
          AppFeedback.error(context, l10n.runtimeHomeNameTaken);
          return;
        }
        await _guard('rename', () => actions.rename(location, name));
      case WorkspaceEntryAction.move:
        final target = await showWorkspaceMoveSheet(
          context,
          location,
          root: widget.root.path,
          rootLabel: widget.rootLabel,
        );
        if (target == null || !mounted) return;
        final destination = target.child(entry.path.name);
        if (tree.any((file) => file.path == destination)) {
          AppFeedback.error(context, l10n.runtimeHomeNameTaken);
          return;
        }
        final moved = await _guard(
          'move',
          () => actions.move(location, target),
        );
        if (moved != null && mounted) {
          AppFeedback.success(
            context,
            l10n.runtimeHomeMoved(
              target == widget.root.path ? widget.rootLabel : target.name,
            ),
          );
        }
      case WorkspaceEntryAction.history:
        await showWorkspaceRevisionsSheet(
          context,
          location,
          entry: entry,
          onOpen: (revision) => openWorkspaceFile(
            context,
            location,
            mimeType: entry.mimeType,
            revision: revision,
          ),
          onRestore: (revision) async {
            final restored = await _guard(
              'restore',
              () => actions.restore(
                location,
                revision: revision,
                currentRevision: entry.revision,
                mimeType: entry.mimeType,
              ),
            );
            if (restored == null || !mounted) return;
            Navigator.of(context).pop();
            AppFeedback.success(context, l10n.runtimeHomeRestored(revision));
          },
        );
      case WorkspaceEntryAction.export:
        final result = await _guard(
          'export',
          () => actions.export(
            location,
            mimeType: entry.mimeType,
            dialogTitle: l10n.runtimeHomeExport,
          ),
        );
        if (result?.status == AgentArtifactTransferStatus.failed && mounted) {
          AppFeedback.error(context, l10n.runtimeHomeExportFailed);
        }
      case WorkspaceEntryAction.delete:
        final folder = entry.kind == WorkspaceEntryKind.directory;
        final count = folder
            ? await _guard('delete', () => actions.countDescendants(location))
            : null;
        if (folder && count == null || !mounted) return;
        final confirmed = await confirmWorkspaceDelete(
          context,
          entry: entry,
          fileCount: count,
          consequence: widget.deleteConsequence,
        );
        if (!confirmed || !mounted) return;
        await _guard(
          'delete',
          () => actions.delete(
            location,
            folder: folder,
            expectedCount: count,
            expectation: folder
                ? const WorkspaceFileExpectation.any()
                : WorkspaceFileExpectation.revision(
                    entry.revision,
                    fileUuid: entry.fileUuid,
                  ),
          ),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final listing = ref.watch(workspaceFolderProvider(_folder));
    final treeListing = ref.watch(workspaceTreeProvider(widget.root)).value;
    final tree = treeListing ?? const <WorkspaceEntry>[];
    final hidden = treeListing?.firstHidden;
    final now = ref.watch(chatNowProvider);
    return PopScope(
      canPop: !widget.active || _atRoot,
      onPopInvokedWithResult: (didPop, _) {
        if (widget.active && !didPop && !_atRoot) _open(_dir.parent!);
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            // The crumbs carry their own 8 px inset, so the first one lines
            // up with the cards below.
            padding: const EdgeInsetsDirectional.fromSTEB(
              AppSpacing.s,
              AppSpacing.s,
              AppSpacing.l,
              AppSpacing.s,
            ),
            child: Row(
              children: [
                Expanded(
                  child: _Breadcrumbs(
                    root: widget.root.path,
                    rootLabel: widget.rootLabel,
                    current: _dir,
                    onOpen: _open,
                  ),
                ),
                const SizedBox(width: AppSpacing.s),
                PillChip(
                  key: WorkspaceBrowserView.uploadKey,
                  icon: AppIcons.fileUploadOutlined,
                  label: l10n.runtimeHomeUpload,
                  onTap: _upload,
                ),
              ],
            ),
          ),
          Expanded(
            child: listing.view(
              data: (folder) {
                final entries = folder.entries;
                if (entries.isEmpty) {
                  return ListView(
                    children: [
                      if (_atRoot && widget.header != null) widget.header!,
                      _EmptyFolder(
                        title: _atRoot
                            ? widget.emptyTitle ?? l10n.runtimeHomeEmptyTitle
                            : l10n.runtimeHomeEmptyFolder,
                        body: _atRoot ? widget.emptyBody : null,
                      ),
                    ],
                  );
                }
                return ListView(
                  padding: EdgeInsets.only(
                    bottom:
                        AppSpacing.xl + MediaQuery.paddingOf(context).bottom,
                  ),
                  children: [
                    if (_atRoot && widget.header != null) widget.header!,
                    SettingsCard(
                      children: [
                        for (var i = 0; i < entries.length; i++) ...[
                          WorkspaceEntryRow(
                            key: ValueKey(
                              'runtimeHome.entry.${entries[i].path.display}',
                            ),
                            entry: entries[i],
                            now: now,
                            hint: workspacePathHint(l10n, entries[i].path),
                            childCount:
                                entries[i].kind == WorkspaceEntryKind.directory
                                ? tree
                                      .where(
                                        (file) =>
                                            file.path.isWithin(entries[i].path),
                                      )
                                      .length
                                : null,
                            onOpen: () =>
                                entries[i].kind == WorkspaceEntryKind.directory
                                ? _open(entries[i].path)
                                : openWorkspaceFile(
                                    context,
                                    widget.root.at(entries[i].path),
                                    mimeType: entries[i].mimeType,
                                  ),
                            onAction: (action) =>
                                _onAction(entries[i], action, entries, tree),
                          ),
                          if (hidden != null &&
                              entries[i].kind == WorkspaceEntryKind.directory &&
                              hidden.isWithin(entries[i].path))
                            Padding(
                              padding: const EdgeInsets.all(AppSpacing.l),
                              child: Text(
                                l10n.workspaceItemsHidden,
                                style: AppTypography.supporting.copyWith(
                                  color: chroma.textSecondary,
                                ),
                              ),
                            ),
                        ],
                        if (hidden != null && hidden.parent == _dir && _atRoot)
                          Padding(
                            padding: const EdgeInsets.all(AppSpacing.l),
                            child: Text(
                              l10n.workspaceItemsHidden,
                              style: AppTypography.supporting.copyWith(
                                color: chroma.textSecondary,
                              ),
                            ),
                          ),
                        if (folder.hasMore)
                          _FolderPageRow(
                            shown: entries.length,
                            enabled: !folder.loadingMore,
                            onMore: () => _guard(
                              'folder_page',
                              () => ref
                                  .read(
                                    workspaceFolderProvider(_folder).notifier,
                                  )
                                  .showMore(),
                            ),
                          ),
                      ],
                    ),
                  ],
                );
              },
              loading: () => Center(
                child: CircularProgressIndicator(color: chroma.accent),
              ),
              event: LogEvents.agentRuntimeWorkspaceBrowseDegraded,
              style: AsyncErrorStyle.panel,
              onRetry: () => ref.invalidate(workspaceFolderProvider(_folder)),
            ),
          ),
        ],
      ),
    );
  }
}

class _Breadcrumbs extends StatelessWidget {
  const _Breadcrumbs({
    required this.root,
    required this.rootLabel,
    required this.current,
    required this.onOpen,
  });

  final WorkspacePath root;
  final String rootLabel;
  final WorkspacePath current;
  final ValueChanged<WorkspacePath> onOpen;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final trail = <WorkspacePath>[];
    WorkspacePath? cursor = current;
    while (cursor != null && cursor.isWithin(root)) {
      trail.insert(0, cursor);
      if (cursor == root) break;
      cursor = cursor.parent;
    }
    // Reversed so a deep path keeps its current folder in view; the minimum
    // width keeps a short path at the start edge.
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        reverse: true,
        child: ConstrainedBox(
          constraints: BoxConstraints(minWidth: constraints.maxWidth),
          child: Row(
            children: [
              for (var i = 0; i < trail.length; i++) ...[
                if (i > 0)
                  Icon(
                    AppIcons.chevronRight,
                    size: 14,
                    color: chroma.textDisabled,
                  ),
                if (i < trail.length - 1)
                  Interactive(
                    style: InteractiveStyle.action,
                    onTap: () => onOpen(trail[i]),
                    semanticLabel: i == 0 ? rootLabel : trail[i].name,
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.s,
                      vertical: AppSpacing.m,
                    ),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minHeight: AppLayout.hitTarget - 2 * AppSpacing.m,
                      ),
                      child: Center(
                        widthFactor: 1,
                        child: Text(
                          i == 0 ? rootLabel : trail[i].name,
                          style: AppTypography.settingsTitle.copyWith(
                            color: chroma.accentInk,
                          ),
                        ),
                      ),
                    ),
                  )
                else
                  // The folder you are in: a heading, not a link.
                  Semantics(
                    header: true,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.s,
                        vertical: AppSpacing.m,
                      ),
                      child: Text(
                        i == 0 ? rootLabel : trail[i].name,
                        style: AppTypography.settingsTitle.copyWith(
                          fontWeight: FontWeight.w600,
                          color: chroma.textPrimary,
                        ),
                      ),
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyFolder extends StatelessWidget {
  const _EmptyFolder({required this.title, this.body});

  final String title;
  final String? body;

  @override
  Widget build(BuildContext context) =>
      OpenRailEmptyState(title: title, message: body, logo: 48);
}

/// One keyboard/semantics stop announces both progress and the action.
class _FolderPageRow extends StatelessWidget {
  const _FolderPageRow({
    required this.shown,
    required this.enabled,
    required this.onMore,
  });
  final int shown;
  final bool enabled;
  final Future<void> Function() onMore;
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final summary = l10n.workspaceShowingFirst(shown);
    return Interactive(
      style: InteractiveStyle.settingsRow,
      enabled: enabled,
      semanticLabel: '$summary, ${l10n.workspaceShowMore}',
      onTap: onMore,
      child: ExcludeSemantics(
        child: Row(
          children: [
            Expanded(
              child: Text(
                summary,
                style: AppTypography.supporting.copyWith(
                  color: context.chroma.textSecondary,
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.s),
            ExcludeFocus(
              child: TextButton(
                style: TextButton.styleFrom(
                  minimumSize: const Size(
                    AppLayout.hitTarget,
                    AppLayout.hitTarget,
                  ),
                ),
                onPressed: enabled ? onMore : null,
                child: Text(l10n.workspaceShowMore),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
