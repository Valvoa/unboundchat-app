// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/open_rail/open_rail_switch.dart';
import '../../../../shared/widgets/open_rail/sync_dot.dart';
import '../../../settings/presentation/widgets/settings_card.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../../data/providers/self_hosted_providers.dart';
import '../../domain/models/self_hosted_endpoint.dart';
import 'edit_endpoint_screen.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

class SelfHostedEndpointsScreen extends ConsumerWidget {
  const SelfHostedEndpointsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final endpointsAsync = ref.watch(selfHostedEndpointsProvider);

    return SettingsScaffold(
      title: l10n.selfHostedModels,
      child: endpointsAsync.view(
        data: (endpoints) => _buildList(context, ref, endpoints, l10n),
        loading: () => Center(
          child: CircularProgressIndicator(color: context.chroma.accent),
        ),
        event: LogEvents.modelSelfHostedEndpointListLoadFailed,
        style: AsyncErrorStyle.panel,
        onRetry: () => ref.invalidate(selfHostedEndpointsProvider),
      ),
    );
  }

  Widget _buildList(
    BuildContext context,
    WidgetRef ref,
    List<SelfHostedEndpoint> endpoints,
    AppLocalizations l10n,
  ) {
    if (endpoints.isEmpty) {
      return _EmptyState(
        title: l10n.selfHostedNoEndpoints,
        subtitle: l10n.selfHostedNoEndpointsDescription,
        actionLabel: l10n.selfHostedAddEndpoint,
        onAdd: () => _navigateToAdd(context),
      );
    }

    return ListView(
      padding: EdgeInsets.only(
        top: AppSpacing.s,
        bottom: 24 + MediaQuery.of(context).padding.bottom,
      ),
      children: [
        Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(
            AppSpacing.l,
            AppSpacing.l,
            AppSpacing.l,
            AppSpacing.s,
          ),
          child: Text(
            l10n.selfHostedNoEndpointsDescription,
            style: AppTypography.supporting.copyWith(
              color: context.chroma.textTertiary,
            ),
          ),
        ),
        SectionHeader(label: l10n.selfHostedEndpointCount(endpoints.length)),
        SettingsCard(
          children: [
            for (final endpoint in endpoints)
              _EndpointRow(
                endpoint: endpoint,
                onToggle: (value) => ref
                    .read(selfHostedEndpointsProvider.notifier)
                    .toggleEndpoint(endpoint.id, value),
                onEdit: () => _navigateToEdit(context, endpoint),
                onDelete: () => _confirmDelete(context, ref, endpoint, l10n),
              ),
          ],
        ),
        const SizedBox(height: AppSpacing.l),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
          child: Interactive(
            style: InteractiveStyle.newChat,
            onTap: () => _navigateToAdd(context),
            semanticLabel: l10n.selfHostedAddEndpoint,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Icon(AppIcons.add, size: 20),
                const SizedBox(width: AppSpacing.s),
                Text(
                  l10n.selfHostedAddEndpoint,
                  style: AppTypography.controlLabel,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  void _navigateToAdd(BuildContext context) {
    Navigator.push(
      context,
      platformPageRoute(builder: (context) => const EditEndpointScreen()),
    );
  }

  void _navigateToEdit(BuildContext context, SelfHostedEndpoint endpoint) {
    Navigator.push(
      context,
      platformPageRoute(
        builder: (context) => EditEndpointScreen(endpoint: endpoint),
      ),
    );
  }

  Future<void> _confirmDelete(
    BuildContext context,
    WidgetRef ref,
    SelfHostedEndpoint endpoint,
    AppLocalizations l10n,
  ) async {
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.selfHostedDeleteEndpoint),
        content: Text(l10n.selfHostedDeleteEndpointConfirm(endpoint.name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(foregroundColor: context.chroma.danger),
            child: Text(l10n.delete),
          ),
        ],
      ),
    );
    if (confirmed == true && context.mounted) {
      await ref
          .read(selfHostedEndpointsProvider.notifier)
          .deleteEndpoint(endpoint.id);
    }
  }
}

class _EndpointRow extends StatelessWidget {
  final SelfHostedEndpoint endpoint;
  final ValueChanged<bool> onToggle;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  const _EndpointRow({
    required this.endpoint,
    required this.onToggle,
    required this.onEdit,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final tileBg = endpoint.isEnabled
        ? context.chroma.accentContainer
        : context.chroma.surfaceRaised;
    final tileBorder = endpoint.isEnabled
        ? context.chroma.accentBorder
        : context.chroma.borderSubtle;
    final iconColor = endpoint.isEnabled
        ? context.chroma.accent
        : context.chroma.textTertiary;

    return Interactive(
      style: InteractiveStyle.row,
      onTap: onEdit,
      semanticLabel: endpoint.name,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: tileBg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: tileBorder, width: 1),
            ),
            alignment: Alignment.center,
            child: Icon(AppIcons.dns, size: 16, color: iconColor),
          ),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  endpoint.name,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: context.chroma.textPrimary,
                    height: 1.3,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 1),
                Text(
                  endpoint.baseUrl,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12,
                    color: context.chroma.textTertiary,
                    height: 1.4,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.s),
          SyncDot(
            pulsing: false,
            color: endpoint.isEnabled
                ? context.chroma.success
                : context.chroma.textTertiary,
          ),
          const SizedBox(width: AppSpacing.s),
          OpenRailSwitch(
            value: endpoint.isEnabled,
            onChanged: onToggle,
            semanticLabel: endpoint.name,
          ),
          const SizedBox(width: 4),
          _RowMenu(onDelete: onDelete),
        ],
      ),
    );
  }
}

class _RowMenu extends StatelessWidget {
  final VoidCallback onDelete;
  const _RowMenu({required this.onDelete});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return PopupMenuButton<String>(
      icon: Icon(
        AppIcons.moreVert,
        color: context.chroma.textTertiary,
        size: 18,
      ),
      tooltip: l10n.moreActions,
      color: context.chroma.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: AppRadius.rM,
        side: BorderSide(color: context.chroma.borderSubtle, width: 1),
      ),
      onSelected: (value) {
        if (value == 'delete') onDelete();
      },
      itemBuilder: (context) => [
        PopupMenuItem(
          value: 'delete',
          child: Row(
            children: [
              Icon(
                AppIcons.deleteOutline,
                color: context.chroma.danger,
                size: 18,
              ),
              const SizedBox(width: AppSpacing.s),
              Text(
                l10n.delete,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 13.5,
                  color: context.chroma.danger,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _EmptyState extends StatelessWidget {
  final String title;
  final String subtitle;
  final String actionLabel;
  final VoidCallback onAdd;

  const _EmptyState({
    required this.title,
    required this.subtitle,
    required this.actionLabel,
    required this.onAdd,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xl),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: context.chroma.surface,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color: context.chroma.borderSubtle,
                  width: 1,
                ),
              ),
              alignment: Alignment.center,
              child: Icon(
                AppIcons.dns,
                size: 28,
                color: context.chroma.textTertiary,
              ),
            ),
            const SizedBox(height: AppSpacing.l),
            Text(
              title,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: context.chroma.textPrimary,
                height: 1.3,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: AppSpacing.s),
            Text(
              subtitle,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13,
                color: context.chroma.textTertiary,
                height: 1.5,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: AppSpacing.xl),
            Interactive(
              style: InteractiveStyle.newChat,
              onTap: onAdd,
              semanticLabel: actionLabel,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(AppIcons.add, size: 16),
                  const SizedBox(width: AppSpacing.s),
                  Text(
                    actionLabel,
                    style: const TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w500,
                      letterSpacing: -0.135,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
