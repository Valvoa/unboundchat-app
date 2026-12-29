// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons/lucide_icons.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/providers/ui_block_clock_provider.dart';
import '../../../../../domain/ui_blocks/types/dayplan/dayplan.dart';
import '../../../../../domain/ui_blocks/types/dayplan/dayplan_time.dart';
import '../../maps_launch.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import '../place/ui_place.dart';
import 'time_status.dart';

/// A vertical schedule with dashed travel pills and inline map actions.
class UiDayplan extends StatelessWidget {
  const UiDayplan({
    super.key,
    required this.block,
    this.enabled = true,
    this.receivedAt,
  });
  final UiDayplanBlock block;
  final bool enabled;
  final DateTime? receivedAt;
  @override
  Widget build(BuildContext context) =>
      UiBlockMinuteClock(builder: (context, now) => _build(context, now));

  Widget _build(BuildContext context, DateTime now) {
    final states = dayplanTimeStates(block, now, receivedAt: receivedAt);
    final l = AppLocalizations.of(context)!;
    final timeWidth = states == null
        ? 46.0
        : MediaQuery.textScalerOf(context).scale(46) +
              (block.items.any((item) => item.time.trim().length > 5)
                  ? AppSpacing.xl
                  : 0);
    return UiBlockShell(
      title: block.title,
      kicker: block.duration,
      child: Column(
        children: [
          for (var i = 0; i < block.items.length; i++) ...[
            Semantics(
              // Inline map links own changing tap nodes while busy. Keep
              // those nodes separate from the stop's spoken state label.
              container: states?[i] != null,
              explicitChildNodes: states?[i] != null,
              label: switch (states?[i]) {
                UiTimeState.past => l.uiTimeItemState(
                  block.items[i].title,
                  block.items[i].time,
                  l.runtimeTasksViewDone,
                ),
                UiTimeState.current => l.uiTimeItemState(
                  block.items[i].title,
                  block.items[i].time,
                  l.uiTimeNow,
                ),
                UiTimeState.next => l.uiTimeItemState(
                  block.items[i].title,
                  block.items[i].time,
                  l.uiTimeNextIn(
                    uiTimeDuration(
                      context,
                      dayplanItemStart(
                        block.items[i].time,
                        now,
                      )!.difference(now),
                      spoken: true,
                    ),
                  ),
                ),
                UiTimeState.future => l.uiTimeItemState(
                  block.items[i].title,
                  block.items[i].time,
                  l.runtimeTasksViewUpcoming,
                ),
                _ => null,
              },
              child: _timeline(
                context,
                timeWidth: timeWidth,
                state: states?[i],
                live: states != null,
                time: block.items[i].time,
                dot: true,
                last: i == block.items.length - 1,
                child: Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.m),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      UiTimeTitle(
                        title: block.items[i].title,
                        past: states?[i] == UiTimeState.past,
                        excludeTitleSemantics: states?[i] != null,
                        pill:
                            states?[i] == UiTimeState.current ||
                                states?[i] == UiTimeState.next
                            ? ExcludeSemantics(
                                child: UiTimePill(
                                  states![i] == UiTimeState.current
                                      ? l.uiTimeNow
                                      : '${l.uiTimeNext} · ${uiTimeDuration(context, dayplanItemStart(block.items[i].time, now)!.difference(now))}',
                                  active: states[i] == UiTimeState.current,
                                ),
                              )
                            : null,
                      ),
                      _DayplanMeta(
                        item: block.items[i],
                        enabled: enabled,
                        past: states?[i] == UiTimeState.past,
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (i < block.legs.length)
              if (block.legs[i] case final leg?)
                _timeline(
                  context,
                  timeWidth: timeWidth,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: AppSpacing.m),
                    child: Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: CustomPaint(
                        painter: _DashedPill(
                          _pastLeg(states, i)
                              ? context.chroma.borderSubtle
                              : context.chroma.borderStrong,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.m,
                            vertical: AppSpacing.xs,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                switch (leg.mode) {
                                  UiTravelMode.walk => LucideIcons.footprints,
                                  UiTravelMode.car => LucideIcons.car,
                                  UiTravelMode.bus => LucideIcons.bus,
                                  UiTravelMode.train => LucideIcons.train,
                                  UiTravelMode.boat => LucideIcons.ship,
                                  UiTravelMode.bike => LucideIcons.bike,
                                },
                                size: 14,
                                color: _pastLeg(states, i)
                                    ? context.chroma.textTertiary
                                    : null,
                                semanticLabel: _modeLabel(context, leg.mode),
                              ),
                              const SizedBox(width: AppSpacing.s),
                              Flexible(
                                child: Text(
                                  '${leg.duration}${leg.note == null ? '' : ' · ${leg.note}'}',
                                  style: AppTypography.mono.copyWith(
                                    color: _pastLeg(states, i)
                                        ? context.chroma.textTertiary
                                        : context.chroma.textSecondary,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
          ],
        ],
      ),
    );
  }

  bool _pastLeg(List<UiTimeState?>? states, int index) =>
      states != null &&
      index + 1 < states.length &&
      states[index] == UiTimeState.past &&
      states[index + 1] == UiTimeState.past;

  String _modeLabel(BuildContext context, UiTravelMode mode) {
    final l = AppLocalizations.of(context)!;
    return switch (mode) {
      UiTravelMode.walk => l.travelWalk,
      UiTravelMode.car => l.travelCar,
      UiTravelMode.bus => l.travelBus,
      UiTravelMode.train => l.travelTrain,
      UiTravelMode.boat => l.travelBoat,
      UiTravelMode.bike => l.travelBike,
    };
  }

  Widget _timeline(
    BuildContext context, {
    String time = '',
    double timeWidth = 46,
    UiTimeState? state,
    bool live = false,
    bool dot = false,
    bool last = false,
    required Widget child,
  }) => IntrinsicHeight(
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          width: timeWidth,
          child: ExcludeSemantics(
            excluding: state != null,
            child: Text(
              time,
              textAlign: TextAlign.end,
              style: AppTypography.mono.copyWith(
                color: state == UiTimeState.past
                    ? context.chroma.textTertiary
                    : context.chroma.textSecondary,
              ),
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.s),
        SizedBox(
          width: 14,
          child: Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.topCenter,
            children: [
              if (!last)
                Positioned.fill(
                  child: Center(
                    child: Container(
                      width: 1.5,
                      color: context.chroma.borderStrong,
                    ),
                  ),
                ),
              if (dot)
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.xs),
                  child: Container(
                    width: 9,
                    height: 9,
                    decoration: BoxDecoration(
                      color: state == UiTimeState.past
                          ? context.chroma.surface
                          : live && state == null
                          ? context.chroma.borderStrong
                          : context.chroma.accent,
                      border: state == UiTimeState.past
                          ? Border.all(color: context.chroma.textTertiary)
                          : null,
                      boxShadow: state == UiTimeState.current
                          ? [
                              BoxShadow(
                                color: context.chroma.accentContainer,
                                spreadRadius: AppSpacing.xs,
                                blurRadius: AppSpacing.xs,
                              ),
                            ]
                          : null,
                      shape: state == UiTimeState.current
                          ? BoxShape.circle
                          : BoxShape.rectangle,
                      borderRadius: state == UiTimeState.current
                          ? null
                          : AppRadius.rXS,
                    ),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(width: AppSpacing.s),
        Expanded(child: child),
      ],
    ),
  );
}

// Keep the map label in the paragraph: a button's touch padding would make
// wrapped metadata taller. Each stop owns its recognizer and in-flight guard.
class _DayplanMeta extends StatefulWidget {
  const _DayplanMeta({
    required this.item,
    required this.enabled,
    this.past = false,
  });
  final bool past;
  final UiDayplanItem item;
  final bool enabled;

  @override
  State<_DayplanMeta> createState() => _DayplanMetaState();
}

class _DayplanMetaState extends State<_DayplanMeta> {
  late final _map = TapGestureRecognizer()..onTap = _openMap;
  bool _busy = false;

  Future<void> _openMap() async {
    final place = widget.item.place;
    if (!widget.enabled || _busy || place == null) return;
    setState(() => _busy = true);
    try {
      await openPlaceAction(
        context,
        () =>
            launchPlaceMap(place, platform: defaultTargetPlatform, web: kIsWeb),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _map.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final parts = [
      if (item.detail != null) item.detail!,
      if (item.place != null) item.place!.name,
      if (item.cost != null) item.cost!,
    ];
    if (parts.isEmpty) return const SizedBox.shrink();
    final c = context.chroma;
    final style = AppTypography.supporting.copyWith(
      color: widget.past ? c.textTertiary : c.textSecondary,
    );
    if (item.place == null) return Text(parts.join(' · '), style: style);
    final active = widget.enabled && !_busy;
    final ink = widget.past
        ? c.textTertiary
        : active
        ? c.accentInk
        : c.textDisabled;
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(text: parts.join(' · ')),
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: ExcludeSemantics(
              child: Padding(
                padding: const EdgeInsetsDirectional.only(start: AppSpacing.xs),
                child: Icon(LucideIcons.map, size: 14, color: ink),
              ),
            ),
          ),
          const TextSpan(text: '\u00a0'),
          TextSpan(
            text: AppLocalizations.of(context)!.travelMap,
            style: style.copyWith(color: ink, fontWeight: FontWeight.w500),
            recognizer: active ? _map : null,
            mouseCursor: active ? SystemMouseCursors.click : MouseCursor.defer,
          ),
        ],
      ),
      style: style,
    );
  }
}

class _DashedPill extends CustomPainter {
  const _DashedPill(this.color);
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()..addRRect(AppRadius.rPill.toRRect(Offset.zero & size));
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    for (final metric in path.computeMetrics()) {
      for (double start = 0; start < metric.length; start += AppSpacing.s) {
        canvas.drawPath(
          metric.extractPath(start, start + AppSpacing.xs),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_DashedPill oldDelegate) => oldDelegate.color != color;
}

Widget buildUiBlock(UiBlockRenderArgs args) =>
    UiDayplan(block: args.block as UiDayplanBlock, enabled: args.enabled);
