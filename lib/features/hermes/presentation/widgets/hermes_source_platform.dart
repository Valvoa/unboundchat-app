// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../l10n/app_localizations.dart';

/// Icon and display name for a stock Hermes platform token such as
/// `telegram` or `cli`. Unknown tokens fall back to a chat glyph and the
/// token itself, capitalised, so a new upstream adapter still reads sensibly.
abstract final class HermesSourcePlatform {
  static IconData icon(String platform) => switch (platform) {
    'telegram' => AppIcons.telegramLogo,
    'discord' => AppIcons.discordLogo,
    'slack' => AppIcons.slackLogo,
    'whatsapp' => AppIcons.whatsappLogo,
    'email' => AppIcons.email,
    'cli' => AppIcons.terminal,
    _ => AppIcons.chat,
  };

  static String label(AppLocalizations l10n, String platform) =>
      switch (platform) {
        'telegram' => 'Telegram',
        'discord' => 'Discord',
        'slack' => 'Slack',
        'whatsapp' => 'WhatsApp',
        'signal' => 'Signal',
        'matrix' => 'Matrix',
        'mattermost' => 'Mattermost',
        'email' => l10n.email,
        'sms' => 'SMS',
        'cli' => l10n.hermesPlatformTerminal,
        'api_server' || 'api' => l10n.hermesPlatformApi,
        _ => _capitalised(platform),
      };

  static String _capitalised(String token) {
    final words = token.split(RegExp(r'[_-]+')).where((w) => w.isNotEmpty);
    return words.map((w) => w[0].toUpperCase() + w.substring(1)).join(' ');
  }
}
