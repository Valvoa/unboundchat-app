// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:unboundchat/features/chat/presentation/helpers/conversation_time_formatter.dart';

void main() {
  test('uses the selected locale for weekday and month', () async {
    await initializeDateFormatting('de');
    final now = DateTime(2026, 9, 26, 12);
    expect(
      formatRelativeConversationTime(DateTime(2026, 9, 23), now, locale: 'de'),
      'Mi',
    );
    expect(
      formatRelativeConversationTime(DateTime(2026, 2, 3), now, locale: 'de'),
      '3. Feb.',
    );
  });

  test(
    'maps the app Traditional Chinese locale to intl date symbols',
    () async {
      await initializeDateFormatting('zh_TW');
      final now = DateTime(2026, 9, 26, 12);
      expect(
        formatRelativeConversationTime(
          DateTime(2026, 9, 23),
          now,
          locale: 'zh-Hant',
        ),
        '週三',
      );
    },
  );
}
