// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/page_transitions.dart';
import '../../../../../core/widgets/section_header.dart';
import '../../../../connectors/presentation/google_connector_settings_controller.dart';
import '../../../../connectors/presentation/google_connector_status_l10n.dart';
import '../../screens/google_connector_settings_screen.dart';
import '../../../../../shared/providers/google_auth_capabilities_provider.dart';
import '../../screens/mcp_servers_settings_screen.dart';
import '../settings_card.dart';
import '../settings_row.dart';

/// Mobile-shell wrapper for the "Connectors" section.
class ConnectorsSection extends StatelessWidget {
  const ConnectorsSection({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: l10n.connectors),
        SettingsCard(children: connectorsSectionTiles()),
      ],
    );
  }
}

/// Tile list for the Connectors section, shared by both settings shells.
List<Widget> connectorsSectionTiles() {
  return [const _GoogleConnectorsTile(), const _McpServersTile()];
}

class _McpServersTile extends StatelessWidget {
  const _McpServersTile();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsRow(
      icon: AppIcons.link,
      title: l10n.mcpServers,
      semanticLabel: l10n.mcpServers,
      onTap: () => Navigator.push(
        context,
        platformPageRoute(builder: (_) => const McpServersSettingsScreen()),
      ),
    );
  }
}

class _GoogleConnectorsTile extends ConsumerWidget {
  const _GoogleConnectorsTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    if (!ref.watch(googleConnectorAvailableProvider)) {
      return SettingsRow(
        icon: AppIcons.link,
        title: l10n.googleConnectorSettingsTitle,
        subtitle: l10n.googleConnectorAuthUnavailable,
        showChevron: false,
        semanticLabel: l10n.googleConnectorAuthUnavailable,
      );
    }
    final snapshot = ref.watch(googleConnectorSettingsSnapshotProvider);
    final data = snapshot.asData?.value;
    final statusLabel = data == null
        ? null
        : googleConnectorStatusLabel(l10n, data.status);
    return SettingsRow(
      icon: AppIcons.link,
      title: l10n.googleConnectorSettingsTitle,
      subtitle: l10n.googleConnectorTileSubtitleAgent,
      rightText: statusLabel,
      semanticLabel: statusLabel == null
          ? l10n.googleConnectorSettingsTitle
          : '${l10n.googleConnectorSettingsTitle}: $statusLabel',
      onTap: () => Navigator.push(
        context,
        platformPageRoute(
          builder: (_) => const GoogleConnectorSettingsScreen(),
        ),
      ),
    );
  }
}
