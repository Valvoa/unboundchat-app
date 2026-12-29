// SPDX-License-Identifier: MIT
import 'dart:ui';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/locale_provider.dart';
import '../../l10n/app_localizations.dart';

/// Localizations for the app's effective locale, including system-locale mode.
final appLocalizationsProvider = Provider<AppLocalizations>((ref) {
  ref.watch(localeProvider);
  final effectiveLocale = ref
      .read(localeProvider.notifier)
      .getEffectiveLocale();
  return lookupAppLocalizations(_normalizedLookupLocale(effectiveLocale));
});

Locale _normalizedLookupLocale(Locale locale) {
  if (locale.languageCode == 'zh' && locale.scriptCode == 'Hant') {
    return const Locale.fromSubtags(languageCode: 'zh', countryCode: 'TW');
  }
  return locale;
}
