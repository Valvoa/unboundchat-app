// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/shared/providers/ui_block_clock_provider.dart';
import 'package:unboundchat/shared/utils/guarded_action.dart';
import '../../../../../data/ui_blocks/event_calendar_handoff.dart';
import '../../../../../domain/ui_blocks/types/event/event.dart';
import '../../../../../domain/ui_blocks/types/event/event_time.dart';
import '../../../message_link_opener.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import '../dayplan/time_status.dart';

/// Shows device-local event dates and times with explicit conversion labels.
class UiEvent extends ConsumerStatefulWidget {
  const UiEvent({super.key, required this.block});
  final UiEventBlock block;
  @override
  ConsumerState<UiEvent> createState() => _UiEventState();
}

class _UiEventState extends ConsumerState<UiEvent> {
  bool _busy = false;
  Future<void> _share() async {
    final handoff = ref.read(eventCalendarHandoffProvider);
    final box = context.findRenderObject() as RenderBox;
    final origin = box.localToGlobal(Offset.zero) & box.size;
    await runGuardedAction<void>(
      context,
      event: LogEvents.chatAttachmentShareFailed,
      within: InteractionBudgets.longOperation,
      setBusy: (busy) {
        if (mounted) setState(() => _busy = busy);
      },
      failureMessage: (l10n) => l10n.failedToShare(l10n.unknownError),
      action: () => handoff.share(widget.block, origin: origin),
    );
  }

  String _timeLine(UiEventBlock block, String locale, DateTime now) {
    final start = block.startUtc.toLocal();
    final end = block.endUtc?.toLocal();
    final startZone = uiTimeZoneLabel(block.start);
    final startTime = DateFormat.Hm(locale).format(start);
    if (end == null) return '$startTime$startZone';
    final endZone = uiTimeZoneLabel(block.end!);
    final endTime = DateFormat.Hm(locale).format(end);
    if (start.year == end.year &&
        start.month == end.month &&
        start.day == end.day &&
        startZone == endZone) {
      return '$startTime–$endTime$endZone';
    }
    return '$startTime$startZone – ${uiTimeDate(end, now, locale)} $endTime$endZone';
  }

  @override
  Widget build(BuildContext context) =>
      UiBlockMinuteClock(builder: (context, now) => _build(context, now));

  Widget _build(BuildContext context, DateTime now) {
    final block = widget.block;
    final c = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    final locale = Localizations.localeOf(context).toString();
    final wall = block.allDay ? block.wallStart : block.startUtc.toLocal();
    final status = eventTimeState(block, now);
    final label = switch (status) {
      UiEventTimeState.current => l10n.uiTimeNow,
      UiEventTimeState.upcoming => uiTimeDuration(
        context,
        block.startUtc.difference(now),
      ),
      UiEventTimeState.ended => l10n.uiTimeEnded,
      UiEventTimeState.tomorrow => l10n.runtimeTasksTomorrow,
      null => null,
    };
    return UiBlockShell(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 58,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: AppRadius.rS,
                    border: Border.all(color: c.borderSubtle),
                  ),
                  child: Column(
                    children: [
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          vertical: AppSpacing.xs,
                        ),
                        color: c.accent,
                        child: Text(
                          DateFormat.MMM(locale).format(wall).toUpperCase(),
                          textAlign: TextAlign.center,
                          style: AppTypography.kicker.copyWith(
                            color: c.onAccent,
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.all(AppSpacing.xs),
                        child: Text(
                          DateFormat.d(locale).format(wall),
                          style: AppTypography.stubTitleSerif,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: UiBlockShell.horizontalInset),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(
                        block.title!,
                        style: AppTypography.controlLabel,
                      ),
                    ),
                    if (label != null)
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: AppSpacing.xs,
                        ),
                        child: UiTimePill(
                          label,
                          active: status == UiEventTimeState.current,
                        ),
                      ),
                    Text(
                      uiTimeDate(wall, now, locale),
                      style: AppTypography.supporting,
                    ),
                    if (!block.allDay)
                      Text(
                        _timeLine(block, locale, now),
                        style: AppTypography.supporting.copyWith(
                          color: c.textSecondary,
                        ),
                      ),
                    if (block.allDay &&
                        block.end != null &&
                        block.end!.substring(0, 10) !=
                            block.start.substring(0, 10))
                      Text(
                        '– ${uiTimeDate(DateTime.parse(block.end!.substring(0, 10)).subtract(const Duration(days: 1)), now, locale)}',
                        style: AppTypography.supporting,
                      ),
                    if (block.location != null)
                      Text(block.location!, style: AppTypography.supporting),
                  ],
                ),
              ),
            ],
          ),
          if (block.notes != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(top: AppSpacing.m),
              child: Text(block.notes!),
            ),
          const SizedBox(height: AppSpacing.m),
          Wrap(
            spacing: AppSpacing.s,
            runSpacing: AppSpacing.s,
            children: [
              FilledButton.icon(
                key: const ValueKey('event-calendar'),
                style: FilledButton.styleFrom(
                  backgroundColor: c.accent,
                  foregroundColor: c.onAccent,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(AppRadius.tile),
                  ),
                ),
                onPressed: _busy ? null : _share,
                icon: const Icon(Icons.calendar_month_outlined),
                label: Text(l10n.uiEventAddToCalendar),
              ),
              if (block.url != null)
                OutlinedButton.icon(
                  onPressed: () =>
                      openMessageLink(block.url!, context: context),
                  icon: const Icon(Icons.open_in_new),
                  label: Text(l10n.linkFallback),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

Widget buildUiBlock(UiBlockRenderArgs args) =>
    UiEvent(block: args.block as UiEventBlock);
