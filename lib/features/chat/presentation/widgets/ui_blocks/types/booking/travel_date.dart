// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../../domain/ui_blocks/types/booking/travel_fields.dart';

/// Keeps the supplied local clock, rather than moving a reservation to the
/// device timezone. Relative days follow the same device calendar as chat.
String travelDateLabel(
  BuildContext context,
  String source,
  DateTime now, {
  bool timeOnly = false,
  bool showOffset = true,
}) {
  final locale = Localizations.localeOf(context).toString();
  final l = AppLocalizations.of(context)!;
  final wall = travelWallTime(source);
  final day = DateTime.utc(wall.year, wall.month, wall.day);
  final today = DateTime.utc(now.year, now.month, now.day);
  final relative = switch (day.difference(today).inDays) {
    0 => l.today,
    1 => l.runtimeTasksTomorrow,
    _ => null,
  };
  final date =
      relative ??
      (wall.year == now.year
          ? DateFormat.MMMEd(locale).format(wall)
          : DateFormat.yMMMEd(locale).format(wall));
  if (source.length == 10) return date;
  final time = DateFormat.Hm(locale).format(wall);
  final label = timeOnly
      ? time
      : '$date${relative == null ? ' · ' : ', '}$time';
  final offset = travelOffsetMinutes(source);
  if (!showOffset || offset == now.timeZoneOffset.inMinutes) return label;
  final hours = offset.abs() ~/ 60;
  final minutes = offset.abs() % 60;
  final zone = offset == 0
      ? 'UTC'
      : 'UTC${offset < 0 ? '−' : '+'}$hours${minutes == 0 ? '' : ':${minutes.toString().padLeft(2, '0')}'}';
  return '$label $zone';
}

/// Normalizes Z and +00:00 so equivalent airport zones compare equally.
int travelOffsetMinutes(String source) {
  final offset = travelOffset(source);
  if (offset == 'Z' || offset.isEmpty) return 0;
  final minutes =
      int.parse(offset.substring(1, 3)) * 60 +
      int.parse(offset.substring(4, 6));
  return offset.startsWith('-') ? -minutes : minutes;
}
