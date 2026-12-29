// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/scenario_keys.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../revisions/presentation/widgets/revision_compare_sheet.dart';
import '../../data/providers/agent_run_workspace_revisions_provider.dart';

/// Native workspace versions produced by this run, including Home and chat.
class WorkspaceRunRevisionsButton extends ConsumerWidget {
  const WorkspaceRunRevisionsButton({
    super.key,
    required this.runId,
    required this.runSyncId,
  });
  final int runId;
  final String runSyncId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final provider = agentRunWorkspaceRevisionsProvider((runId, runSyncId, 0));
    final l10n = AppLocalizations.of(context)!;
    return ref
        .watch(provider)
        .view(
          data: (page) => page.total == 0
              ? const SizedBox.shrink()
              : Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.s),
                  child: OutlinedButton.icon(
                    key: const ValueKey(
                      '${ScenarioKeys.agentRunFilesButton}.workspace',
                    ),
                    icon: const Icon(AppIcons.history),
                    label: Text(
                      l10n.agentRunWorkspaceRevisionsCount(page.total),
                    ),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(0, 44),
                    ),
                    onPressed: () => showAppSheet<void>(
                      context: context,
                      isScrollControlled: true,
                      useSafeArea: true,
                      builder: (_) => _WorkspaceRunRevisionsSheet(
                        runId: runId,
                        runSyncId: runSyncId,
                        identity: page.identity,
                        generation: page.generation,
                      ),
                    ),
                  ),
                ),
          event: LogEvents.agentRuntimeWorkspaceBrowseDegraded,
          style: AsyncErrorStyle.panel,
          onRetry: () => ref.invalidate(provider),
        );
  }
}

class _WorkspaceRunRevisionsSheet extends ConsumerStatefulWidget {
  const _WorkspaceRunRevisionsSheet({
    required this.runId,
    required this.runSyncId,
    required this.identity,
    required this.generation,
  });
  final int runId;
  final String runSyncId;
  final LocalDataIdentity identity;
  final int generation;
  @override
  ConsumerState<_WorkspaceRunRevisionsSheet> createState() =>
      _WorkspaceRunRevisionsSheetState();
}

class _WorkspaceRunRevisionsSheetState
    extends ConsumerState<_WorkspaceRunRevisionsSheet> {
  int _page = 0;
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final provider = agentRunWorkspaceRevisionsProvider((
      widget.runId,
      widget.runSyncId,
      _page,
    ));
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * .72,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.all(AppSpacing.m),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.agentRunWorkspaceRevisionsSheetTitle,
                      style: AppTypography.settingsTitle,
                    ),
                  ),
                  IconButton(
                    tooltip: l10n.close,
                    icon: const Icon(AppIcons.close),
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
            ),
            Flexible(
              child: ref
                  .watch(provider)
                  .view(
                    data: (page) =>
                        page.identity != widget.identity ||
                            page.generation != widget.generation
                        ? Text(l10n.revisionCompareUnavailableMessage)
                        : Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                l10n.agentRunWorkspaceRevisionsCount(
                                  page.total,
                                ),
                              ),
                              if (page.items.isEmpty)
                                Padding(
                                  padding: const EdgeInsets.all(AppSpacing.m),
                                  child: Text(
                                    l10n.agentRunNoWorkspaceRevisions,
                                  ),
                                ),
                              Flexible(
                                child: ListView.builder(
                                  shrinkWrap: true,
                                  itemCount: page.items.length,
                                  itemBuilder: (context, index) {
                                    final item = page.items[index];
                                    final target = item.target;
                                    return ListTile(
                                      title: Text(
                                        target.path!.display,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      subtitle: Text(
                                        item.deleted
                                            ? l10n.revisionCompareUnavailableTitle
                                            : l10n.runtimeHomeVersionLabel(
                                                item.revision,
                                              ),
                                      ),
                                      trailing: Semantics(
                                        button: true,
                                        label: l10n.revisionCompareOpenSemantic(
                                          target.path!.name,
                                        ),
                                        child: IconButton(
                                          tooltip: l10n.revisionCompareTitle,
                                          icon: Icon(
                                            AppIcons.history,
                                            color: context.chroma.textSecondary,
                                          ),
                                          onPressed: item.deleted
                                              ? null
                                              : () => RevisionCompareSheet.show(
                                                  context: context,
                                                  target: target,
                                                  initialBaseRevision:
                                                      item.revision > 1
                                                      ? item.revision - 1
                                                      : item.revision,
                                                  initialTargetRevision:
                                                      item.revision,
                                                ),
                                        ),
                                      ),
                                    );
                                  },
                                ),
                              ),
                              if (page.total >
                                      AgentRunWorkspaceRevisionPage.pageSize ||
                                  _page > 0)
                                Padding(
                                  padding: const EdgeInsets.all(AppSpacing.s),
                                  child: Row(
                                    mainAxisAlignment:
                                        MainAxisAlignment.spaceBetween,
                                    children: [
                                      TextButton(
                                        onPressed: _page == 0
                                            ? null
                                            : () => setState(() => _page--),
                                        child: Text(l10n.back),
                                      ),
                                      TextButton(
                                        onPressed:
                                            (_page + 1) *
                                                    AgentRunWorkspaceRevisionPage
                                                        .pageSize >=
                                                page.total
                                            ? null
                                            : () => setState(() => _page++),
                                        child: Text(l10n.next),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                    event: LogEvents.agentRuntimeWorkspaceBrowseDegraded,
                    style: AsyncErrorStyle.panel,
                    onRetry: () => ref.invalidate(provider),
                  ),
            ),
          ],
        ),
      ),
    );
  }
}
