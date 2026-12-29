// SPDX-License-Identifier: MIT
import '../../../data/providers/agent_engagement_provider.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/scenario_keys.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../shared/utils/guarded_action.dart';
import '../../../data/providers/agent_browser_live_state_provider.dart';
import '../../../data/providers/agent_run_state_provider.dart';
import '../../../domain/agent_browser_live_state.dart';
import '../../../domain/agent_browser_recovery.dart';
import '../agent_workbench_surface.dart';
import 'agent_browser_live_panel.dart';

/// A compact live thumbnail of the agent's browser inside the run card.
///
/// It appears only while the run has an open browser session, shows the
/// latest frame, the site and a "Live" status, and opens the live panel on
/// tap. While the user holds control it offers Give back directly.
class AgentBrowserLiveTile extends ConsumerStatefulWidget {
  const AgentBrowserLiveTile({super.key, required this.state});

  /// The run the browser belongs to.
  final AgentRunTimelineState state;

  @override
  ConsumerState<AgentBrowserLiveTile> createState() =>
      _AgentBrowserLiveTileState();
}

class _AgentBrowserLiveTileState extends ConsumerState<AgentBrowserLiveTile> {
  AgentBrowserRecovery? _resumedRecovery;

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final run = state.run;
    if (run == null) return const SizedBox.shrink();
    // A transient preview error keeps the last state on screen.
    final live = ref.watch(agentBrowserLiveStateProvider(run.id)).value;
    if (live == null) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final host = live.url?.host;
    final siteLabel = host == null || host.isEmpty
        ? l10n.agentBrowserTitle
        : host.startsWith('www.')
        ? host.substring(4)
        : host;
    final title = live.title?.trim();
    final active =
        !live.inTakeover &&
        state.canCancel &&
        (live.loading || state.status == AgentRunFeatureStatus.running);
    final resumeHeld = agentBrowserRecoveryResumeHeld(
      _resumedRecovery,
      activeAgentBrowserRecovery(state, live.sessionId),
    );

    void open() {
      ref.read(agentEngagementProvider)('browser_takeover_opened');
      unawaited(
        showAgentBrowserLivePanel(
          context: context,
          runSyncId: state.syncId,
          runId: run.id,
        ).catchError((Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            LogEvents.agentBrowserLiveControlFailed,
            error: error,
            stackTrace: stackTrace,
          );
        }),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, AppSpacing.s, 12, 0),
      child: AgentWorkbenchSurface(
        borderRadius: AppRadius.rM,
        child: Row(
          children: [
            Expanded(
              child: Semantics(
                key: const ValueKey(ScenarioKeys.agentBrowserLiveTile),
                container: true,
                button: true,
                onTap: open,
                label: l10n.agentBrowserLiveTileSemantic(siteLabel),
                excludeSemantics: true,
                child: InkWell(
                  onTap: open,
                  child: Padding(
                    padding: const EdgeInsets.all(AppSpacing.s),
                    child: Row(
                      children: [
                        _Thumbnail(live: live),
                        const SizedBox(width: AppSpacing.m),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              AgentBrowserLiveStatusPill(
                                inControl: live.inTakeover,
                                active: active,
                              ),
                              const SizedBox(height: AppSpacing.xs + 2),
                              Text(
                                siteLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppTypography.controlValue.copyWith(
                                  color: chroma.textPrimary,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              if (title != null && title.isNotEmpty)
                                Text(
                                  title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppTypography.supporting.copyWith(
                                    color: chroma.textTertiary,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        if (!live.inTakeover)
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: AppSpacing.s,
                            ),
                            child: Icon(
                              AppIcons.openInFull,
                              size: 16,
                              color: chroma.textTertiary,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (live.inTakeover)
              Padding(
                padding: const EdgeInsets.only(right: AppSpacing.s),
                child: TextButton.icon(
                  key: const ValueKey(
                    ScenarioKeys.agentBrowserLiveTileGiveBackButton,
                  ),
                  onPressed: resumeHeld
                      ? null
                      : () => unawaited(_giveBack(live)),
                  icon: const Icon(AppIcons.playArrow, size: 14),
                  label: Text(l10n.agentBrowserLiveGiveBack),
                  style: TextButton.styleFrom(
                    foregroundColor: chroma.accentInk,
                    minimumSize: const Size(0, 44),
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.m,
                    ),
                    textStyle: AppTypography.compactLabel.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _giveBack(AgentBrowserLiveState live) async {
    final resumed = await runGuardedAction<AgentBrowserRecovery?>(
      context,
      event: LogEvents.agentBrowserLiveControlFailed,
      action: () => handBackAgentBrowser(
        ref,
        state: widget.state,
        sessionId: live.sessionId,
      ),
      failureMessage: (l10n) => l10n.agentBrowserLiveActionFailed,
    );
    if (resumed != null && mounted) {
      setState(() => _resumedRecovery = resumed);
    }
  }
}

class _Thumbnail extends StatelessWidget {
  const _Thumbnail({required this.live});

  final AgentBrowserLiveState live;

  static const _width = 112.0;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final thumbnail = live.thumbnail;
    return Container(
      width: _width,
      height: _width * 10 / 16,
      decoration: BoxDecoration(
        color: chroma.surfaceRaised,
        borderRadius: AppRadius.rS,
        border: Border.all(
          color: live.inTakeover ? chroma.accent : chroma.borderSubtle,
          width: live.inTakeover ? 1.5 : 1,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: thumbnail == null || thumbnail.isEmpty
          ? Icon(AppIcons.language, size: 18, color: chroma.textDisabled)
          : Image.memory(
              thumbnail,
              fit: BoxFit.cover,
              alignment: Alignment.topCenter,
              gaplessPlayback: true,
              filterQuality: FilterQuality.medium,
              excludeFromSemantics: true,
            ),
    );
  }
}
