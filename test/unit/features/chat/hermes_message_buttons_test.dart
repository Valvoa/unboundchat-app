// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/hermes_cron_delivery.dart';
import 'package:unboundchat/features/chat/domain/hermes_message_buttons.dart';
import 'package:unboundchat/features/chat/domain/hermes_notification_preview.dart';
import 'package:unboundchat/features/hermes/hermes_stock_commands.dart';

void main() {
  final cases =
      jsonDecode(
            File(
              'test/fixtures/hermes_message_buttons_cases.json',
            ).readAsStringSync(),
          )
          as List;
  for (final entry in cases) {
    test(entry['name'] as String, () {
      final content = entry['content'] as String;
      final body = parseHermesCronDelivery(content)?.body ?? content;
      final result = parseHermesMessageButtons(body);
      expect(
        result == null
            ? null
            : {
                'body': result.body,
                'rows': [
                  for (final row in result.rows)
                    [
                      for (final b in row)
                        {
                          'text': b.text,
                          'send': b.send,
                          'url': b.url,
                          'silent': b.silent,
                          'row': b.row,
                          'column': b.column,
                        },
                    ],
                ],
              },
        entry['expected'],
      );
    });
  }
  test('100000 characters and many fences scan in linear time', () {
    final body = 'x' * 100000;
    final watch = Stopwatch()..start();
    expect(
      parseHermesMessageButtons(
        '$body\n```buttons\n[{"text":"A","send":"a"}]\n```',
      )?.body,
      body,
    );
    expect(parseHermesMessageButtons(('```\n```\n' * 12500)), isNull);
    expect(watch.elapsedMilliseconds, lessThan(2000));
  });
  test('stock commands and aliases equal the pinned fixture', () {
    final fixture =
        jsonDecode(
              File(
                'test/fixtures/hermes_gateway_commands_v2026_8_31.json',
              ).readAsStringSync(),
            )
            as Map;
    final expected = <String>{
      for (final command in fixture['commands'] as List) ...[
        command['name'] as String,
        ...(command['aliases'] as List).cast<String>(),
      ],
    };
    expect(hermesStockCommands, expected);
    for (final name in expected) {
      expect(
        isHermesStockCommand(
          ' /${name.toUpperCase().replaceAll('-', '_')} argument ',
        ),
        isTrue,
      );
    }
    expect(isHermesStockCommand('/news-feedback like'), isFalse);
  });
  test('notification excludes actions after removing the cron wrapper', () {
    final content = (cases.last as Map)['content'] as String;
    expect(
      buildHermesNotificationPreview(
        inboundAssistant: true,
        title: 'Chat',
        text: content,
        markdown: true,
      )?.text,
      'Story',
    );
  });
}
