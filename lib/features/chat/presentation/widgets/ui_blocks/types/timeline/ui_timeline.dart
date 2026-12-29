// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/providers/ui_block_clock_provider.dart';
import 'package:unboundchat/shared/widgets/async_value_view.dart';
import '../../../../../data/providers/ui_block_state_provider.dart';
import '../../../../../domain/ui_blocks/types/dayplan/dayplan_time.dart';
import '../../../../../domain/ui_blocks/types/timeline/timeline.dart';
import '../../../../../domain/ui_blocks/types/timeline/timeline_time.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import '../../ui_block_view.dart';
import '../dayplan/time_status.dart';

/// Dated events with a quiet connecting rail and square event marks.
class UiTimeline extends ConsumerWidget {
  const UiTimeline({super.key, required this.block, this.receivedAt});
  final UiTimelineBlock block;
  final DateTime? receivedAt;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Reuse the message-scoped read already used by undated dayplans. Keep
    // receipt plumbing inside this type so the generated registry stays intact.
    final messageId = context
        .findAncestorWidgetOfExactType<UiBlockView>()
        ?.messageId;
    if (receivedAt == null &&
        messageId != null &&
        block.items.any(
          (item) => dayplanItemStart(item.date, DateTime(2000)) != null,
        )) {
      return ref
          .watch(uiBlockStateProvider(messageId))
          .view(
            data: (message) => _clock(message?.createdAt),
            loading: () => _clock(null),
            event: uiBlockStateLoadFailedEvent,
            degradedInstead: () => _clock(null),
            degradedBecause:
                'timeline_stays_readable_without_verified_receive_time',
          );
    }
    return _clock(receivedAt);
  }

  Widget _clock(DateTime? receipt) => UiBlockMinuteClock(
    builder: (context, now) => _build(context, now, receipt),
  );

  Widget _build(BuildContext context, DateTime now, DateTime? receipt) {
    final states = timelineTimeStates(block, now, receivedAt: receipt);
    final l = AppLocalizations.of(context)!;
    return LayoutBuilder(
      builder: (context, constraints) => Column(
        children: [
          for (var i = 0; i < block.items.length; i++)
            MergeSemantics(
              child: Semantics(
                label: states?[i] == null
                    ? null
                    : l.uiTimeItemState(
                        [
                          block.items[i].title,
                          if (block.items[i].detail != null)
                            block.items[i].detail!,
                        ].join(', '),
                        _date(block.items[i].date, now, context),
                        _label(
                          context,
                          block.items[i],
                          states![i]!,
                          now,
                          spoken: true,
                        ),
                      ),
                excludeSemantics: states?[i] != null,
                child: IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        width: constraints.maxWidth * .25,
                        child: Text(
                          _date(block.items[i].date, now, context),
                          textAlign: TextAlign.end,
                          style: AppTypography.mono.copyWith(
                            color: states?[i] == UiTimeState.past
                                ? context.chroma.textTertiary
                                : context.chroma.textSecondary,
                          ),
                        ),
                      ),
                      const SizedBox(width: AppSpacing.m),
                      SizedBox(
                        width: AppSpacing.m,
                        child: Column(
                          children: [
                            const SizedBox(height: AppSpacing.xs),
                            ExcludeSemantics(
                              child: Container(
                                width: 9,
                                height: 9,
                                decoration: BoxDecoration(
                                  color: states?[i] == UiTimeState.past
                                      ? context.chroma.textTertiary
                                      : states != null && states[i] == null
                                      ? context.chroma.borderStrong
                                      : context.chroma.accent,
                                  borderRadius: BorderRadius.circular(
                                    AppRadius.xs / 2,
                                  ),
                                ),
                              ),
                            ),
                            if (i < block.items.length - 1)
                              Expanded(
                                child: VerticalDivider(
                                  width: 1,
                                  thickness: 1,
                                  color: context.chroma.borderStrong,
                                ),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: AppSpacing.m),
                      Expanded(
                        child: Padding(
                          padding: EdgeInsets.only(
                            bottom: i == block.items.length - 1
                                ? 0
                                : AppSpacing.l,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              UiTimeTitle(
                                title: block.items[i].title,
                                past: states?[i] == UiTimeState.past,
                                pill:
                                    states?[i] != null &&
                                        (timelineItemStart(
                                                  block.items[i].date,
                                                  now,
                                                ) !=
                                                null ||
                                            states?[i] == UiTimeState.current ||
                                            states?[i] == UiTimeState.next)
                                    ? UiTimePill(
                                        _label(
                                          context,
                                          block.items[i],
                                          states![i]!,
                                          now,
                                        ),
                                        active:
                                            states[i] == UiTimeState.current,
                                      )
                                    : null,
                              ),
                              if (block.items[i].detail != null) ...[
                                const SizedBox(height: AppSpacing.xs),
                                Text(
                                  block.items[i].detail!,
                                  style: AppTypography.optionDescription
                                      .copyWith(
                                        color: context.chroma.textTertiary,
                                      ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  String _label(
    BuildContext context,
    UiTimelineItem item,
    UiTimeState state,
    DateTime now, {
    bool spoken = false,
  }) {
    final l = AppLocalizations.of(context)!;
    final start = timelineItemStart(item.date, now);
    if (start != null) {
      if (state == UiTimeState.past) return l.uiTimeEnded;
      if (state == UiTimeState.current) return l.uiTimeNow;
      if (uiSameDay(start, now)) {
        return spoken
            ? l.uiTimeNextIn(
                uiTimeDuration(context, start.difference(now), spoken: true),
              )
            : uiTimeDuration(context, start.difference(now));
      }
      final local = now.toLocal();
      if (uiSameDay(start, DateTime(local.year, local.month, local.day + 1))) {
        return l.runtimeTasksTomorrow;
      }
    }
    return switch (state) {
      UiTimeState.past => l.runtimeTasksViewDone,
      UiTimeState.current => l.today,
      UiTimeState.next => l.uiTimeNext,
      UiTimeState.future => l.runtimeTasksViewUpcoming,
    };
  }

  String _date(String source, DateTime now, BuildContext context) {
    final locale = Localizations.localeOf(context).toString();
    final date = uiLocalDate(source);
    if (date != null) return uiTimeDate(date, now, locale);
    final start = timelineItemStart(source, now);
    if (start == null || !source.contains('T')) return source;
    return '${uiTimeDate(start, now, locale)} · ${DateFormat.Hm(locale).format(start)}${uiTimeZoneLabel(source)}';
  }
}

/// Registry entry for dated history, projects and trips.
Widget buildUiBlock(UiBlockRenderArgs args) => UiBlockShell(
  title: args.block.title,
  child: UiTimeline(block: args.block as UiTimelineBlock),
);
