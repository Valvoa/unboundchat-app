// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_search.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

void main() {
  test('Russian retention inflections find both retention rows', () async {
    final ru = await AppLocalizations.delegate.load(const Locale('ru'));
    for (final query in ['хранение', 'хранения']) {
      for (final id in ['retentionPeriod', 'zeroDataRetention']) {
        final row = searchableSettings.singleWhere((item) => item.id == id);
        expect(
          matchesSettingsQuery(row, ru, query),
          isTrue,
          reason: '$query must find $id',
        );
      }
    }
    expect(
      matchesSettingsQuery(
        searchableSettings.singleWhere((item) => item.id == 'retentionPeriod'),
        ru,
        'пери хранен',
      ),
      isTrue,
    );
    for (final query in ['тема', 'язык', 'бюджет', 'SSH']) {
      expect(
        searchableSettings.any((row) => matchesSettingsQuery(row, ru, query)),
        isTrue,
        reason: query,
      );
    }
  });

  test('short words and other locales keep substring results', () async {
    final row = SettingsItem(
      id: 'fixture',
      icon: Icons.settings,
      titleBuilder: (_) => 'хранения тема',
      keywordsBuilder: (_) => [],
      screenBuilder: () => const SizedBox(),
    );
    final ru = await AppLocalizations.delegate.load(const Locale('ru'));
    for (final query in ['темы', 'хран', 'тем', 'тему']) {
      expect(
        matchesSettingsQuery(row, ru, query),
        'хранения тема'.contains(query),
        reason: query,
      );
    }
    final english = await AppLocalizations.delegate.load(const Locale('en'));
    for (final locale in AppLocalizations.supportedLocales.where(
      (locale) => locale.languageCode != 'ru',
    )) {
      final language = locale.toString();
      final l10n = await AppLocalizations.delegate.load(locale);
      expect(matchesSettingsQuery(row, l10n, 'хранение'), isFalse);
      for (final query in [
        'theme',
        'language',
        'budget',
        'SSH',
        'cat',
        'dogs',
      ]) {
        for (final item in searchableSettings) {
          final before = [
            item.title(l10n),
            item.title(english),
            ...item.keywords(l10n),
            ...item.keywords(english),
          ].any((value) => value.toLowerCase().contains(query.toLowerCase()));
          expect(
            matchesSettingsQuery(item, l10n, query),
            before,
            reason: '$language: $query / ${item.id}',
          );
        }
      }
    }
  });
}
