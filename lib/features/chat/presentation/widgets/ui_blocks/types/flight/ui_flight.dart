// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../providers/chat_providers.dart' show chatNowProvider;
import 'package:lucide_icons/lucide_icons.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../../domain/ui_blocks/types/flight/flight.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import '../booking/travel_parts.dart';
import '../booking/travel_date.dart';

/// A flight leg, with source-local clocks and a route that stacks at large text.
class UiFlight extends ConsumerWidget {
  const UiFlight({super.key, required this.block});
  final UiFlightBlock block;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context)!;
    final now = ref.watch(chatNowProvider);
    final offsets = [
      block.from.scheduled,
      block.from.actual,
      block.to.scheduled,
      block.to.actual,
    ].whereType<String>().map(travelOffsetMinutes).toSet();
    final showOffset = offsets.length > 1;
    final dates = [
      block.from.scheduled,
      block.from.actual,
      block.to.scheduled,
      block.to.actual,
    ].whereType<String>().map((value) => value.substring(0, 10)).toSet();
    Widget airport(UiFlightAirport airport) => _Airport(
      airport: airport,
      now: now,
      showOffset: showOffset,
      showDate: dates.length > 1,
    );
    final flightName = [
      block.airline,
      block.number,
    ].whereType<String>().join(' · ');
    return UiBlockShell(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: AppSpacing.s,
            runSpacing: AppSpacing.s,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (flightName.isNotEmpty)
                Semantics(
                  header: true,
                  child: Text(flightName, style: AppTypography.rowTitle),
                ),
              travelStatus(context, block.status.name),
            ],
          ),
          if (block.date != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(top: AppSpacing.xs),
              child: Text(
                travelDateLabel(context, block.date!, now),
                style: AppTypography.supporting,
              ),
            ),
          const SizedBox(height: AppSpacing.m),
          LayoutBuilder(
            builder: (context, size) {
              final stacked =
                  size.maxWidth / MediaQuery.textScalerOf(context).scale(1) <
                  300;
              final route = Row(
                children: [
                  Expanded(child: Divider(color: context.chroma.borderStrong)),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.s,
                    ),
                    child: ExcludeSemantics(
                      child: Icon(
                        LucideIcons.plane,
                        size: 20,
                        color: context.chroma.textTertiary,
                      ),
                    ),
                  ),
                  Expanded(child: Divider(color: context.chroma.borderStrong)),
                ],
              );
              if (stacked) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [airport(block.from), route, airport(block.to)],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(flex: 3, child: airport(block.from)),
                  Expanded(
                    flex: 2,
                    child: Padding(
                      padding: const EdgeInsetsDirectional.only(
                        top: AppSpacing.m,
                      ),
                      child: route,
                    ),
                  ),
                  Expanded(flex: 3, child: airport(block.to)),
                ],
              );
            },
          ),
          if (block.seat != null || block.baggage != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(top: AppSpacing.m),
              child: Wrap(
                spacing: AppSpacing.s,
                runSpacing: AppSpacing.s,
                children: [
                  if (block.seat != null)
                    Text(
                      '${l.paperworkSeat} ${block.seat}',
                      style: AppTypography.supporting,
                    ),
                  if (block.baggage != null)
                    Text(
                      '${l.paperworkBelt} ${block.baggage}',
                      style: AppTypography.supporting,
                    ),
                ],
              ),
            ),
          if (block.duration != null || block.aircraft != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(top: AppSpacing.s),
              child: Text(
                [
                  block.duration,
                  block.aircraft,
                ].whereType<String>().join(' · '),
                style: AppTypography.supporting.copyWith(
                  color: context.chroma.textSecondary,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _Airport extends StatelessWidget {
  const _Airport({
    required this.airport,
    required this.now,
    required this.showOffset,
    required this.showDate,
  });
  final UiFlightAirport airport;
  final DateTime now;
  final bool showOffset, showDate;
  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    String time(String value) => travelDateLabel(
      context,
      value,
      now,
      timeOnly: !showDate,
      showOffset: showOffset,
    );

    final scheduled = airport.scheduled;
    final actual = airport.actual;
    final changed =
        scheduled != null &&
        actual != null &&
        DateTime.parse(scheduled) != DateTime.parse(actual);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          airport.code,
          textDirection: TextDirection.ltr,
          style: AppTypography.statNumber.copyWith(fontFamily: 'JetBrainsMono'),
        ),
        if (airport.city != null)
          Text(airport.city!, style: AppTypography.supporting),
        Wrap(
          spacing: AppSpacing.s,
          runSpacing: AppSpacing.xs,
          children: [
            if (scheduled != null)
              Text(
                time(scheduled),
                style: AppTypography.mono.copyWith(
                  color: context.chroma.textSecondary,
                  decoration: changed ? TextDecoration.lineThrough : null,
                ),
              ),
            if (actual != null && (changed || scheduled == null))
              Text(
                time(actual),
                style: AppTypography.mono.copyWith(
                  color: changed
                      ? context.chroma.warning
                      : context.chroma.textPrimary,
                ),
              ),
          ],
        ),
        if (airport.terminal != null || airport.gate != null)
          Padding(
            padding: const EdgeInsetsDirectional.only(top: AppSpacing.s),
            child: Semantics(
              label: [
                if (airport.terminal != null)
                  '${l.paperworkTerminal} ${airport.terminal}',
                if (airport.gate != null) '${l.paperworkGate} ${airport.gate}',
              ].join(' · '),
              excludeSemantics: true,
              child: Text(
                [
                  if (airport.terminal != null) 'T${airport.terminal}',
                  if (airport.gate != null)
                    '${l.paperworkGate} ${airport.gate}',
                ].join(' · '),
                style: AppTypography.supporting.copyWith(
                  color: context.chroma.textSecondary,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

Widget buildUiBlock(UiBlockRenderArgs args) =>
    UiFlight(block: args.block as UiFlightBlock);
