// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../providers/chat_providers.dart';
import 'message_link_opener.dart';
import 'url_preview_card.dart';
import 'markdown_source_chips.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import '../../../../shared/widgets/app_surface.dart';

/// Widget to display web search citations below a message
class CitationSection extends ConsumerWidget {
  final int messageId;
  final bool webSearchUsed;
  final String messageContent;

  const CitationSection({
    super.key,
    required this.messageId,
    required this.webSearchUsed,
    this.messageContent = '',
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!webSearchUsed) return const SizedBox.shrink();

    final citationsAsync = ref.watch(messageCitationsProvider(messageId));

    return citationsAsync.view(
      data: (citations) {
        final inlineUrls = markdownVisibleSourceUrls(messageContent);
        final unique = <String>{};
        final visible = citations
            .where(
              (source) =>
                  !inlineUrls.contains(source.url) && unique.add(source.url),
            )
            .toList();
        if (visible.isEmpty) return const SizedBox.shrink();
        return _CitationsList(citations: visible, allCitations: citations);
      },
      loading: () => const SizedBox.shrink(),
      event: LogEvents.uiSectionUnavailable,
      style: AsyncErrorStyle.inline,
      fields: {'section': LogValue.token('chat_citations')},
    );
  }
}

class _CitationsList extends StatefulWidget {
  final List<Citation> citations;
  final List<Citation> allCitations;

  const _CitationsList({required this.citations, required this.allCitations});

  @override
  State<_CitationsList> createState() => _CitationsListState();
}

class _CitationsListState extends State<_CitationsList> {
  bool _isExpanded = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    if (!_isExpanded) {
      return Padding(
        padding: const EdgeInsetsDirectional.only(top: AppSpacing.s),
        child: Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            for (var i = 0; i < widget.citations.length; i++)
              _CitationChip(
                citation: widget.citations[i],
                index: widget.allCitations.indexOf(widget.citations[i]) + 1,
              ),
            Interactive(
              style: InteractiveStyle.action,
              onTap: () => setState(() => _isExpanded = true),
              semanticLabel: l10n.expandSources,
              child: SizedBox(
                width: 28,
                height: 32,
                child: Icon(
                  AppIcons.expandMore,
                  size: 16,
                  color: context.chroma.textTertiary,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return AppSurface(
      level: AppSurfaceLevel.panel,
      margin: const EdgeInsets.only(top: AppSpacing.s),
      padding: const EdgeInsets.all(AppSpacing.m),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Interactive(
            style: InteractiveStyle.action,
            onTap: () => setState(() => _isExpanded = !_isExpanded),
            padding: const EdgeInsets.symmetric(horizontal: 4),
            semanticLabel: _isExpanded
                ? l10n.collapseSources
                : l10n.expandSources,
            child: Row(
              children: [
                Icon(
                  AppIcons.travelExplore,
                  size: 14,
                  color: context.chroma.textTertiary,
                ),
                const SizedBox(width: 6),
                Text(
                  l10n.sources.toUpperCase(),
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: context.chroma.textTertiary,
                    letterSpacing: 0.88,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '(${widget.citations.length})',
                  style: TextStyle(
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
          const SizedBox(height: AppSpacing.s),
          _buildPreviewCards(),
        ],
      ),
    );
  }

  Widget _buildPreviewCards() {
    return Column(
      children: widget.citations.asMap().entries.map((entry) {
        return Padding(
          padding: EdgeInsets.only(top: entry.key == 0 ? 0 : 8),
          child: UrlPreviewCard(citation: entry.value, compact: false),
        );
      }).toList(),
    );
  }
}

class _CitationChip extends StatelessWidget {
  final Citation citation;
  final int index;

  const _CitationChip({required this.citation, required this.index});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final host = Uri.tryParse(citation.url)?.host.replaceFirst('www.', '');
    var displayText = host == null || host.isEmpty
        ? citation.title ?? l10n.sourceLabel
        : host;
    if (displayText.length > 20) {
      displayText = '${displayText.substring(0, 17)}...';
    }

    return Interactive(
      style: InteractiveStyle.action,
      padding: EdgeInsets.zero,
      borderRadius: AppRadius.rPill,
      onTap: () => _openUrl(context, citation.url),
      semanticLabel: l10n.openSourceUrl(citation.url),
      child: Container(
        padding: const EdgeInsetsDirectional.fromSTEB(4, 4, 10, 4),
        decoration: BoxDecoration(
          color: context.chroma.surface,
          border: Border.all(color: context.chroma.borderSubtle),
          borderRadius: AppRadius.rPill,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 18,
              height: 18,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: context.chroma.accentContainer,
                shape: BoxShape.circle,
              ),
              child: Text(
                '$index',
                style: AppTypography.mono.copyWith(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: context.chroma.accentInk,
                  letterSpacing: 0,
                ),
              ),
            ),
            const SizedBox(width: 8),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 220),
              child: Text(
                displayText,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  color: context.chroma.textSecondary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openUrl(BuildContext context, String url) =>
      launchExternalMessageLink(
        url,
        context: context,
        failureEvent: LogEvents.chatCitationOpenFailed,
      );
}
