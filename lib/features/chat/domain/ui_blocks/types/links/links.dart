// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

/// Safe external destinations from real conversation or tool results.
final class UiLinksBlock extends UiBlock {
  UiLinksBlock({super.title, required List<UiLinkItem> items})
    : items = List.unmodifiable(items);
  final List<UiLinkItem> items;
}

final class UiLinkItem {
  const UiLinkItem({
    required this.title,
    required this.url,
    this.description,
    this.image,
  });
  final String title;
  final String url;
  final String? description;
  final String? image;
  // The URL is authoritative; model-provided domain labels cannot spoof it.
  String get domain => Uri.parse(url).host;
}

/// Shared by media types: only absolute web URLs, without credentials.
String uiMediaUrl(Object? raw) {
  if (raw is! String) throw UiBlockInvalidReason.wrongType;
  final uri = Uri.tryParse(raw);
  if (raw.length > 2048 ||
      uri == null ||
      !const {'http', 'https'}.contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      raw.contains(RegExp(r'[\x00-\x20]'))) {
    throw UiBlockInvalidReason.outOfRange;
  }
  return raw;
}

UiLinksBlock parseUiLinks(Map<String, dynamic> map) => UiLinksBlock(
  title: v.optionalText(map, 'title'),
  items: [
    for (final item in v.objects(map, 'items', 1, 8))
      UiLinkItem(
        title: v.text(item, 'title'),
        url: uiMediaUrl(v.required(item, 'url')),
        description: v.optionalText(item, 'description', cap: 400),
        image: item.containsKey('image') ? uiMediaUrl(item['image']) : null,
      ),
  ],
);

List<String> plainUiLinks(UiLinksBlock block, UiPlainTextOptions options) => [
  for (final item in block.items) ...[
    '${item.title}: ${item.url}',
    if (item.description != null) item.description!,
  ],
];

const uiBlockDefinition = UiBlockDefinition<UiLinksBlock>(
  type: 'links',
  parse: parseUiLinks,
  plainText: plainUiLinks,
);
