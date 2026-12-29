// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

/// Russian plural categories: `one` covers 1, 21, 31, 41 (not 11), `few`
/// covers 2-4 and 22-24, `many` covers 5-20 and 25-30. A hard-coded `=1`
/// shares the generated `one` slot, so its text would also show for 21.
void main() {
  final ru = lookupAppLocalizations(const Locale('ru'));

  void expectForms(String Function(int count) render, Map<int, String> forms) {
    for (final entry in forms.entries) {
      expect(render(entry.key), entry.value, reason: 'count ${entry.key}');
    }
  }

  test('conversationCount follows the Russian plural categories', () {
    expectForms(ru.conversationCount, {
      0: 'Нет разговоров',
      1: '1 разговор',
      2: '2 разговора',
      5: '5 разговоров',
      11: '11 разговоров',
      21: '21 разговор',
      31: '31 разговор',
      41: '41 разговор',
    });
  });

  test('folderCount follows the Russian plural categories', () {
    expectForms(ru.folderCount, {
      0: 'Нет папок',
      1: '1 папка',
      2: '2 папки',
      5: '5 папок',
      11: '11 папок',
      21: '21 папка',
      31: '31 папка',
      41: '41 папка',
    });
  });

  test('syncProgressMessages follows the Russian plural categories', () {
    expectForms(ru.syncProgressMessages, {
      1: '1 сообщение',
      2: '2 сообщения',
      5: '5 сообщений',
      11: '11 сообщений',
      21: '21 сообщение',
      31: '31 сообщение',
      41: '41 сообщение',
    });
  });

  test('runtimeActivityEditedFiles carries the count in the singular form', () {
    expectForms(ru.runtimeActivityEditedFiles, {
      1: 'Изменён 1 файл',
      2: 'Изменено 2 файла',
      5: 'Изменено 5 файлов',
      11: 'Изменено 11 файлов',
      21: 'Изменён 21 файл',
      31: 'Изменён 31 файл',
      41: 'Изменён 41 файл',
    });
  });

  test('agentRunWorkedFor follows the Russian plural categories', () {
    expectForms((steps) => ru.agentRunWorkedFor('3 мин', steps), {
      0: 'Работал 3 мин',
      1: 'Работал 3 мин · 1 шаг',
      2: 'Работал 3 мин · 2 шага',
      5: 'Работал 3 мин · 5 шагов',
      11: 'Работал 3 мин · 11 шагов',
      21: 'Работал 3 мин · 21 шаг',
      31: 'Работал 3 мин · 31 шаг',
      41: 'Работал 3 мин · 41 шаг',
    });
  });

  test('hermesImportFailedTicked names the count without a pronoun', () {
    String failed(int count) =>
        'Не удалось импортировать: $count. Отмечено ниже — можно '
        'попробовать ещё раз.';
    expectForms(ru.hermesImportFailedTicked, {
      for (final count in [1, 2, 5, 11, 21, 31, 41]) count: failed(count),
    });
  });

  test('deepResearchProgressCandidateSources follows the Russian plural '
      'categories', () {
    expectForms(ru.deepResearchProgressCandidateSources, {
      1: '1 возможный источник',
      2: '2 возможных источника',
      5: '5 возможных источников',
      11: '11 возможных источников',
      21: '21 возможный источник',
      31: '31 возможный источник',
      41: '41 возможный источник',
    });
  });
}
