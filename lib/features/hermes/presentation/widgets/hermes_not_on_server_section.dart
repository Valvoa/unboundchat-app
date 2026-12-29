// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../settings/presentation/widgets/settings_card.dart';

/// One saved Simple agent the relay no longer lists.
typedef HermesNotOnServerAgent = ({String gatewayId, String label});

/// Settings → Agents: Simple agents an applied relay list no longer names.
/// They are listed here instead of being hidden silently; the one action
/// hides an agent on this device only.
class HermesNotOnServerSection extends StatelessWidget {
  const HermesNotOnServerSection({
    super.key,
    required this.agents,
    required this.onRemove,
  });

  final List<HermesNotOnServerAgent> agents;
  final void Function(HermesNotOnServerAgent agent) onRemove;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      key: const ValueKey('hermes-not-on-server'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: l10n.hermesNotOnServer),
        SettingsCard(
          children: [
            for (final agent in agents)
              _NotOnServerRow(agent: agent, onRemove: () => onRemove(agent)),
          ],
        ),
      ],
    );
  }
}

class _NotOnServerRow extends StatelessWidget {
  const _NotOnServerRow({required this.agent, required this.onRemove});

  final HermesNotOnServerAgent agent;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return LayoutBuilder(
      builder: (context, constraints) {
        // Measure, then wrap: the action moves under the status line when the
        // name and the action do not both fit on one line.
        final name = TextPainter(
          text: TextSpan(text: agent.label, style: AppTypography.controlLabel),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout();
        final action = TextPainter(
          text: TextSpan(
            text: l10n.hermesRemoveFromDevice,
            style:
                TextButtonTheme.of(context).style?.textStyle?.resolve({}) ??
                Theme.of(context).textTheme.labelLarge,
          ),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout();
        final actionWidth = math.max(
          AppLayout.hitTarget,
          action.width + AppSpacing.l * 2,
        );
        final trailing =
            name.width <=
            constraints.maxWidth - AppSpacing.l - AppSpacing.s - actionWidth;
        name.dispose();
        action.dispose();
        final remove = TextButton(
          key: ValueKey('hermes-not-on-server-remove-${agent.gatewayId}'),
          onPressed: onRemove,
          style: TextButton.styleFrom(
            padding: trailing ? null : EdgeInsets.zero,
            alignment: AlignmentDirectional.centerStart,
            minimumSize: const Size(AppLayout.hitTarget, AppLayout.hitTarget),
            // Compact parent themes must not shrink the phone's 44 px action.
            visualDensity: PlatformUI.isDesktop ? null : VisualDensity.standard,
          ),
          // Several rows share the action text: the button names its agent.
          child: Text(
            l10n.hermesRemoveFromDevice,
            semanticsLabel: '${l10n.hermesRemoveFromDevice}. ${agent.label}',
          ),
        );
        // One node per row reads the agent and its state; the action is its
        // one child node.
        return MergeSemantics(
          child: Padding(
            key: ValueKey('hermes-not-on-server-${agent.gatewayId}'),
            padding: const EdgeInsetsDirectional.fromSTEB(
              AppSpacing.l,
              AppSpacing.m,
              AppSpacing.s,
              AppSpacing.m,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        agent.label,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.controlLabel.copyWith(
                          color: context.chroma.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          Icon(
                            AppIcons.cloudOff,
                            size: 14,
                            color: context.chroma.textTertiary,
                          ),
                          const SizedBox(width: AppSpacing.xs),
                          Flexible(
                            child: Text(
                              l10n.hermesNotOnServer,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: AppTypography.supporting.copyWith(
                                color: context.chroma.textTertiary,
                              ),
                            ),
                          ),
                        ],
                      ),
                      if (!trailing) remove,
                    ],
                  ),
                ),
                if (trailing) remove,
              ],
            ),
          ),
        );
      },
    );
  }
}
