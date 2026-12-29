// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../services/settings/dev_mode_provider.dart';
import '../widgets/sections/connectors_section.dart';
import '../widgets/sections/danger_zone_section.dart';
import '../widgets/sections/data_section.dart';
import '../widgets/sections/model_routing_section.dart';
import '../widgets/sections/render_mode_section.dart';
import '../widgets/sections/security_privacy_section.dart';
import '../widgets/settings_scaffold.dart';

/// Advanced settings (P115): the power-user surface. Everyday settings live
/// on [SettingsScreen]; this screen contains integration plumbing and recovery
/// controls — connectors, model routing, data/sync, security, and danger zone.
class AdvancedSettingsScreen extends ConsumerWidget {
  const AdvancedSettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final isDevMode = ref.watch(devModeProvider);

    return SettingsScaffold(
      title: l10n.advancedSettings,
      child: ListView(
        padding: EdgeInsets.only(
          bottom: 24 + MediaQuery.of(context).padding.bottom,
        ),
        children: [
          const ConnectorsSection(),
          const ModelRoutingSection(),
          if (isDevMode) const RenderModeSection(),
          DataSection(isDevMode: isDevMode),
          const SecurityPrivacySection(),
          const DangerZoneSection(),
        ],
      ),
    );
  }
}
