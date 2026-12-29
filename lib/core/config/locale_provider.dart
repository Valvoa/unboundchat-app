// SPDX-License-Identifier: MIT
import 'dart:ui';

import 'package:flutter/widgets.dart'
    show WidgetsBinding, basicLocaleListResolution;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';

/// Supported locales in the app (sorted alphabetically by English name)
class AppLocales {
  /// Preserves preferred-language matching, with English as the final fallback.
  static Locale resolvePreferredLocales(
    List<Locale>? preferred,
    Iterable<Locale> supported,
  ) => basicLocaleListResolution(preferred?.map(_localizationLocale).toList(), [
    const Locale('en'),
    ...supported.where((locale) => locale != const Locale('en')),
  ]);

  // ARB lookup uses zh_TW, while saved choices and platform preferences may
  // identify Traditional Chinese by script or region. Keep Hant for names and
  // persistence, and TW for the generated delegate.
  static Locale _localizationLocale(Locale locale) {
    if (locale.languageCode != 'zh') return locale;
    if (locale.scriptCode == 'Hant' ||
        (locale.scriptCode == null &&
            (locale.countryCode == 'TW' || locale.countryCode == 'HK'))) {
      return const Locale.fromSubtags(
        languageCode: 'zh',
        scriptCode: 'Hant',
        countryCode: 'TW',
      );
    }
    return const Locale('zh');
  }

  static const List<Locale> supportedLocales = [
    Locale('ar'), // Arabic
    Locale.fromSubtags(languageCode: 'zh'), // Chinese (Simplified)
    Locale.fromSubtags(
      languageCode: 'zh',
      scriptCode: 'Hant',
      countryCode: 'TW',
    ), // Chinese (Traditional)
    Locale('cs'), // Czech
    Locale('da'), // Danish
    Locale('nl'), // Dutch
    Locale('en'), // English
    Locale('fi'), // Finnish
    Locale('fr'), // French
    Locale('de'), // German
    Locale('el'), // Greek
    Locale('he'), // Hebrew
    Locale('hi'), // Hindi
    Locale('hu'), // Hungarian
    Locale('id'), // Indonesian
    Locale('it'), // Italian
    Locale('ja'), // Japanese
    Locale('ko'), // Korean
    Locale('ms'), // Malay
    Locale('nb'), // Norwegian (Bokmål)
    Locale('fa'), // Persian
    Locale('pl'), // Polish
    Locale('pt'), // Portuguese
    Locale('ro'), // Romanian
    Locale('ru'), // Russian
    Locale('es'), // Spanish
    Locale('sv'), // Swedish
    Locale('th'), // Thai
    Locale('tr'), // Turkish
    Locale('uk'), // Ukrainian
    Locale('vi'), // Vietnamese
  ];

  /// Returns the native display name for the locale
  static String getDisplayName(Locale locale) {
    // Handle Chinese Traditional specifically
    if (locale.languageCode == 'zh' && locale.scriptCode == 'Hant') {
      return '繁體中文';
    }

    switch (locale.languageCode) {
      case 'ar':
        return 'العربية';
      case 'zh':
        return '简体中文';
      case 'cs':
        return 'Čeština';
      case 'da':
        return 'Dansk';
      case 'nl':
        return 'Nederlands';
      case 'en':
        return 'English';
      case 'fi':
        return 'Suomi';
      case 'fr':
        return 'Français';
      case 'de':
        return 'Deutsch';
      case 'el':
        return 'Ελληνικά';
      case 'he':
        return 'עברית';
      case 'hi':
        return 'हिन्दी';
      case 'hu':
        return 'Magyar';
      case 'id':
        return 'Bahasa Indonesia';
      case 'it':
        return 'Italiano';
      case 'ja':
        return '日本語';
      case 'ko':
        return '한국어';
      case 'ms':
        return 'Bahasa Melayu';
      case 'nb':
        return 'Norsk';
      case 'fa':
        return 'فارسی';
      case 'pl':
        return 'Polski';
      case 'pt':
        return 'Português';
      case 'ro':
        return 'Română';
      case 'ru':
        return 'Русский';
      case 'es':
        return 'Español';
      case 'sv':
        return 'Svenska';
      case 'th':
        return 'ไทย';
      case 'tr':
        return 'Türkçe';
      case 'uk':
        return 'Українська';
      case 'vi':
        return 'Tiếng Việt';
      default:
        return locale.languageCode;
    }
  }

  /// Returns the English name for the locale
  static String getEnglishName(Locale locale) {
    // Handle Chinese Traditional specifically
    if (locale.languageCode == 'zh' && locale.scriptCode == 'Hant') {
      return 'Chinese (Traditional)';
    }

    switch (locale.languageCode) {
      case 'ar':
        return 'Arabic';
      case 'zh':
        return 'Chinese (Simplified)';
      case 'cs':
        return 'Czech';
      case 'da':
        return 'Danish';
      case 'nl':
        return 'Dutch';
      case 'en':
        return 'English';
      case 'fi':
        return 'Finnish';
      case 'fr':
        return 'French';
      case 'de':
        return 'German';
      case 'el':
        return 'Greek';
      case 'he':
        return 'Hebrew';
      case 'hi':
        return 'Hindi';
      case 'hu':
        return 'Hungarian';
      case 'id':
        return 'Indonesian';
      case 'it':
        return 'Italian';
      case 'ja':
        return 'Japanese';
      case 'ko':
        return 'Korean';
      case 'ms':
        return 'Malay';
      case 'nb':
        return 'Norwegian';
      case 'fa':
        return 'Persian';
      case 'pl':
        return 'Polish';
      case 'pt':
        return 'Portuguese';
      case 'ro':
        return 'Romanian';
      case 'ru':
        return 'Russian';
      case 'es':
        return 'Spanish';
      case 'sv':
        return 'Swedish';
      case 'th':
        return 'Thai';
      case 'tr':
        return 'Turkish';
      case 'uk':
        return 'Ukrainian';
      case 'vi':
        return 'Vietnamese';
      default:
        return locale.languageCode;
    }
  }

