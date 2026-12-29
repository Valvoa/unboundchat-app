// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_icons.dart';
import '../../../../../core/widgets/section_header.dart';
import '../../../../support/presentation/widgets/contact_developer_sheet.dart';
import '../settings_card.dart';
import '../settings_row.dart';

/// Support entry for a Guest session signed out after a cloud wipe.
class SyncStoppedAccountSection extends StatelessWidget {
  const SyncStoppedAccountSection({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final title = l10n.syncStoppedForAccount;
    final subtitle = l10n.syncStoppedForAccountSubtitle;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: l10n.encryption),
        SettingsCard(
          children: [
            SettingsRow(
              icon: AppIcons.emailOutlined,
              title: title,
              subtitle: subtitle,
              semanticLabel: '$title. $subtitle',
              onTap: () => showContactDeveloperSheet(context: context),
            ),
          ],
        ),
      ],
    );
  }
}
