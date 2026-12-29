// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/database/database.dart';
import '../../../../services/logging/log_events.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'message_link_opener.dart';
import 'offline_site_icon.dart';

/// A card widget that displays a rich preview of a URL/citation
class UrlPreviewCard extends StatelessWidget {
  final Citation citation;
  final bool compact;

  const UrlPreviewCard({
    super.key,
    required this.citation,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    final host = Uri.tryParse(citation.url)?.host.replaceFirst('www.', '');
    final domain = host == null || host.isEmpty
        ? AppLocalizations.of(context)!.unknown
        : host;

    if (compact) {
      return _CompactPreview(
        citation: citation,
        domain: domain,
        onTap: () {
          _openUrl(context);
        },
      );
    }

    return _FullPreview(
      citation: citation,
      domain: domain,
      onTap: () {
        _openUrl(context);
      },
    );
  }

  Future<void> _openUrl(BuildContext context) => launchExternalMessageLink(
    citation.url,
    context: context,
    failureEvent: LogEvents.chatUrlPreviewOpenFailed,
  );
}

class _CompactPreview extends StatelessWidget {
  final Citation citation;
  final String? domain;
  final VoidCallback onTap;

  const _CompactPreview({
    required this.citation,
    required this.domain,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    // Use Card with InkWell for bulletproof tap handling
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: context.chroma.surfaceRaised,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.all(Radius.circular(12)),
        side: BorderSide(color: context.chroma.borderSubtle),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              const OfflineSiteIcon(size: 20, iconSize: 12),
              const SizedBox(width: 10),
              // Content
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      citation.title ??
                          domain ??
                          AppLocalizations.of(context)!.linkFallback,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        color: context.chroma.textPrimary,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      domain ?? citation.url,
                      style: TextStyle(
                        fontSize: 11,
                        color: context.chroma.textTertiary,
                      ),
                      maxLines: 1,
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
}

class _FullPreview extends StatelessWidget {
  final Citation citation;
  final String? domain;
  final VoidCallback onTap;

  const _FullPreview({
    required this.citation,
    required this.domain,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    // Use Card with InkWell for bulletproof tap handling
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: context.chroma.surfaceRaised,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.all(Radius.circular(12)),
        side: BorderSide(color: context.chroma.borderSubtle),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              // Domain row with a local site marker.
              Row(
                children: [
                  const OfflineSiteIcon(size: 16, iconSize: 10),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      domain ?? AppLocalizations.of(context)!.unknown,
                      style: TextStyle(
                        fontSize: 11,
                        color: context.chroma.accentInk,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Icon(
                    AppIcons.openInNew,
                    size: 14,
                    color: context.chroma.textDisabled,
                  ),
                ],
              ),
              const SizedBox(height: 8),
              // Title
              Text(
                citation.title ?? AppLocalizations.of(context)!.untitled,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: context.chroma.textPrimary,
                  height: 1.3,
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              // Snippet/description
              if (citation.snippet != null && citation.snippet!.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  citation.snippet!,
                  style: TextStyle(
                    fontSize: 12,
                    color: context.chroma.textTertiary,
                    height: 1.4,
                  ),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// A horizontal list of URL preview cards
class UrlPreviewList extends StatelessWidget {
  final List<Citation> citations;
  final bool compact;

  const UrlPreviewList({
    super.key,
    required this.citations,
    this.compact = true,
  });

  @override
  Widget build(BuildContext context) {
    if (citations.isEmpty) return const SizedBox.shrink();

    if (compact) {
      // Horizontal scrolling list of compact cards
      return SizedBox(
        height: 60,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 4),
          itemCount: citations.length,
          separatorBuilder: (_, _) => const SizedBox(width: 8),
          itemBuilder: (context, index) {
            return SizedBox(
              width: 200,
              child: UrlPreviewCard(citation: citations[index], compact: true),
            );
          },
        ),
      );
    }

    // Vertical list of full cards
    return Column(
      children: citations.map((citation) {
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: UrlPreviewCard(citation: citation),
        );
      }).toList(),
    );
  }
}
