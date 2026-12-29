// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../l10n/app_localizations.dart';

/// The rule that opens the first message the reader has not seen yet.
///
/// Deliberately the same shape as the day separator — a hairline with a
/// centred caption — so the transcript keeps one vocabulary for "a break in
/// the reading", and only the accent tint says which break this is. It is
/// never a control: the reader dismisses it by sending or by leaving.
class HermesUnreadDivider extends StatelessWidget {
  const HermesUnreadDivider({super.key});

  /// Share of the row the caption may claim before it wraps.
  ///
  /// The day separator can leave its caption unbounded because "YESTERDAY" is
  /// short in every locale. "Unread messages" is not: at a large text scale,
  /// in a verbose locale, an unbounded caption pushes the two rules to zero
  /// width and overflows the row. Wrapping is the graceful end of that.
  static const double _captionShare = 0.7;

  @override
  Widget build(BuildContext context) {
    final label = AppLocalizations.of(context)!.hermesUnreadDivider;
    final accent = context.chroma.accentInk;
    // The rule is the quiet half of the pair: at full accent it reads as a
    // selected row rather than as a marker the eye can skim past.
    final rule = accent.withValues(alpha: 0.42);
    Widget hairline() => Expanded(
      child: SizedBox(height: 1, child: ColoredBox(color: rule)),
    );
    return Semantics(
      header: true,
      container: true,
      label: label,
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.only(top: 16, bottom: 8),
          child: LayoutBuilder(
            builder: (context, constraints) => Row(
              children: [
                hairline(),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: constraints.maxWidth * _captionShare,
                    ),
                    child: Text(
                      label.toUpperCase(),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        color: accent,
                        letterSpacing: 0.88,
                      ),
                    ),
                  ),
                ),
                hairline(),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
