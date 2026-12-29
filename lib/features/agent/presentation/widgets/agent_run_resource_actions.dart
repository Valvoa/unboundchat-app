// SPDX-License-Identifier: MIT
part of 'agent_run_timeline.dart';

class _ResourceActions extends ConsumerWidget {
  const _ResourceActions({
    required this.detailMode,
    required this.run,
    required this.sources,
    required this.files,
    required this.artifacts,
    required this.projectFileRevisions,
    required this.workspaceFilesReadOnly,
    required this.live,
    this.onOpenSource,
    this.onOpenWorkspaceFile,
  });

  final AgentRun run;
  final bool detailMode;
  final bool live;
  final List<AgentRunSource> sources;
  final List<AgentWorkspaceFile> files;
  final List<AgentWorkspaceFile> artifacts;
  final List<AgentRunProjectFileRevision> projectFileRevisions;
  final bool workspaceFilesReadOnly;
  final AgentRunSourceAction? onOpenSource;
  final AgentRunWorkspaceFileAction? onOpenWorkspaceFile;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final nativeRevisions = ref.watch(
      agentRunWorkspaceRevisionsProvider((
        run.id,
        run.syncId ?? run.id.toString(),
        0,
      )),
    );
    final canAddFiles = !workspaceFilesReadOnly && live;
    if (sources.isEmpty &&
        files.isEmpty &&
        !canAddFiles &&
        artifacts.isEmpty &&
        projectFileRevisions.isEmpty &&
        !nativeRevisions.isLoading &&
        !nativeRevisions.hasError &&
        (nativeRevisions.value?.total ?? 0) == 0) {
      return const SizedBox.shrink();
    }
    final buttons = <Widget>[
      if (nativeRevisions.isLoading ||
          nativeRevisions.hasError ||
          (nativeRevisions.value?.total ?? 0) != 0)
        WorkspaceRunRevisionsButton(
          runId: run.id,
          runSyncId: run.syncId ?? run.id.toString(),
        ),
      if (sources.isNotEmpty)
        _ResourceButton(
          detailMode: detailMode,
          keyValue: ScenarioKeys.agentRunSourcesButton,
          icon: AppIcons.language,
          label: l10n.agentRunSourcesCount(sources.length),
          onPressed: () => AgentRunResourceSheet.showSources(
            context: context,
            sources: sources,
            onOpenSource: onOpenSource,
          ),
        ),
      // Zero-count resources stay hidden. The one exception is a live run
      // with a writable workspace: the Files entry is then the only way to
      // hand the agent more files, so it reads as "Add files" instead of
      // a count of zero.
      if (files.isNotEmpty || canAddFiles)
        _ResourceButton(
          detailMode: detailMode,
          keyValue: ScenarioKeys.agentRunFilesButton,
          icon: files.isEmpty
              ? AppIcons.fileUploadOutlined
              : AppIcons.descriptionOutlined,
          label: files.isEmpty
              ? l10n.agentWorkspaceFilesAdd
              : l10n.agentRunFilesCount(files.length),
          onPressed: () => AgentWorkspaceFilesSheet.show(
            context: context,
            run: run,
            onOpenFile: onOpenWorkspaceFile,
            readOnly: workspaceFilesReadOnly,
          ),
        ),
      if (artifacts.isNotEmpty)
        _ResourceButton(
          detailMode: detailMode,
          keyValue: ScenarioKeys.agentRunArtifactsButton,
          icon: AppIcons.saveOutlined,
          label: l10n.agentRunArtifactsCount(artifacts.length),
          onPressed: () =>
              AgentArtifactBrowserSheet.show(context: context, run: run),
        ),
      if (projectFileRevisions.isNotEmpty)
        _ResourceButton(
          detailMode: detailMode,
          keyValue: '${ScenarioKeys.agentRunFilesButton}.project',
          icon: AppIcons.folderOpenOutlined,
          label: l10n.agentRunProjectFilesCount(projectFileRevisions.length),
          onPressed: () => AgentRunResourceSheet.showProjectFileRevisions(
            context: context,
            revisions: projectFileRevisions,
          ),
        ),
    ];
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.s),
      child: detailMode
          ? Container(
              decoration: BoxDecoration(
                color: context.chroma.surfaceRaised,
                borderRadius: AppRadius.rM,
                border: Border.all(color: context.chroma.borderSubtle),
              ),
              child: Column(
                children: [
                  for (var i = 0; i < buttons.length; i++) ...[
                    if (i > 0)
                      Divider(height: 1, color: context.chroma.borderSubtle),
                    buttons[i],
                  ],
                ],
              ),
            )
          : Wrap(
              spacing: AppSpacing.s,
              runSpacing: AppSpacing.xs,
              children: buttons,
            ),
    );
  }
}

class _ResourceButton extends StatelessWidget {
  const _ResourceButton({
    required this.detailMode,
    required this.keyValue,
    required this.icon,
    required this.label,
    required this.onPressed,
  });

  final String keyValue;
  final bool detailMode;
  final IconData icon;
  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    if (detailMode) {
      return Semantics(
        button: true,
        label: label,
        child: InkWell(
          key: ValueKey(keyValue),
          onTap: onPressed,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 44),
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Row(
                children: [
                  SizedBox.square(
                    dimension: 36,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: context.chroma.surface,
                        borderRadius: AppRadius.rS,
                      ),
                      child: Icon(
                        icon,
                        size: 18,
                        color: context.chroma.accentInk,
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.s),
                  Expanded(
                    child: Text(
                      label,
                      style: AppTypography.controlLabel.copyWith(
                        color: context.chroma.textPrimary,
                      ),
                    ),
                  ),
                  Icon(
                    AppIcons.chevronRight,
                    size: 18,
                    color: context.chroma.textTertiary,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }
    return Semantics(
      button: true,
      label: label,
      child: OutlinedButton.icon(
        key: ValueKey(keyValue),
        onPressed: onPressed,
        icon: Icon(icon, size: 14),
        label: Text(label, overflow: TextOverflow.ellipsis),
        style: OutlinedButton.styleFrom(
          foregroundColor: context.chroma.accentInk,
          side: BorderSide(color: context.chroma.accentBorder),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          minimumSize: const Size(0, 44),
          visualDensity: VisualDensity.standard,
        ),
      ),
    );
  }
}
