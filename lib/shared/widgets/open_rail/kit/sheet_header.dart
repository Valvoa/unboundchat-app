// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/typography.dart';
import '../../circular_icon_button.dart';

/// Open Rail sheet header (`.u-sheet-h` and `.u-sheet-sub`): a 17/600 title,
/// an optional header action, and an optional tertiary sub line.
///
/// On phones it sits directly under the sheet's grab zone; on desktop, where
/// the sheet becomes a dialog, it takes the dialog's 20 px top inset. It
/// draws no divider below itself.
class OpenRailSheetHeader extends StatelessWidget {
  /// Creates a header titled [title].
  const OpenRailSheetHeader({
    required this.title,
    this.subtitle,
    this.action,
    this.closeLabel,
    this.onClose,
    this.titleMaxLines = 2,
    super.key,
  });

  /// Sheet title, announced as a heading.
  final String title;

  /// Optional explanation under the title.
  final String? subtitle;

  /// Optional header action placed at the end of the title row.
  final Widget? action;

  /// Tooltip and spoken name of the close action; with [onClose] it adds a
  /// close icon button after [action].
  final String? closeLabel;

  /// Closes the sheet.
  final VoidCallback? onClose;

  /// Lines the title may wrap to before it ends in an ellipsis.
  final int titleMaxLines;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final close = onClose;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsetsDirectional.fromSTEB(
            20,
            PlatformUI.isDesktop ? 14 : 0,
            12,
            8,
          ),
          child: Row(
            children: [
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    title,
                    maxLines: titleMaxLines,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.sheetTitle.copyWith(
                      color: c.textPrimary,
                    ),
                  ),
                ),
              ),
              ?action,
              if (close != null)
                CircularIconButton(
                  icon: AppIcons.close,
                  tooltip: closeLabel,
                  onPressed: close,
                ),
            ],
          ),
        ),
        if (subtitle case final text?)
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(20, 0, 20, 8),
            child: Text(
              text,
              style: AppTypography.note.copyWith(
                fontSize: 13,
                height: 1.45,
                color: c.textTertiary,
              ),
            ),
          ),
      ],
    );
  }
}