  /// Returns the flag emoji for the locale
  static String getFlag(Locale locale) {
    // Handle Chinese Traditional specifically (Taiwan flag)
    if (locale.languageCode == 'zh' && locale.scriptCode == 'Hant') {
      return '🇹🇼';
    }

    switch (locale.languageCode) {
      case 'ar':
        return '🇸🇦'; // Saudi Arabia (representative)
      case 'zh':
        return '🇨🇳';
      case 'cs':
        return '🇨🇿';
      case 'da':
        return '🇩🇰';
      case 'nl':
        return '🇳🇱';
      case 'en':
        return '🇬🇧';
      case 'fi':
        return '🇫🇮';
      case 'fr':
        return '🇫🇷';
      case 'de':
        return '🇩🇪';
      case 'el':
        return '🇬🇷';
      case 'he':
        return '🇮🇱';
      case 'hi':
        return '🇮🇳';
      case 'hu':
        return '🇭🇺';
      case 'id':
        return '🇮🇩';
      case 'it':
        return '🇮🇹';
      case 'ja':
        return '🇯🇵';
      case 'ko':
        return '🇰🇷';
      case 'ms':
        return '🇲🇾';
      case 'nb':
        return '🇳🇴';
      case 'fa':
        return '🇮🇷';
      case 'pl':
        return '🇵🇱';
      case 'pt':
        return '🇧🇷'; // Brazil (largest Portuguese-speaking)
      case 'ro':
        return '🇷🇴';
      case 'ru':
        return '🇷🇺';
      case 'es':
        return '🇪🇸';
      case 'sv':
        return '🇸🇪';
      case 'th':
        return '🇹🇭';
      case 'tr':
        return '🇹🇷';
      case 'uk':
        return '🇺🇦';
      case 'vi':
        return '🇻🇳';
      default:
        return '🌐';
    }
  }

  /// Check if locale is RTL (right-to-left)
  static bool isRtl(Locale locale) {
    return ['ar', 'he', 'fa'].contains(locale.languageCode);
  }
}

/// Notifier for managing app locale
class LocaleNotifier extends Notifier<Locale?> {
  static const _localeKey = 'app_locale';
  static const _scriptKey = 'app_locale_script';

  @override
  Locale? build() {
    _loadLocale();
    return null;
  }

  Future<void> _loadLocale() async {
    final String? languageCode;
    final String? scriptCode;
    try {
      final prefs = await SharedPreferences.getInstance();
      languageCode = prefs.getString(_localeKey);
      scriptCode = prefs.getString(_scriptKey);
    } catch (error, stackTrace) {
      // An unreadable preference store keeps the system locale.
      AppLogger.instance.event(
        LogEvents.settingsPersistFailed,
        fields: {'phase': LogValue.token('locale_load')},
        error: error,
        stackTrace: stackTrace,
      );
      return;
    }

    if (languageCode != null) {
      if (scriptCode != null) {
        state = AppLocales._localizationLocale(
          Locale.fromSubtags(
            languageCode: languageCode,
            scriptCode: scriptCode,
          ),
        );
      } else {
        state = Locale(languageCode);
      }
    }
    // If no saved locale, state remains null (will use system locale)
  }

  Future<void> setLocale(Locale? locale) async {
    if (locale != null) locale = AppLocales._localizationLocale(locale);
    final prefs = await SharedPreferences.getInstance();

    if (locale == null) {
      // Use system locale
      await prefs.remove(_localeKey);
      await prefs.remove(_scriptKey);
    } else {
      await prefs.setString(_localeKey, locale.languageCode);
      if (locale.scriptCode != null) {
        await prefs.setString(_scriptKey, locale.scriptCode!);
      } else {
        await prefs.remove(_scriptKey);
      }
    }

    state = locale;
  }

  /// Get the effective locale (saved locale or system default)
  Locale getEffectiveLocale() {
    if (state != null) {
      return state!;
    }

    return AppLocales.resolvePreferredLocales(
      WidgetsBinding.instance.platformDispatcher.locales,
      AppLocales.supportedLocales,
    );
  }

  /// Check whether any system preference has a supported language.
  bool isSystemLocaleSupported() {
    return WidgetsBinding.instance.platformDispatcher.locales.any(
      (locale) => AppLocales.supportedLocales.any(
        (supported) => supported.languageCode == locale.languageCode,
      ),
    );
  }
}

/// Provider for app locale
final localeProvider = NotifierProvider<LocaleNotifier, Locale?>(
  LocaleNotifier.new,
);

/// Provider to check if using system locale
final isUsingSystemLocaleProvider = Provider<bool>((ref) {
  final locale = ref.watch(localeProvider);
  return locale == null;
});
