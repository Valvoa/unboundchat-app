// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

/// Russian labels use sentence case; English-style Title Case reads as a
/// machine translation (1.5.156 phone check: "Автоудаление Старых Чатов").
void main() {
  test('Russian settings labels are in sentence case', () async {
    final l10n = await AppLocalizations.delegate.load(const Locale('ru'));

    final labels = {
      'autoDeleteEmptyChats': l10n.autoDeleteEmptyChats,
      'cleanUpConfirm': l10n.cleanUpConfirm,
      'helpImproveApp': l10n.helpImproveApp,
      'proFreeTrial': l10n.proFreeTrial,
    };
    expect(labels, {
      'autoDeleteEmptyChats': 'Автоудаление старых чатов',
      'cleanUpConfirm': 'Очистить старые чаты?',
      'helpImproveApp': 'Помочь улучшить UnboundChat',
      'proFreeTrial': 'Pro (пробный период)',
    });

    final word = RegExp('[А-ЯЁа-яё][а-яё-]*');
    for (final MapEntry(:key, :value) in labels.entries) {
      final laterWords = word.allMatches(value).skip(1).map((m) => m[0]!);
      expect(
        laterWords.where((w) => w[0] != w[0].toLowerCase()),
        isEmpty,
        reason: '$key is in Title Case: $value',
      );
    }
  });
}
