// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/helpers/search_message_text.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/l10n/app_localizations_de.dart';

import '../../../helpers/test_data_builders.dart';

void main() {
  late SearchMessageTextCache cache;
  setUp(
    () => cache = SearchMessageTextCache()..useLabels(AppLocalizationsEn()),
  );

  test('plain user messages keep Markdown marks and URLs searchable', () {
    const source = '**literal** [label](https://hidden.test)';
    final user = buildTestMessage(content: source);
    expect(cache.textFor(user), source);
    expect(cache.textFor(user, markdown: true), 'literal label');
    expect(cache.textFor(user, markdown: false), source);
  });

  test('plain messages index the same layout text the bubble shows', () {
    // Plain bubbles normalize line endings before layout; find offsets must
    // point into that visible string, not the stored raw text.
    final message = buildTestMessage(content: 'literal\r\ntext');
    expect(cache.textFor(message), 'literal\ntext');
    expect(cache.textFor(message, markdown: false), 'literal\ntext');
  });

  test('edits replace cached text even when the message ID stays the same', () {
    final message = buildTestMessage(
      content: '**old**',
      role: MessageRole.assistant,
    );
    expect(cache.textFor(message), 'old');
    expect(cache.textFor(message.copyWith(content: '**new**')), 'new');
    expect(cache.textFor(message), 'old');
  });

  test('UI blocks and disclosures use the same readable labels as the view', () {
    final message = buildTestMessage(
      role: MessageRole.assistant,
      content:
          '```ui\n{"type":"stats","items":[{"label":"needle","value":"12"}]}\n```\n\n'
          '<details>\n<summary>More **words**</summary>\nBody *text*\n</details>',
    );
    expect(cache.textFor(message), 'needle: 12\n\nMore words\nBody text');
  });

  test('search snippets drop rejected UI fence bodies', () {
    final message = buildTestMessage(
      role: MessageRole.assistant,
      content: 'Before\n```ui\n{broken\n```',
    );
    expect(cache.textFor(message), 'Before');
  });

  test('a locale change replaces cached disclosure labels', () {
    final message = buildTestMessage(
      role: MessageRole.assistant,
      content: '<details>\nBody\n</details>',
    );
    expect(
      cache.textFor(message),
      contains(AppLocalizationsEn().markdownDetailsDefaultSummary),
    );
    cache.useLabels(AppLocalizationsDe());
    expect(
      cache.textFor(message),
      contains(AppLocalizationsDe().markdownDetailsDefaultSummary),
    );
  });

  test(
    'global snippets include a full long query and start near the match',
    () {
      final query = List.filled(150, 'q').join();
      final message = buildTestMessage(
        role: MessageRole.assistant,
        content: '${List.filled(200, 'before ').join()}**$query** tail',
      );
      final result = cache.resultFor(
        MessageSearchResult(
          message: message,
          conversationId: 1,
          conversationTitle: 'Title',
        ),
        query,
        markdown: true,
      )!;
      expect(result.snippet!.text, startsWith('…'));
      expect(result.snippet!.text, contains(query));
      final hit = result.snippet!.ranges.single;
      expect(result.snippet!.text.substring(hit.start, hit.end), query);
      expect(result.toNavigationTarget(query).messageId, message.id);
      expect(result.toNavigationTarget(query).contentRange, isNull);
    },
  );

  test('2,000 messages stay cached while typing and survive one edit', () {
    final messages = List.generate(
      2000,
      (id) => buildTestMessage(
        id: id,
        role: MessageRole.assistant,
        content:
            'Message $id **важно:** Существенное [guide](https://hidden.test/$id)',
      ),
    );
    final rendered = messages.map(cache.textFor).toList();
    for (final query in [
      'в',
      'важ',
      'важно:',
      'важно: Существенное',
      'hidden.test',
      '**',
    ]) {
      final matches = <int>[];
      for (var i = 0; i < messages.length; i++) {
        final text = cache.textFor(messages[i]);
        // Reusing the exact string is the cache's public performance contract.
        expect(identical(text, rendered[i]), isTrue);
        if (text.contains(query)) matches.add(i);
      }
      expect(
        matches.length,
        query == '**' || query == 'hidden.test' ? 0 : 2000,
      );
    }
    final edited = messages[1000].copyWith(content: '**changed**');
    expect(cache.textFor(edited), 'changed');
    expect(identical(cache.textFor(messages[999]), rendered[999]), isTrue);
    cache.retain([messages[999], edited]);
    expect(cache.textFor(edited), 'changed');
  });
}
