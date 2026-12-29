// SPDX-License-Identifier: MIT
import 'package:intl/intl.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/database/database.dart';
import '../../../../services/agent/runtime/schedule/schedule_parser.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';

String formatAgentScheduleRule(
  AgentScheduleJob job,
  AppLocalizations l10n,
  String locale,
) {
  try {
    final parsed = parseSchedule(
      job.scheduleExpr,
      timeZone: job.timeZone,
      now: DateTime.now(),
    );
    if (parsed.kind == 'once') {
      return '${l10n.agentScheduleOnce} · ${DateFormat.yMMMd(locale).add_jm().format(parsed.onceAt!.toLocal())}';
    }
    if (parsed.kind == 'interval') {
      final minutes = parsed.interval!.inMinutes;
      return minutes % 60 == 0
          ? l10n.agentScheduleEveryHours(minutes ~/ 60)
          : l10n.unknown;
    }
    final cron = parsed.cron!;
    final match = RegExp(
      r'^(\d{1,2}) (\d{1,2}) \* \* (\*|1-5|[0-6](?:,[0-6])*)$',
    ).firstMatch(cron);
    if (match == null) {
      return parsed.kind == 'cron' ? job.scheduleExpr : l10n.unknown;
    }
    final time = DateFormat.jm(locale).format(
      DateTime(
        2000,
        1,
        1,
        int.parse(match.group(2)!),
        int.parse(match.group(1)!),
      ),
    );
    final days = match.group(3)!;
    if (days == '*') return '${l10n.daily} · $time';
    if (days == '1-5' || days == '1,2,3,4,5') {
      return '${l10n.agentScheduleWeekdays} · $time';
    }
    final weekdays = days
        .split(',')
        .map((day) {
          // January 2, 2000 was Sunday, matching cron's day zero.
          return DateFormat.E(
            locale,
          ).format(DateTime(2000, 1, 2 + int.parse(day)));
        })
        .join(', ');
    return '$weekdays · $time';
  } on FormatException catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.agentRuntimeScheduleRuleDegraded,
      error: error,
      stackTrace: stackTrace,
    );
    return l10n.unknown;
  }
}
