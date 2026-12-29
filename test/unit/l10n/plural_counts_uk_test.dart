// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

/// Ukrainian plural categories: `one` covers 1, 21, 31 (not 11), `few` covers
/// 2-4 and 22-24, `many` covers 5-20 and 25-30. A hard-coded `=1` shares the
/// generated `one` slot, so its text would also show for 21.
void main() {
  final uk = lookupAppLocalizations(const Locale('uk'));

  void expectForms(String Function(int count) render, Map<int, String> forms) {
    for (final entry in forms.entries) {
      expect(render(entry.key), entry.value, reason: 'count ${entry.key}');
    }
  }

  test('conversationCount follows the Ukrainian plural categories', () {
    expectForms(uk.conversationCount, {
      0: 'Немає розмов',
      1: '1 розмова',
      2: '2 розмови',
      5: '5 розмов',
      11: '11 розмов',
      21: '21 розмова',
    });
  });

  test('folderCount follows the Ukrainian plural categories', () {
    expectForms(uk.folderCount, {
      0: 'Немає папок',
      1: '1 папка',
      2: '2 папки',
      5: '5 папок',
      11: '11 папок',
      21: '21 папка',
    });
  });

  test('syncProgressMessages follows the Ukrainian plural categories', () {
    expectForms(uk.syncProgressMessages, {
      1: '1 повідомлення',
      2: '2 повідомлення',
      5: '5 повідомлень',
      11: '11 повідомлень',
      21: '21 повідомлення',
    });
  });

  test(
    'passphraseAttemptsRemaining follows the Ukrainian plural categories',
    () {
      expectForms(uk.passphraseAttemptsRemaining, {
        1: 'Залишилася 1 спроба',
        2: 'Залишилося 2 спроби',
        5: 'Залишилося 5 спроб',
        11: 'Залишилося 11 спроб',
        21: 'Залишилася 21 спроба',
      });
    },
  );

  test('runtimeActivityEditedFiles carries the count in the singular form', () {
    expectForms(uk.runtimeActivityEditedFiles, {
      1: 'Змінено 1 файл',
      2: 'Змінено 2 файли',
      5: 'Змінено 5 файлів',
      11: 'Змінено 11 файлів',
      21: 'Змінено 21 файл',
    });
  });

  test('agentRunWorkedFor follows the Ukrainian plural categories', () {
    expectForms((steps) => uk.agentRunWorkedFor('3 хв', steps), {
      0: 'Працював 3 хв',
      1: 'Працював 3 хв · 1 крок',
      2: 'Працював 3 хв · 2 кроки',
      5: 'Працював 3 хв · 5 кроків',
      11: 'Працював 3 хв · 11 кроків',
      21: 'Працював 3 хв · 21 крок',
    });
  });

  test('strings that had no few or many form use them for 2, 5 and 11', () {
    expectForms(uk.deepResearchProgressSourceCount, {
      1: '1 джерело',
      2: '2 джерела',
      5: '5 джерел',
      11: '11 джерел',
      21: '21 джерело',
    });
    expectForms(uk.emptyChatsToDelete, {
      0: 'Немає старих чатів',
      1: '1 старий чат',
      2: '2 старі чати',
      5: '5 старих чатів',
      11: '11 старих чатів',
      21: '21 старий чат',
    });
  });

  test('a count of 21 never renders the literal 1 of the singular', () {
    expect(
      uk.syncPendingRetry(21),
      '21 зміна очікує синхронізації — спробу буде повторено автоматично',
    );
    expect(uk.hermesImportAction(21), 'Імпортувати 21 бесіду');
    expect(uk.runtimeActivityDelegated(21), 'Завершив 21 підзавдання');
  });
}
