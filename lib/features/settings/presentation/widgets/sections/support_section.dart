// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_icons.dart';
import '../../../../../core/widgets/section_header.dart';
import '../../../../../shared/utils/app_overlays.dart';
import '../../../../tip_jar/presentation/screens/tip_jar_sheet.dart';
import '../settings_card.dart';
import '../settings_row.dart';

/// Mobile-shell wrapper for the "Support" section (Apple Tip Jar).
class SupportSection extends StatelessWidget {
  const SupportSection({super.key});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: AppLocalizations.of(context)!.settingsSupport),
        SettingsCard(children: supportSectionTiles()),
      ],
    );
  }
}

/// Tile list for the Support section. Shared by [SupportSection] (mobile)
/// and `DesktopSettingsShell`'s per-category page.
List<Widget> supportSectionTiles() {
  return const [_SupportDeveloperTile()];
}

class _SupportDeveloperTile extends ConsumerWidget {
  const _SupportDeveloperTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsRow(
      icon: AppIcons.celebration,
      title: l10n.tipJarTitle,
      subtitle: l10n.tipJarSettingsSubtitle,
      onTap: () => showAppSheet(
        context: context,
        showGrabHandle: false,
        isScrollControlled: true,
        builder: (_) => const TipJarSheet(),
      ),
    );
  }
}
