// SPDX-License-Identifier: MIT
import '../../../tasks/presentation/widgets/agent_nav_row.dart';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'agent_rename_action.dart';
import '../../../e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../shared/widgets/open_rail/open_corner.dart';
import '../../../chat/presentation/widgets/hermes_status_pulse.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../../settings/presentation/widgets/settings_card.dart';
import '../../../settings/presentation/widgets/settings_row.dart';
import '../../hermes_management_models.dart';
import '../../../e2e/presentation/migration_screen.dart';

class HermesGatewaySection extends StatelessWidget {
  const HermesGatewaySection({
    super.key,
    required this.gateway,
    required this.label,
    required this.freshness,
    this.checking = false,
    required this.enabled,
    required this.busy,
    required this.onRevokeGateway,
    this.onRemoveFromDevice,
    this.offerEncryption = false,
    this.replaced = false,
  });

  final HermesManagementGatewayRow gateway;
  final String label;
  final HermesTopologyFreshness freshness;
  final bool checking;
  final bool enabled;
  final bool busy;
  final VoidCallback? onRevokeGateway;

  /// Offered only for an Offline or Unknown Simple agent; local, so it works
  /// without relay access.
  final VoidCallback? onRemoveFromDevice;

  /// Offers the move to an end-to-end encrypted connector. Never a status.
  final bool offerEncryption;
  final bool replaced;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final gatewayAvailable =
        gateway.availability != HermesManagementGatewayAvailability.unavailable;
    final canControl = enabled && gatewayAvailable && !busy;

    return Column(
      key: ValueKey('hermes-gateway-${gateway.gatewayId}'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: label),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
          child: OpenCornerBox(
            background: context.chroma.surface,
            child: HermesGatewayHead(
              gatewayId: gateway.gatewayId,
              replaced: replaced,
              connected: gateway.connected,
              serverCreatedAt: gateway.serverCreatedAt,
              label: label,
              freshness: freshness,
              checking: checking,
              canRevoke: canControl,
              onRevokeGateway: onRevokeGateway,
              onRemoveFromDevice: onRemoveFromDevice,
            ),
          ),
        ),
        if (!replaced || gateway.recoveryBlocked) ...[
          const SizedBox(height: AppSpacing.s),
          SettingsCard(
            children: [
              if (!replaced) ...agentChatSettingsRows(gateway.gatewayId),
              if (!replaced)
                SettingsRow(
                  key: ValueKey('hermes-simple-mode-${gateway.gatewayId}'),
                  icon: AppIcons.cloud,
                  title: l10n.hermesSimpleModeSheetTitle,
                  subtitle: l10n.hermesModeSimpleBody,
                  subtitleMaxLines: null,
                  semanticLabel:
                      '${l10n.hermesSimpleModeSheetTitle}. '
                      '${l10n.hermesModeSimpleBody}',
                  showChevron: false,
                ),
              if (offerEncryption)
                SettingsRow(
                  key: ValueKey('hermes-e2e-turn-on-${gateway.gatewayId}'),
                  icon: AppIcons.lock,
                  title: l10n.hermesE2eTurnOn,
                  subtitle: l10n.hermesE2eTurnOnBody,
                  subtitleMaxLines: null,
                  semanticLabel:
                      '${l10n.hermesE2eTurnOn}. '
                      '${l10n.hermesE2eTurnOnBody}',
                  onTap: () => Navigator.of(context).push<void>(
                    MaterialPageRoute(
                      builder: (_) => HermesE2eMigrationScreen(
                        legacyGatewayId: gateway.gatewayId,
                        label: label,
                      ),
                    ),
                  ),
                ),
              if (gateway.recoveryBlocked)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.m,
                    AppSpacing.s,
                    AppSpacing.m,
                    AppSpacing.m,
                  ),
                  child: AppCallout(
                    tone: CalloutTone.warning,
                    icon: AppIcons.warningAmberOutlined,
                    title: l10n.hermesRecoveryBlockedTitle,
                    message: l10n.hermesRecoveryBlockedMessage,
                  ),
                ),
            ],
          ),
        ],
      ],
    );
  }
}

