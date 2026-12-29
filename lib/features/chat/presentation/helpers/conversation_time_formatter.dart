// SPDX-License-Identifier: MIT
import 'dart:ui' show Locale, PlatformDispatcher;

import 'package:intl/intl.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

/// Formats a conversation date using the active locale supplied by its host.
String formatRelativeConversationTime(
  DateTime when,
  DateTime now, {
  String? locale,
}) {
  final requestedLocale =
      locale ??
      Intl.defaultLocale ??
      PlatformDispatcher.instance.locale.toLanguageTag();
  final language = requestedLocale == 'zh-Hant' || requestedLocale == 'zh_TW'
      ? 'zh_TW'
      : requestedLocale.replaceAll('-', '_');
  if (when.year == now.year && when.month == now.month && when.day == now.day) {
    final hh = when.hour.toString().padLeft(2, '0');
    final mm = when.minute.toString().padLeft(2, '0');
    return '$hh:$mm';
  }
  final yesterday = now.subtract(const Duration(days: 1));
  if (when.year == yesterday.year &&
      when.month == yesterday.month &&
      when.day == yesterday.day) {
    final appLocale = AppLocalizations.supportedLocales.firstWhere(
      (supported) =>
          supported.toLanguageTag() == requestedLocale ||
          supported.languageCode == language ||
          (language == 'zh_TW' && supported.toLanguageTag() == 'zh-Hant'),
      orElse: () => const Locale('en'),
    );
    return lookupAppLocalizations(appLocale).yesterday;
  }
  final diffDays = now.difference(when).inDays;
  if (diffDays < 7) {
    return DateFormat.E(language).format(when);
  }
  if (when.year == now.year) {
    return DateFormat.MMMd(language).format(when);
  }
  return '${when.year}';
}
