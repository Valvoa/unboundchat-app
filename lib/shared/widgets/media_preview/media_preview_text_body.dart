// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/platform_ui.dart';
import '../../../core/config/spacing.dart';
import '../../../core/config/typography.dart';
import 'media_preview_text.dart';

/// Width one monospace character is assumed to take, as a share of the font
/// size. JetBrains Mono's advance is 0.6 em; the body only needs it to size
/// the horizontal scroll extent, so an approximation is enough.
const double _monospaceAdvanceRatio = 0.6;

/// Font size every text-like preview body is laid out at.
const double mediaPreviewTextFontSize = 13;

/// One decoded text file, built one row at a time.
///
/// Neutral presentation: it takes rows and nothing else, so it has no idea
/// whether the bytes came from a vault, a download or a test fixture.
///
/// [wrap] is the difference between prose and everything else. Plain text is
/// line-wrapped to the viewport; code, JSON and CSV keep their columns and
/// scroll sideways instead, because a wrapped CSV row is unreadable.
class MediaPreviewTextBody extends StatelessWidget {
  const MediaPreviewTextBody({
    super.key,
    required this.document,
    this.wrap = false,
  });

  final MediaPreviewTextDocument document;
  final bool wrap;

  @override
  Widget build(BuildContext context) {
    final style = AppTypography.mono.copyWith(
      fontSize: mediaPreviewTextFontSize,
      height: 1.5,
      color: context.chroma.textPrimary,
    );
    // Touch selection must not keep geometry for rows the lazy list disposes.
    // Desktop retains selection across rows; mobile selects one live row.
    final list = ListView.builder(
      key: const ValueKey('media-preview-text-rows'),
      padding: const EdgeInsets.all(AppSpacing.m),
      itemCount: document.rows.length,
      itemBuilder: (context, index) {
        final row = Text(
          document.rows[index],
          style: style,
          softWrap: wrap,
          overflow: wrap ? TextOverflow.clip : TextOverflow.visible,
        );
        return PlatformUI.isDesktop ? row : SelectionArea(child: row);
      },
    );
    if (wrap) return _desktopSelection(list);

    final scale = MediaQuery.textScalerOf(context);
    final width =
        document.longestRowLength *
            scale.scale(mediaPreviewTextFontSize) *
            _monospaceAdvanceRatio +
        AppSpacing.m * 2;
    return _desktopSelection(
      LayoutBuilder(
        builder: (context, constraints) => SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: SizedBox(
            width: width < constraints.maxWidth ? constraints.maxWidth : width,
            child: list,
          ),
        ),
      ),
    );
  }
}

Widget _desktopSelection(Widget child) =>
    PlatformUI.isDesktop ? SelectionArea(child: child) : child;
