// SPDX-License-Identifier: MIT
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:lucide_icons/lucide_icons.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../../../../core/errors/exceptions.dart';
import '../../../../../../../services/logging/app_logger.dart';
import '../../../../../../../services/logging/log_events.dart';
import '../../../../../../../services/logging/log_fields.dart';
import '../../../../../domain/ui_blocks/types/news/news.dart';
import '../../../../../domain/ui_blocks/types/gallery/gallery.dart';
import '../gallery/ui_gallery.dart' show openUiMediaImages, openUiMediaViewer;
import '../../../message_link_opener.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import '../tabs/inline_answer.dart';

/// Calm news brief with source pills and an explicitly unconfirmed inset.
class UiNews extends StatelessWidget {
  const UiNews({super.key, required this.block});
  final UiNewsBlock block;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    final labels = [
      if (block.region != null) block.region!,
      if (block.topic != null) block.topic!,
      if (block.date != null) newsDisplayDate(context, block.date!),
    ];
    return UiBlockShell(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: AppSpacing.s,
            runSpacing: AppSpacing.s,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (block.urgency != UiNewsUrgency.normal)
                NewsStatusPill(
                  label: block.urgency == UiNewsUrgency.breaking
                      ? l10n.uiNewsBreaking
                      : l10n.uiNewsUpdate,
                  icon: block.urgency == UiNewsUrgency.breaking
                      ? LucideIcons.siren
                      : LucideIcons.refreshCw,
                  danger: block.urgency == UiNewsUrgency.breaking,
                ),
              // Keep each dot with the preceding word when labels wrap.
              for (var i = 0; i < labels.length; i++)
                Text(
                  '${labels[i].toUpperCase()}${i < labels.length - 1 ? '\u00a0·' : ''}',
                  style: AppTypography.kicker.copyWith(color: c.textTertiary),
                ),
            ],
          ),
          const SizedBox(height: AppSpacing.s),
          Semantics(
            header: true,
            child: Text(block.title!, style: AppTypography.screenTitle),
          ),
          const SizedBox(height: AppSpacing.s),
          UiInlineAnswer(
            block.summary,
            style: AppTypography.chatBody.copyWith(color: c.textPrimary),
          ),
          for (final point in block.points)
            Padding(
              padding: const EdgeInsetsDirectional.only(top: AppSpacing.s),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '•',
                    style: AppTypography.chatBody.copyWith(color: c.accentInk),
                  ),
                  const SizedBox(width: AppSpacing.s),
                  Expanded(child: Text(point)),
                ],
              ),
            ),
          if (block.unknown != null)
            Container(
              margin: const EdgeInsetsDirectional.only(top: AppSpacing.m),
              padding: const EdgeInsets.all(AppSpacing.m),
              decoration: BoxDecoration(
                color: c.surfaceRaised,
                borderRadius: AppRadius.rS,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.uiNewsUnconfirmed,
                    style: AppTypography.controlLabel.copyWith(
                      color: c.textSecondary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    block.unknown!,
                    style: AppTypography.chatBody.copyWith(
                      color: c.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          if (block.image != null) ...[
            const SizedBox(height: AppSpacing.m),
            _NewsImage(image: UiGalleryImage(block.image!, block.title)),
          ],
          if (block.sources.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.s),
            Wrap(
              spacing: AppSpacing.xs,
              runSpacing: AppSpacing.xs,
              children: [
                for (var i = 0; i < block.sources.length; i++)
                  NewsSourcePill(
                    number: i + 1,
                    title: block.sources[i].title,
                    url: block.sources[i].url,
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Uses the same consent dialog as source-card thumbnails. Loaded bytes stay
/// local to this preview; the existing dialog owns loading and error feedback.
class _NewsImage extends StatefulWidget {
  const _NewsImage({required this.image});
  final UiGalleryImage image;
  @override
  State<_NewsImage> createState() => _NewsImageState();
}

class _NewsImageState extends State<_NewsImage> {
  Uint8List? _bytes;
  @override
  void didUpdateWidget(_NewsImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.image.url != widget.image.url) _bytes = null;
  }

  void _open() {
    final image = widget.image;
    final bytes = _bytes;
    if (bytes != null) {
      openUiMediaViewer(context, image, bytes);
      return;
    }
    openUiMediaImages(
      context,
      [image],
      openViewer: false,
      onLoaded: (_, bytes) {
        if (mounted && widget.image.url == image.url) {
          setState(() => _bytes = bytes);
        }
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      button: true,
      image: true,
      label: _bytes == null ? l10n.tapToLoadImage : widget.image.caption,
      child: Material(
        color: c.surfaceRaised,
        shape: RoundedRectangleBorder(
          borderRadius: AppRadius.rM,
          side: BorderSide(color: c.borderSubtle),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('news-image'),
          onTap: _open,
          child: SizedBox(
            height: MediaQuery.textScalerOf(context).scale(180),
            width: double.infinity,
            child: _bytes == null
                ? Padding(
                    padding: const EdgeInsets.all(AppSpacing.l),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(LucideIcons.image, color: c.textTertiary),
                        const SizedBox(height: AppSpacing.m),
                        Text(
                          l10n.remoteImageFrom(
                            Uri.parse(widget.image.url).host,
                          ),
                          textAlign: TextAlign.center,
                          style: AppTypography.supporting.copyWith(
                            color: c.textSecondary,
                          ),
                        ),
                        const SizedBox(height: AppSpacing.s),
                        Text(
                          l10n.tapToLoadImage,
                          style: AppTypography.compactLabel.copyWith(
                            color: c.accentInk,
                          ),
                        ),
                      ],
                    ),
                  )
                : Image.memory(
                    _bytes!,
                    fit: BoxFit.cover,
                    errorBuilder: (_, error, stack) {
                      AppLogger.instance.event(
                        LogEvents.chatImageRenderDegraded,
                        fields: {
                          'entityKind': LogValue.token('ui_news'),
                          'errorRuntimeType': LogValue.errorType(error),
                          'errorCode': LogValue.errorCode(
                            AppErrorCode.imageRenderFailed,
                          ),
                        },
                        error: error,
                      );
                      return Center(
                        child: Text(
                          l10n.failedToLoadImage,
                          style: AppTypography.supporting.copyWith(
                            color: c.danger,
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ),
      ),
    );
  }
}

/// Source-civil dates stay on the reported day, rather than changing by device.
String newsDisplayDate(BuildContext context, String source) {
  final locale = Localizations.localeOf(context).toString();
  final date = newsWallDate(source);
  final now = DateTime.now();
  final format = date.year == now.year
      ? DateFormat.MMMMd(locale)
      : DateFormat.yMMMMd(locale);
  final label = format.format(date);
  final today =
      date.year == now.year && date.month == now.month && date.day == now.day;
  return source.contains('T') && today
      ? '$label, ${DateFormat.Hm(locale).format(date)}'
      : label;
}

/// Same bordered domain pill as MarkdownSourceListMd, with a full touch target.
class NewsSourcePill extends StatelessWidget {
  const NewsSourcePill({
    super.key,
    required this.number,
    required this.title,
    required this.url,
  });
  final int number;
  final String title, url;
  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return Semantics(
      link: true,
      linkUrl: Uri.parse(url),
      label: '${AppLocalizations.of(context)!.openSourceUrl(url)}, $title',
      child: Tooltip(
        message: title,
        child: InkWell(
          key: ValueKey('news-source-$number'),
          borderRadius: AppRadius.rPill,
          onTap: () => openMessageLink(url, context: context),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: AppLayout.hitTarget),
            child: Center(
              widthFactor: 1,
              heightFactor: 1,
              child: Container(
                padding: const EdgeInsetsDirectional.fromSTEB(4, 4, 10, 4),
                decoration: BoxDecoration(
                  color: c.surface,
                  border: Border.all(color: c.borderSubtle),
                  borderRadius: AppRadius.rPill,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      constraints: const BoxConstraints(
                        minWidth: 18,
                        minHeight: 18,
                      ),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: c.accentContainer,
                        shape: BoxShape.circle,
                      ),
                      child: Text(
                        '$number',
                        style: AppTypography.mono.copyWith(
                          fontSize: 10,
                          height: 1,
                          fontWeight: FontWeight.w500,
                          color: c.accentInk,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        Uri.parse(url).host.replaceFirst(RegExp(r'^www\.'), ''),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.compactLabel.copyWith(
                          fontWeight: FontWeight.w400,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Bounded status badge; a live dot is static even with reduced motion off.
class NewsStatusPill extends StatelessWidget {
  const NewsStatusPill({
    super.key,
    required this.label,
    this.icon,
    this.danger = false,
    this.neutral = false,
    this.dot = false,
  });
  final String label;
  final IconData? icon;
  final bool danger, neutral, dot;
  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final ink = neutral
        ? c.textSecondary
        : danger
        ? c.danger
        : c.accentInk;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.s,
        vertical: AppSpacing.xs,
      ),
      decoration: BoxDecoration(
        borderRadius: AppRadius.rPill,
        color: neutral
            ? c.surfaceRaised
            : danger
            ? c.dangerContainer
            : c.accentContainer,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (dot) ...[
            Icon(Icons.circle, size: AppSpacing.s, color: ink),
            const SizedBox(width: AppSpacing.xs),
          ] else if (icon != null) ...[
            Icon(icon, size: AppSpacing.l, color: ink),
            const SizedBox(width: AppSpacing.xs),
          ],
          Flexible(
            child: Text(
              label.toUpperCase(),
              style: AppTypography.tagMono.copyWith(color: ink),
            ),
          ),
        ],
      ),
    );
  }
}

Widget buildUiBlock(UiBlockRenderArgs args) =>
    UiNews(block: args.block as UiNewsBlock);
