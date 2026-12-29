// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../services/logging/log_event.dart';
import '../../../../services/logging/log_events.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import '../../../../shared/widgets/app_surface.dart';
import '../../domain/markdown_citation_sources.dart';
import 'markdown_source_chips.dart';
import 'message_link_opener.dart';
import 'offline_site_icon.dart';

/// Widget to display parsed URLs from message content
/// Shows all links found in the message, making them easily accessible
class MessageLinksSection extends StatefulWidget {
  final String messageContent;

  const MessageLinksSection({super.key, required this.messageContent});

  @override
  State<MessageLinksSection> createState() => _MessageLinksSectionState();
}

class _MessageLinksSectionState extends State<MessageLinksSection> {
  bool _isExpanded = false; // Start collapsed (opposite of citations)
  late List<String> _urls;

  @override
  void initState() {
    super.initState();
    _urls = _unlinkedUrls(widget.messageContent);
  }

  @override
  void didUpdateWidget(MessageLinksSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.messageContent != widget.messageContent) {
      _urls = _unlinkedUrls(widget.messageContent);
    }
  }

  @override
  Widget build(BuildContext context) {
    // Don't show if no URLs found in content
    if (_urls.isEmpty) {
      return const SizedBox.shrink();
    }

    final l10n = AppLocalizations.of(context)!;

    return AppSurface(
      level: AppSurfaceLevel.panel,
      margin: const EdgeInsets.only(top: AppSpacing.s),
      padding: const EdgeInsets.all(AppSpacing.m),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          // Header with expand/collapse button
          Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: () => setState(() => _isExpanded = !_isExpanded),
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    Icon(
                      AppIcons.link,
                      size: 14,
                      color: context.chroma.accentInk,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      l10n.links,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: context.chroma.textSecondary,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '(${_urls.length})',
                      style: AppTypography.mono.copyWith(
                        fontSize: 11,
                        color: context.chroma.textDisabled,
                      ),
                    ),
                    const Spacer(),
                    Icon(
                      _isExpanded ? AppIcons.expandLess : AppIcons.expandMore,
                      size: 18,
                      color: context.chroma.textTertiary,
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          // Content: chips or preview cards
          if (_isExpanded) _buildPreviewCards() else _buildChips(),
        ],
      ),
    );
  }

  Widget _buildChips() {
    return SizedBox(
      height: 40,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: _urls.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          return _LinkChip(url: _urls[index], index: index + 1);
        },
      ),
    );
  }

  Widget _buildPreviewCards() {
    return Column(
      children: _urls.asMap().entries.map((entry) {
        return Padding(
          padding: EdgeInsets.only(top: entry.key == 0 ? 0 : 8),
          child: _LinkPreviewCard(url: entry.value),
        );
      }).toList(),
    );
  }
}

/// Compact chip for displaying a link
class _LinkChip extends StatelessWidget {
  final String url;
  final int index;

  const _LinkChip({required this.url, required this.index});

  @override
  Widget build(BuildContext context) {
    final host = Uri.tryParse(url)?.host.replaceFirst('www.', '');
    var displayText = host == null || host.isEmpty
        ? AppLocalizations.of(context)!.linkFallback
        : host;
    if (displayText.length > 20) {
      displayText = '${displayText.substring(0, 17)}...';
    }

    return ActionChip(
      onPressed: () => _openUrl(context, url),
      backgroundColor: context.chroma.surface,
      side: BorderSide(color: context.chroma.borderSubtle),
      padding: const EdgeInsets.symmetric(horizontal: 4),
      labelPadding: const EdgeInsets.only(right: 4),
      avatar: Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
        decoration: BoxDecoration(
          color: context.chroma.accentContainer,
          shape: BoxShape.circle,
        ),
        child: Text(
          '$index',
          style: AppTypography.mono.copyWith(
            fontSize: 10,
            fontWeight: FontWeight.w500,
            color: context.chroma.accentInk,
          ),
        ),
      ),
      label: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            displayText,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 12,
              color: context.chroma.textSecondary,
            ),
          ),
          const SizedBox(width: 4),
          Icon(
            AppIcons.openInNew,
            size: 12,
            color: context.chroma.textDisabled,
          ),
        ],
      ),
    );
  }

  Future<void> _openUrl(BuildContext context, String url) =>
      _openListedLink(context, url, LogEvents.chatMessageLinkChipOpenFailed);
}

/// Full preview card for a link
class _LinkPreviewCard extends StatelessWidget {
  final String url;

  const _LinkPreviewCard({required this.url});

  @override
  Widget build(BuildContext context) {
    final host = Uri.tryParse(url)?.host.replaceFirst('www.', '');
    final domain = host == null || host.isEmpty
        ? AppLocalizations.of(context)!.linkFallback
        : host;

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => _openUrl(context, url),
        borderRadius: BorderRadius.circular(AppRadius.s),
        hoverColor: context.chroma.surfaceRaised,
        child: Container(
          padding: const EdgeInsets.all(AppSpacing.m),
          decoration: BoxDecoration(
            color: context.chroma.surfaceRaised,
            borderRadius: BorderRadius.circular(AppRadius.s),
            border: Border.all(color: context.chroma.borderSubtle),
          ),
          child: Row(
            children: [
              const Padding(
                padding: EdgeInsets.only(right: AppSpacing.m),
                child: OfflineSiteIcon(size: 32, iconSize: 18),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      domain,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: context.chroma.accent,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      url,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 11,
                        color: context.chroma.textTertiary,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              Icon(
                AppIcons.openInNew,
                size: 16,
                color: context.chroma.textDisabled,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _openUrl(BuildContext context, String url) =>
      _openListedLink(context, url, LogEvents.chatMessageLinkPreviewOpenFailed);
}

Future<void> _openListedLink(
  BuildContext context,
  String url,
  LogEvent failureEvent,
) => launchExternalMessageLink(
  url,
  context: context,
  failureEvent: failureEvent,
);

// Inline links already have a tap target. Keep the explorer only for raw URLs
// outside code, rather than repeating the same source controls below the reply.
List<String> _unlinkedUrls(String content) {
  final plain = markdownSourceProse(content)
      .replaceAll(RegExp(r'\[[^\n]*?\]\(https?://[^\s]*\)'), '')
      .replaceAll(RegExp(r'<https?://[^>]+>'), '');
  final withoutSources = plain.replaceAll(
    RegExp(
      r'^\s*(?:(?:[-*]|\d+\.)\s+)?(?:\[\^?\d+\]:?\s*)?https?://[^\s]+[ \t]*$',
      multiLine: true,
    ),
    '',
  );
  final cited = markdownCitationSources(content).values.toSet();
  return messageLinkUrls(
    withoutSources,
  ).where((url) => !cited.contains(url)).toList();
}
