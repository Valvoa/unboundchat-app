// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/app_icons.dart';
import '../../../core/config/spacing.dart';
import '../../../core/config/typography.dart';
import '../../../l10n/app_localizations.dart';
import '../composer/media_file_card.dart' show formatMediaFileSize;
import 'media_preview_archive.dart';

/// Logical pixels of indentation per folder level.
const double _indentPerLevel = 14;

/// One zip's contents, as a list of names and declared sizes.
///
/// Nothing here can open, extract or write a member: it is handed a listing
/// that was read from the central directory and renders it.
class MediaPreviewArchiveBody extends StatelessWidget {
  const MediaPreviewArchiveBody({super.key, required this.listing});

  final MediaPreviewArchiveListing listing;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final size = formatMediaFileSize(listing.totalUncompressedBytes);
    final summary = <String>[
      l10n.agentRunFilesCount(listing.totalEntries),
      ?size,
    ].join(' · ');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.l,
            AppSpacing.m,
            AppSpacing.l,
            AppSpacing.s,
          ),
          child: Semantics(
            key: const ValueKey('media-preview-archive-summary'),
            container: true,
            child: Text(
              summary,
              style: AppTypography.compactLabel.copyWith(
                color: chroma.textSecondary,
              ),
            ),
          ),
        ),
        Divider(height: 1, color: chroma.borderSubtle),
        Expanded(
          child: ListView.builder(
            key: const ValueKey('media-preview-archive-entries'),
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.s),
            itemCount: listing.entries.length,
            itemBuilder: (context, index) =>
                _Row(entry: listing.entries[index]),
          ),
        ),
      ],
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({required this.entry});

  final MediaPreviewArchiveEntry entry;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final size = entry.isDirectory
        ? null
        : formatMediaFileSize(entry.sizeBytes);
    return Semantics(
      container: true,
      label: size == null ? entry.displayPath : '${entry.displayPath}, $size',
      excludeSemantics: true,
      child: Padding(
        padding: EdgeInsetsDirectional.fromSTEB(
          AppSpacing.l + entry.depth * _indentPerLevel,
          AppSpacing.xs,
          AppSpacing.l,
          AppSpacing.xs,
        ),
        child: Row(
          children: [
            Icon(
              entry.isDirectory ? AppIcons.folder : AppIcons.insertDriveFile,
              size: 16,
              color: chroma.textTertiary,
            ),
            const SizedBox(width: AppSpacing.s),
            Expanded(
              child: Text(
                entry.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppTypography.supporting.copyWith(
                  color: chroma.textPrimary,
                ),
              ),
            ),
            if (size != null) ...[
              const SizedBox(width: AppSpacing.s),
              Text(
                size,
                style: AppTypography.tagMono.copyWith(
                  color: chroma.textTertiary,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
