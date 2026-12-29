// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/scenario_keys.dart';
import '../../../settings/presentation/screens/desktop_settings_shell.dart';
import '../../../settings/presentation/screens/google_connector_settings_screen.dart';
import '../../../settings/presentation/widgets/sections/api_keys_section.dart';
import '../../../settings/presentation/widgets/sections/model_routing_section.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../../domain/agent_failure_taxonomy.dart';
import '../../domain/agent_run_post_mortem.dart';
import '../agent_l10n_helpers.dart';
import 'agent_failure_report_action.dart';
import 'agent_run_status_visuals.dart';
import 'agent_workbench_surface.dart';

class AgentRunPostMortemCard extends StatefulWidget {
  const AgentRunPostMortemCard({
    super.key,
    required this.postMortem,
    this.details,
    this.compact = false,
    this.onRetryRequested,
    this.onContinueMoreSteps,
  });

  final AgentRunPostMortem postMortem;
  final String? details;
  final bool compact;
  final VoidCallback? onRetryRequested;
  final VoidCallback? onContinueMoreSteps;

  @override
  State<AgentRunPostMortemCard> createState() => _AgentRunPostMortemCardState();
}

class _AgentRunPostMortemCardState extends State<AgentRunPostMortemCard> {
  bool _detailsExpanded = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final postMortem = widget.postMortem;
    final narrative = _narrative(l10n, postMortem);
    final progress = l10n.agentPostMortemProgress(
      postMortem.stepsCompleted,
      formatAgentRunDuration(postMortem.elapsed),
      postMortem.artifactsWritten,
    );
    final recoveryHint = agentFailureRecoveryHint(l10n, postMortem.category);
    final safeDetails = safeAgentPostMortemDetail(widget.details);
    final warning =
        postMortem.category == AgentFailureCategory.blockedLogin ||
        postMortem.category == AgentFailureCategory.scopeMissing ||
        postMortem.category == AgentFailureCategory.permissionDenied ||
        postMortem.recommendedActions.contains(
          AgentPostMortemAction.continueMoreSteps,
        );
    final accent = warning ? context.chroma.warning : context.chroma.danger;
    final actions = [
      for (final action in postMortem.recommendedActions) ...[
        ?_action(context, l10n, action, postMortem.recommendedActions),
        if (action == AgentPostMortemAction.retry &&
            widget.onRetryRequested != null &&
            postMortem.statusReason != 'interrupted' &&
            postMortem.category != AgentFailureCategory.interrupted &&
            !postMortem.recommendedActions.contains(
              AgentPostMortemAction.continueMoreSteps,
            ))
          const AgentFailureReportAction(),
      ],
    ];

