// SPDX-License-Identifier: MIT
import '../../ui_block_base.dart';
import '../../ui_block_definition.dart';
import '../../ui_block_validation.dart' as v;
import '../../ui_plain_text.dart';

import '../links/links.dart' show uiMediaUrl;

/// A bounded collection of actual tool-result images.
final class UiGalleryBlock extends UiBlock {
  UiGalleryBlock({super.title, required List<UiGalleryImage> images})
    : images = List.unmodifiable(images);
  final List<UiGalleryImage> images;
}

final class UiGalleryImage {
  const UiGalleryImage(this.url, this.caption);
  final String url;
  final String? caption;
}

UiGalleryBlock parseUiGallery(Map<String, dynamic> map) => UiGalleryBlock(
  title: v.optionalText(map, 'title'),
  images: [
    for (final item in v.objects(map, 'images', 2, 12))
      UiGalleryImage(
        uiMediaUrl(v.required(item, 'url')),
        v.optionalText(item, 'caption'),
      ),
  ],
);

List<String> plainUiGallery(UiGalleryBlock block, UiPlainTextOptions options) =>
    [
      for (final image in block.images)
        '${image.caption == null ? '' : '${image.caption}: '}${image.url}',
    ];

const uiBlockDefinition = UiBlockDefinition<UiGalleryBlock>(
  type: 'gallery',
  parse: parseUiGallery,
  plainText: plainUiGallery,
);