/// The existing agent row, shared by encrypted and legacy connections.
class HermesGatewayHead extends ConsumerWidget {
  const HermesGatewayHead({
    super.key,
    required this.gatewayId,
    required this.connected,
    this.serverCreatedAt,
    this.profile = AgentProfile.hermesDefaults,
    this.statusLabel,
    this.errorLabel,
    this.showActions = true,
    this.replaced = false,
    required this.label,
    required this.freshness,
    required this.checking,
    required this.canRevoke,
    this.onRevokeGateway,
    this.onRemoveGateway,
    this.onRemoveFromDevice,
  });

  final String gatewayId;
  final bool? connected;
  final DateTime? serverCreatedAt;
  final AgentProfile profile;
  final String? statusLabel;
  final String? errorLabel;
  final bool showActions;
  final bool replaced;
  final String label;
  final HermesTopologyFreshness freshness;
  final bool checking;
  final bool canRevoke;
  final VoidCallback? onRevokeGateway;
  final VoidCallback? onRemoveGateway;
  final VoidCallback? onRemoveFromDevice;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final awaitingApproval =
        profile.state == AgentProfileState.approvalRequired;
    final effectiveConnected = agentConnectionStatus(profile, connected);
    final metadata = <String>[
      profile.engineName,
      if (errorLabel != null)
        errorLabel!
      else if (awaitingApproval)
        l10n.agentWaitingForApproval
      else if (profile.state == AgentProfileState.unreachable)
        l10n.notConnected
      else
        statusLabel ??
            _connectionLabel(l10n, effectiveConnected, freshness, checking),
      if (serverCreatedAt case final added?)
        l10n.hermesAddedDate(_formatDateTime(context, added)),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final name = TextPainter(
          text: TextSpan(text: label, style: AppTypography.controlLabel),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout();
        final actionLabel = TextPainter(
          text: TextSpan(
            text: l10n.hermesMigrationRemove,
            style:
                TextButtonTheme.of(context).style?.textStyle?.resolve({}) ??
                Theme.of(context).textTheme.labelLarge,
          ),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout();
        final actionWidth = math.max(
          AppLayout.hitTarget,
          actionLabel.width + AppSpacing.l,
        );
        final reservedWidth =
            AppSpacing.l +
            AppSpacing.s +
            40 +
            AppSpacing.m +
            AppLayout.hitTarget +
            actionWidth;
        final trailingRemoval =
            replaced &&
            PlatformUI.isDesktop &&
            name.width <= constraints.maxWidth - reservedWidth;
        name.dispose();
        actionLabel.dispose();
        final remove = TextButton(
          key: ValueKey('hermes-migration-remove-$gatewayId'),
          onPressed: canRevoke ? onRevokeGateway : null,
          style: TextButton.styleFrom(
            padding: trailingRemoval ? null : EdgeInsets.zero,
            alignment: AlignmentDirectional.centerStart,
            minimumSize: const Size(AppLayout.hitTarget, AppLayout.hitTarget),
            // Compact parent themes must not shrink the phone's 44 px action.
            visualDensity: PlatformUI.isDesktop ? null : VisualDensity.standard,
          ),
          child: Text(l10n.hermesMigrationRemove),
        );
        return Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.l,
            AppSpacing.m,
            AppSpacing.s,
            AppSpacing.m,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: context.chroma.pSelf.withValues(alpha: .18),
                  borderRadius: BorderRadius.circular(AppRadius.button),
                ),
                alignment: Alignment.center,
                child: Text(
                  profile.engineName[0],
                  style: AppTypography.keyMono.copyWith(
                    color: context.chroma.pSelf,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.m),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.controlLabel.copyWith(
                        color: context.chroma.textPrimary,
                      ),
                    ),
                    if (replaced) ...[
                      const SizedBox(height: 2),
                      Text(
                        l10n.hermesMigrationReplaced,
                        style: AppTypography.supporting.copyWith(
                          color: context.chroma.warning,
                        ),
                      ),
                      if (!trailingRemoval && PlatformUI.isDesktop) remove,
                    ],
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        HermesStatusPulse(
                          attention: awaitingApproval,
                          connected: effectiveConnected == true,
                          pulsing:
                              !awaitingApproval &&
                              effectiveConnected == true &&
                              freshness ==
                                  HermesTopologyFreshness.freshRemote &&
                              !checking,
                        ),
                        const SizedBox(width: AppSpacing.xs),
                        Flexible(
                          child: Text(
                            metadata.join(' · '),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.supporting.copyWith(
                              color: awaitingApproval
                                  ? context.chroma.warning
                                  : context.chroma.textTertiary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (replaced && !PlatformUI.isDesktop) remove,
                  ],
                ),
              ),
              if (trailingRemoval) remove,
              if (showActions)
                PopupMenuButton<_GatewayAction>(
                  key: ValueKey('hermes-gateway-actions-$gatewayId'),
                  tooltip: l10n.options,
                  // Rename is local and remains available without relay authority.
                  onSelected: (action) {
                    switch (action) {
                      case _GatewayAction.rename:
                        renameAgent(context, ref, gatewayId, label);
                      case _GatewayAction.revoke:
                        (onRemoveGateway ?? onRevokeGateway)?.call();
                      case _GatewayAction.removeFromDevice:
                        onRemoveFromDevice?.call();
                    }
                  },
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      value: _GatewayAction.rename,
                      child: _MenuLabel(
                        icon: AppIcons.edit,
                        label: l10n.rename,
                      ),
                    ),
                    if (onRemoveFromDevice != null)
                      PopupMenuItem(
                        key: ValueKey('hermes-remove-from-device-$gatewayId'),
                        value: _GatewayAction.removeFromDevice,
                        child: _MenuLabel(
                          icon: AppIcons.visibilityOff,
                          label: l10n.hermesRemoveFromDevice,
                        ),
                      ),
                    PopupMenuItem(
                      value: _GatewayAction.revoke,
                      enabled:
                          canRevoke &&
                          (onRemoveGateway ?? onRevokeGateway) != null,
                      child: _MenuLabel(
                        icon: onRemoveGateway == null
                            ? AppIcons.linkOff
                            : AppIcons.deleteOutline,
                        label: l10n.agentRemoveTitle,
                        destructive: true,
                      ),
                    ),
                  ],
                ),
            ],
          ),
        );
      },
    );
  }
}

