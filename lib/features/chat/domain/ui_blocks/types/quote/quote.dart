// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_plain_text.dart';
import '../links/links.dart' show uiMediaUrl;
import '../news/news.dart' show newsText, newsOptionalText, newsDate;

/// A verbatim quotation, distinct from the summarised news body.
final class UiQuoteBlock extends UiBlock {
  const UiQuoteBlock({
    required this.text,
    required this.author,
    this.role,
    this.source,
    this.url,
    this.date,
  });
  final String text, author;
  final String? role, source, url, date;
}

UiQuoteBlock parseUiQuote(Map<String, dynamic> map) => UiQuoteBlock(
  text: newsText(map, 'text', 600),
  author: newsText(map, 'author', 80),
  role: newsOptionalText(map, 'role', 120),
  source: newsOptionalText(map, 'source', 160),
  url: map.containsKey('url') ? uiMediaUrl(map['url']) : null,
  date: map.containsKey('date') ? newsDate(map['date']) : null,
);

List<String> plainUiQuote(UiQuoteBlock block, UiPlainTextOptions options) => [
  '“${block.text}”',
  '— ${block.author}${block.role == null ? '' : ', ${block.role}'}'
      '${block.source == null ? '' : ' · ${block.source}'}'
      '${block.url == null ? '' : ' (${block.url})'}'
      '${block.date == null ? '' : ' · ${block.date}'}',
];

const uiBlockDefinition = UiBlockDefinition<UiQuoteBlock>(
  type: 'quote',
  parse: parseUiQuote,
  plainText: plainUiQuote,
);
