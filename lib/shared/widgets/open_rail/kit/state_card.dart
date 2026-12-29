// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../open_corner.dart';

/// Accent family for a compact status card.
enum StateCardTone { acc, ok, warn, danger }

/// Open-corner status summary used by connection and approval flows.
class StateCard extends StatelessWidget {
  const StateCard({
    required this.icon,
    required this.tone,
    required this.title,
    this.subtitle,
    this.trailing,
    this.margin = const EdgeInsetsDirectional.fromSTEB(16, 16, 16, 0),
    super.key,
  });

  final IconData icon;
  final StateCardTone tone;
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final color = switch (tone) {
      StateCardTone.acc => c.accentInk,
      StateCardTone.ok => c.success,
      StateCardTone.warn => c.warning,
      StateCardTone.danger => c.danger,
    };
    final container = switch (tone) {
      StateCardTone.acc => c.accentContainer,
      StateCardTone.ok => c.successContainer,
      StateCardTone.warn => c.warningContainer,
      StateCardTone.danger => c.dangerContainer,
    };
    return Padding(
      padding: margin,
      child: OpenCornerBox(
        radius: AppRadius.m,
        background: c.surface,
        padding: const EdgeInsetsDirectional.symmetric(
          horizontal: 16,
          vertical: 14,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                color: container,
                borderRadius: BorderRadius.circular(AppRadius.button),
              ),
              child: SizedBox.square(
                dimension: 40,
                child: Icon(icon, color: color, size: 20),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              flex: 3,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: AppTypography.rowTitle.copyWith(
                      color: c.textPrimary,
                    ),
                  ),
                  if (subtitle case final text?) ...[
                    const SizedBox(height: 2),
                    Text(
                      text,
                      style: AppTypography.supporting.copyWith(
                        color: c.textTertiary,
                        fontSize: 12,
                        height: 1.4,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (trailing case final t?)
              Flexible(
                child: Align(
                  alignment: AlignmentDirectional.centerEnd,
                  widthFactor: 1,
                  child: t,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