class _MenuLabel extends StatelessWidget {
  const _MenuLabel({
    required this.icon,
    required this.label,
    this.destructive = false,
  });

  final IconData icon;
  final String label;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final color = destructive ? context.chroma.danger : null;
    return Row(
      children: [
        Icon(icon, size: 18, color: color),
        const SizedBox(width: AppSpacing.s),
        Flexible(
          child: Text(
            label,
            style: AppTypography.controlValue.copyWith(color: color),
          ),
        ),
      ],
    );
  }
}

enum _GatewayAction { rename, removeFromDevice, revoke }

String _connectionLabel(
  AppLocalizations l10n,
  bool? connected,
  HermesTopologyFreshness freshness,
  bool checking,
) {
  if (connected == null) return checking ? l10n.checking : l10n.unknown;
  final status = connected ? l10n.connected : l10n.notConnected;
  if (freshness == HermesTopologyFreshness.lastKnownRemote) {
    return l10n.hermesLastKnownConnection(status);
  }
  return l10n.hermesConnectionAtRefresh(status);
}

String _formatDateTime(BuildContext context, DateTime value) {
  final local = value.toLocal();
  final material = MaterialLocalizations.of(context);
  return '${material.formatMediumDate(local)} '
      '${material.formatTimeOfDay(TimeOfDay.fromDateTime(local))}';
}
