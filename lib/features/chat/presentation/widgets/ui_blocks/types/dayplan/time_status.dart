// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

/// Current-year dates are short, while other years remain unambiguous.
String uiTimeDate(DateTime date, DateTime now, String locale) =>
    (date.year == now.toLocal().year
            ? DateFormat.MMMd(locale)
            : DateFormat.yMMMd(locale))
        .format(date);

/// A converted clock labels the device offset, so it describes the shown time.
/// Match offsets at the event instant rather than today's daylight-saving time.
String uiTimeZoneLabel(String source, {Duration? deviceOffset}) {
  final instant = DateTime.parse(source);
  final localOffset = deviceOffset ?? instant.toLocal().timeZoneOffset;
  final match = RegExp(r'([+-])(\d{2}):(\d{2})$').firstMatch(source);
  final sourceMinutes = match == null
      ? 0
      : (int.parse(match[2]!) * 60 + int.parse(match[3]!)) *
            (match[1] == '-' ? -1 : 1);
  if (sourceMinutes == localOffset.inMinutes) return '';
  final minutes = localOffset.inMinutes.abs();
  if (minutes == 0) return ' UTC';
  final sign = localOffset.isNegative ? '-' : '+';
  final rest = minutes % 60;
  return ' UTC$sign${minutes ~/ 60}${rest == 0 ? '' : ':${rest.toString().padLeft(2, '0')}'}';
}

/// Titles lead; a status shares their line only when enough room remains.
class UiTimeTitle extends StatelessWidget {
  const UiTimeTitle({
    super.key,
    required this.title,
    this.pill,
    this.past = false,
    this.excludeTitleSemantics = false,
  });
  final String title;
  final Widget? pill;
  final bool past;
  final bool excludeTitleSemantics;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: AppSpacing.s,
    runSpacing: AppSpacing.xs,
    children: [
      ExcludeSemantics(
        excluding: excludeTitleSemantics,
        child: Text(
          title,
          style: AppTypography.rowTitle.copyWith(
            color: past
                ? context.chroma.textTertiary
                : context.chroma.textPrimary,
          ),
        ),
      ),
      ?pill,
    ],
  );
}

/// Relative lengths use localized units, plurals and digits, rather than a time
/// of day (which wraps at 24 hours). Round up so future never reads zero minutes.
String uiTimeDuration(
  BuildContext context,
  Duration gap, {
  bool spoken = false,
}) {
  final l = AppLocalizations.of(context)!;
  final locale = Localizations.localeOf(context).toString();
  final minutes = (gap.inMicroseconds / Duration.microsecondsPerMinute)
      .ceil()
      .clamp(1, 1 << 30);
  final hours = minutes ~/ 60;
  final rest = minutes % 60;
  final number = NumberFormat.decimalPattern(locale);
  if (!spoken) {
    if (hours == 0) return l.uiTimeInMinutes(number.format(rest));
    if (rest == 0) return l.uiTimeInHours(number.format(hours));
    return l.uiTimeInHoursMinutes(number.format(hours), number.format(rest));
  }
  return [
    if (hours > 0) l.uiTimeHours(hours),
    if (rest > 0 || hours == 0) l.uiTimeFutureMinutes(rest),
  ].join(' ');
}

/// A quiet status label that wraps with large text or long translations.
class UiTimePill extends StatelessWidget {
  const UiTimePill(this.label, {super.key, this.active = false});
  final String label;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: active ? c.accentContainer : c.surfaceRaised,
        border: Border.all(color: active ? c.accentBorder : c.borderSubtle),
        borderRadius: AppRadius.rPill,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.s,
          vertical: AppSpacing.xs,
        ),
        child: Text(
          label,
          style: AppTypography.supporting.copyWith(
            color: active ? c.accentInk : c.textSecondary,
          ),
        ),
      ),
    );
  }
}
