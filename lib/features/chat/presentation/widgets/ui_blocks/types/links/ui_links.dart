// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import '../../../../../../../core/errors/exceptions.dart';
import '../../../../../../../services/logging/app_logger.dart';
import '../../../../../../../services/logging/log_events.dart';
import '../../../../../../../services/logging/log_fields.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import '../../../../../domain/ui_blocks/types/links/links.dart';

import '../../../message_link_opener.dart';
import 'dart:typed_data';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../../domain/ui_blocks/types/gallery/gallery.dart';
import '../gallery/ui_gallery.dart' show openUiMediaImages;

/// Source rows derive their domain from the real destination.
class UiLinks extends StatelessWidget {
  const UiLinks({super.key, required this.block});
  final UiLinksBlock block;
  @override
  Widget build(BuildContext context) => UiBlockShell(
    title: block.title,
    child: Column(
      children: [
        for (var i = 0; i < block.items.length; i++) ...[
          if (i > 0 || block.title != null)
            Divider(height: 1, color: context.chroma.borderSubtle),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.m),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                _LinkThumbnail(item: block.items[i]),
                const SizedBox(width: AppSpacing.m),
                Expanded(
                  child: Semantics(
                    link: true,
                    child: InkWell(
                      key: ValueKey('link-${block.items[i].url}'),
                      onTap: () =>
                          openMessageLink(block.items[i].url, context: context),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(
                          minHeight: AppLayout.hitTarget,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              block.items[i].title,
                              style: AppTypography.rowTitle,
                            ),
                            Text(
                              block.items[i].domain,
                              style: AppTypography.metaMono.copyWith(
                                color: context.chroma.textTertiary,
                              ),
                            ),
                            if (block.items[i].description != null)
                              Text(
                                block.items[i].description!,
                                style: AppTypography.supporting,
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    ),
  );
}

Widget buildUiBlock(UiBlockRenderArgs args) =>
    UiLinks(block: args.block as UiLinksBlock);

class _LinkThumbnail extends StatefulWidget {
  const _LinkThumbnail({required this.item});
  final UiLinkItem item;
  @override
  State<_LinkThumbnail> createState() => _LinkThumbnailState();
}

class _LinkThumbnailState extends State<_LinkThumbnail> {
  Uint8List? _bytes;
  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final bytes = _bytes;
    return ClipRRect(
      borderRadius: BorderRadius.circular(AppRadius.tileSm),
      child: Material(
        color: context.chroma.surfaceRaised,
        child: InkWell(
          onTap: item.image == null || bytes != null
              ? () => openMessageLink(item.url, context: context)
              : () => openUiMediaImages(
                  context,
                  [UiGalleryImage(item.image!, item.title)],
                  openViewer: false,
                  onLoaded: (index, bytes) {
                    if (mounted) setState(() => _bytes = bytes);
                  },
                ),
          child: Semantics(
            button: true,
            label: item.image == null || bytes != null
                ? item.domain
                : AppLocalizations.of(context)!.tapToLoadImage,
            child: SizedBox(
              width: 64,
              height: 48,
              child: bytes == null
                  ? Center(
                      child: item.image == null
                          ? Text(
                              item.domain.substring(0, 1).toUpperCase(),
                              style: AppTypography.screenTitle,
                            )
                          : Icon(
                              Icons.image_outlined,
                              color: context.chroma.textTertiary,
                            ),
                    )
                  : Image.memory(
                      bytes,
                      fit: BoxFit.cover,
                      errorBuilder: (_, error, stack) {
                        AppLogger.instance.event(
                          LogEvents.chatImageRenderDegraded,
                          fields: {
                            'entityKind': LogValue.token('ui_links'),
                            'errorRuntimeType': LogValue.errorType(error),
                            'errorCode': LogValue.errorCode(
                              AppErrorCode.imageRenderFailed,
                            ),
                          },
                          error: error,
                        );
                        return Icon(
                          Icons.broken_image_outlined,
                          color: context.chroma.danger,
                        );
                      },
                    ),
            ),
          ),
        ),
      ),
    );
  }
}
