// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:lucide_icons/lucide_icons.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../../domain/ui_blocks/types/score/score.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import '../news/ui_news.dart' show NewsStatusPill;

/// Compact scoreboard; all team labels wrap at large text sizes.
class UiScore extends StatelessWidget {
  const UiScore({super.key, required this.block});
  final UiScoreBlock block;
  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    final scheduled = block.status == UiScoreStatus.scheduled;
    final live = block.status == UiScoreStatus.live;
    final locale = Localizations.localeOf(context).toString();
    final start = block.start;
    final kickoff = start == null
        ? null
        // A date-only kickoff is a calendar day; never invent a midnight time.
        : start.length == 10
        ? DateFormat.yMMMd(locale).format(DateTime.parse(start))
        : DateFormat.yMMMd(
            locale,
          ).add_Hm().format(DateTime.parse(start).toLocal());
    final status = switch (block.status) {
      UiScoreStatus.scheduled => kickoff ?? l10n.uiScoreScheduled,
      UiScoreStatus.live =>
        '${l10n.uiScoreLive}${block.minute == null ? '' : ' · ${block.minute}′'}',
      UiScoreStatus.halftime => l10n.uiScoreHalftime,
      UiScoreStatus.final_ => l10n.uiScoreFinal,
      UiScoreStatus.postponed => l10n.uiScorePostponed,
      UiScoreStatus.cancelled => l10n.uiScoreCancelled,
    };
    return UiBlockShell(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (block.competition != null) ...[
            Text(
              block.competition!.toUpperCase(),
              style: AppTypography.kicker.copyWith(color: c.textTertiary),
            ),
            const SizedBox(height: AppSpacing.s),
          ],
          Align(
            child: NewsStatusPill(
              key: ValueKey('score-status-${block.status.code}'),
              label: status,
              danger: live,
              neutral: !live,
              dot: live,
            ),
          ),
          const SizedBox(height: AppSpacing.l),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: _team(block.home, scheduled)),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.s),
                child: Text(
                  scheduled || block.home.score == null ? 'vs' : '–',
                  style: AppTypography.statNumber.copyWith(
                    color: c.textTertiary,
                  ),
                ),
              ),
              Expanded(child: _team(block.away, scheduled)),
            ],
          ),
          if (!scheduled && kickoff != null) ...[
            const SizedBox(height: AppSpacing.s),
            Text(
              kickoff,
              textAlign: TextAlign.center,
              style: AppTypography.supporting.copyWith(color: c.textSecondary),
            ),
          ],
          if (block.venue != null) ...[
            const SizedBox(height: AppSpacing.s),
            Text(
              block.venue!,
              textAlign: TextAlign.center,
              style: AppTypography.supporting.copyWith(color: c.textSecondary),
            ),
          ],
          if (block.events.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.m),
            Divider(height: 1, color: c.borderSubtle),
            for (final event in block.events)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.s),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      event.minute,
                      style: AppTypography.metaMono.copyWith(
                        color: c.textSecondary,
                      ),
                    ),
                    const SizedBox(width: AppSpacing.s),
                    Expanded(
                      child: Semantics(
                        label:
                            '${event.side == UiScoreSide.home ? block.home.name : block.away.name}: ${event.text}',
                        child: Text(
                          event.text,
                          textAlign: event.side == UiScoreSide.home
                              ? TextAlign.start
                              : TextAlign.end,
                          style: AppTypography.supporting,
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.s),
                    Icon(
                      switch (event.kind) {
                        UiScoreKind.goal => LucideIcons.goal,
                        UiScoreKind.card => LucideIcons.rectangleVertical,
                        UiScoreKind.sub => LucideIcons.arrowLeftRight,
                        UiScoreKind.other => LucideIcons.circleDot,
                      },
                      size: AppSpacing.l,
                      color: c.textSecondary,
                    ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _team(UiScoreTeam team, bool scheduled) => Column(
    children: [
      if (!scheduled && team.score != null)
        Text('${team.score}', style: AppTypography.statNumber),
      const SizedBox(height: AppSpacing.s),
      Text(
        team.name,
        textAlign: TextAlign.center,
        style: AppTypography.controlLabel,
      ),
    ],
  );
}

Widget buildUiBlock(UiBlockRenderArgs args) =>
    UiScore(block: args.block as UiScoreBlock);