    return Semantics(
      key: const ValueKey(ScenarioKeys.agentRunPostMortemCard),
      container: true,
      label: '$narrative $progress',
      child: AgentWorkbenchSurface(
        tone: warning
            ? AgentWorkbenchTone.attention
            : AgentWorkbenchTone.danger,
        padding: EdgeInsets.all(widget.compact ? AppSpacing.s : AppSpacing.m),
        borderRadius: AppRadius.rM,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(_icon(postMortem), size: 17, color: accent),
                const SizedBox(width: AppSpacing.s),
                Expanded(
                  child: Text(
                    narrative,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 13,
                      height: 1.4,
                      fontWeight: FontWeight.w600,
                      color: context.chroma.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              progress,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                height: 1.4,
                color: context.chroma.textTertiary,
              ),
            ),
            if (recoveryHint != null) ...[
              const SizedBox(height: AppSpacing.xs),
              Text(
                recoveryHint,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 12,
                  height: 1.4,
                  color: context.chroma.textSecondary,
                ),
              ),
            ],
            if (actions.isNotEmpty) ...[
              const SizedBox(height: AppSpacing.s),
              Wrap(
                spacing: AppSpacing.xs,
                runSpacing: AppSpacing.xs,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: actions,
              ),
            ],
            if (safeDetails != null) ...[
              const SizedBox(height: AppSpacing.xs),
              Semantics(
                key: const ValueKey(ScenarioKeys.agentRunPostMortemDetails),
                button: true,
                expanded: _detailsExpanded,
                child: InkWell(
                  borderRadius: AppRadius.rS,
                  onTap: () =>
                      setState(() => _detailsExpanded = !_detailsExpanded),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 44),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _detailsExpanded
                              ? AppIcons.expandLess
                              : AppIcons.expandMore,
                          size: 15,
                          color: context.chroma.textTertiary,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          l10n.agentChatRunOpenSemantic,
                          style: AppTypography.compactLabel.copyWith(
                            color: context.chroma.textTertiary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              if (_detailsExpanded)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(top: 2),
                  padding: const EdgeInsets.all(AppSpacing.s),
                  decoration: BoxDecoration(
                    color: context.chroma.surfaceRaised,
                    borderRadius: AppRadius.rS,
                  ),
                  child: SelectableText(
                    safeDetails,
                    style: AppTypography.mono.copyWith(
                      height: 1.4,
                      color: context.chroma.textTertiary,
                    ),
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }

  /// Builds a real control for [action], or null when this host cannot
  /// honour it. Every rendered action performs something; nothing is shown
  /// as a decorative pill.
  Widget? _action(
    BuildContext context,
    AppLocalizations l10n,
    AgentPostMortemAction action,
    List<AgentPostMortemAction> all,
  ) {
    final key = ValueKey(
      '${ScenarioKeys.agentRunPostMortemActionPrefix}.${action.name}',
    );
    switch (action) {
      case AgentPostMortemAction.retry:
        return _button(
          key: key,
          icon: AppIcons.refresh,
          label: l10n.retry,
          onPressed: widget.onRetryRequested,
        );
      case AgentPostMortemAction.continueMoreSteps:
        return _button(
          key: key,
          icon: AppIcons.add,
          label: l10n.agentRunContinueMoreSteps,
          onPressed: widget.onContinueMoreSteps,
        );
      case AgentPostMortemAction.connectAccount:
        return _button(
          key: key,
          icon: AppIcons.link,
          label: l10n.agentConnectorAuthRecoveryConnectCta,
          onPressed: () => _openConnectorSettings(context),
        );
      case AgentPostMortemAction.checkConnection:
        // The app has no network diagnostic to open for an unreachable web
        // host, so this recommendation has no honest destination. Retry
        // (always paired with it) is the actionable path.
        return null;
      case AgentPostMortemAction.openModelSettings:
        return _button(
          key: key,
          icon: AppIcons.settings,
          label: l10n.modelSettings,
          onPressed: () => _openModelSettings(context),
        );
      case AgentPostMortemAction.steerNextTime:
        // A finished run cannot be steered; guidance travels with a retry.
        // When Retry is already offered its dialog asks for that guidance,
        // so a second entry point would only duplicate it.
        if (all.contains(AgentPostMortemAction.retry)) return null;
        return _button(
          key: key,
          icon: AppIcons.tune,
          label: l10n.agentRunSteerAction,
          onPressed: widget.onRetryRequested,
        );
    }
  }

  Widget? _button({
    required Key key,
    required IconData icon,
    required String label,
    required VoidCallback? onPressed,
  }) {
    if (onPressed == null) return null;
    return OutlinedButton.icon(
      key: key,
      onPressed: onPressed,
      icon: Icon(icon, size: 14),
      label: Text(label),
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        minimumSize: const Size(0, 44),
        visualDensity: VisualDensity.standard,
      ),
    );
  }

  /// Provider and model failures are fixed where keys and model routing
  /// live: the AI settings page (API keys plus helper-model routing).
  void _openModelSettings(BuildContext context) {
    if (PlatformUI.isDesktop) {
      Navigator.of(context, rootNavigator: true).push(
        platformPageRoute(
          builder: (_) =>
              const DesktopSettingsShell(initialCategory: SettingsCategory.ai),
        ),
      );
      return;
    }
    Navigator.of(
      context,
    ).push(platformPageRoute(builder: (_) => const _AiSettingsScreen()));
  }

  void _openConnectorSettings(BuildContext context) {
    if (PlatformUI.isDesktop) {
      Navigator.of(context, rootNavigator: true).push(
        platformPageRoute(
          builder: (_) => const DesktopSettingsShell(
            initialCategory: SettingsCategory.connectors,
            initialPaneBuilder: _connectorSettingsPane,
          ),
        ),
      );
      return;
    }
    Navigator.of(context).push(
      platformPageRoute(builder: (_) => const GoogleConnectorSettingsScreen()),
    );
  }
}

Widget _connectorSettingsPane(BuildContext context) =>
    const GoogleConnectorSettingsScreen();

/// Mobile counterpart of the desktop settings shell's AI category page: the
/// same API-key and model-routing sections, in the same order.
class _AiSettingsScreen extends StatelessWidget {
  const _AiSettingsScreen();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsScaffold(
      title: l10n.aiApiKeys,
      child: ListView(
        padding: EdgeInsets.only(
          bottom: AppSpacing.xl + MediaQuery.paddingOf(context).bottom,
        ),
        children: const [ApiKeysSection(), ModelRoutingSection()],
      ),
    );
  }
}

String _narrative(AppLocalizations l10n, AgentRunPostMortem postMortem) {
  final capability = postMortem.failingCapability == null
      ? l10n.agentMode
      : agentCapabilityLabel(l10n, postMortem.failingCapability!);
  if (postMortem.statusReason == 'tool_iteration_limit' ||
      postMortem.toolIterationLimit != null &&
          postMortem.recommendedActions.contains(
            AgentPostMortemAction.continueMoreSteps,
          )) {
    return l10n.agentPostMortemIterationLimit(
      postMortem.toolIterationLimit ?? postMortem.stepsCompleted,
    );
  }
  if (postMortem.statusReason?.contains('provider') == true ||
      postMortem.statusReason?.contains('model') == true) {
    return l10n.agentPostMortemProvider(postMortem.modelUsed ?? l10n.agentMode);
  }
  if (postMortem.statusReason == 'interrupted') {
    return l10n.agentPostMortemInterrupted(capability);
  }
  return switch (postMortem.category) {
    AgentFailureCategory.network => l10n.agentPostMortemNetwork(
      postMortem.failingHost ?? l10n.agentRunSourceHostUnknown,
    ),
    AgentFailureCategory.rateLimited => l10n.agentPostMortemProvider(
      postMortem.modelUsed ?? l10n.agentMode,
    ),
    AgentFailureCategory.blockedLogin || AgentFailureCategory.scopeMissing =>
      l10n.agentPostMortemConnector(capability),
    AgentFailureCategory.permissionDenied ||
    AgentFailureCategory.confirmationRequired ||
    AgentFailureCategory.captchaRequired => l10n.agentPostMortemPermission(
      capability,
    ),
    AgentFailureCategory.missingInput || AgentFailureCategory.ambiguousTarget =>
      l10n.agentPostMortemInput(capability),
    AgentFailureCategory.unsupportedOperation =>
      l10n.agentPostMortemUnsupported(capability),
    AgentFailureCategory.interrupted => l10n.agentPostMortemInterrupted(
      capability,
    ),
    AgentFailureCategory.staleRevision ||
    null => l10n.agentPostMortemTool(capability),
  };
}

IconData _icon(AgentRunPostMortem postMortem) {
  if (postMortem.recommendedActions.contains(
    AgentPostMortemAction.continueMoreSteps,
  )) {
    return AppIcons.hourglass;
  }
  return switch (postMortem.category) {
    AgentFailureCategory.network => AppIcons.wifi,
    AgentFailureCategory.blockedLogin ||
    AgentFailureCategory.scopeMissing => AppIcons.link,
    AgentFailureCategory.permissionDenied => AppIcons.lock,
    _ => AppIcons.errorOutline,
  };
}

String? safeAgentPostMortemDetail(String? value, {int maxChars = 240}) {
  if (value == null) return null;
  final firstLine = value.trim().split(RegExp(r'[\r\n]')).first.trim();
  if (firstLine.isEmpty ||
      firstLine.startsWith('{') ||
      firstLine.startsWith('[') ||
      firstLine.startsWith('#0') ||
      firstLine.startsWith('at ') ||
      RegExp(
        r'(^|[\s"\(])([A-Za-z]:\\|\\\\|/Users/|/home/|/var/|/tmp/)',
      ).hasMatch(firstLine)) {
    return null;
  }
  final collapsed = firstLine
      .replaceAll(RegExp(r'[\x00-\x1F]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (collapsed.isEmpty) return null;
  return collapsed.length <= maxChars
      ? collapsed
      : '${collapsed.substring(0, maxChars - 3)}...';
}
