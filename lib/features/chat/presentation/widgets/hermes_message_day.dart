// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../l10n/app_localizations.dart';
import '../providers/chat_providers.dart'
    show chatClockProvider, chatMinuteTicksProvider;

enum _Label { today, yesterday, weekday, date }

_Label _label(DateTime date, DateTime now) {
  final today = DateUtils.dateOnly(now);
  final day = DateUtils.dateOnly(date);
  if (day == today) return _Label.today;
  final yesterday = DateTime(today.year, today.month, today.day - 1);
  if (day == yesterday) return _Label.yesterday;
  // Keep the message's local time of day across offset changes.
  final local = date.toLocal();
  final cutoff = local.copyWith(day: local.day + 7);
  return now.isBefore(cutoff) ? _Label.weekday : _Label.date;
}

final _dayLabel = NotifierProvider.autoDispose
    .family<_DayLabel, _Label, DateTime>(_DayLabel.new);

class _DayLabel extends Notifier<_Label> {
  _DayLabel(this.date);

  final DateTime date;

  @override
  _Label build() {
    // A covered list can leave the cached minute behind the wall clock.
    final initial = _label(date, ref.read(chatClockProvider)());
    final subscription = ref.watch(chatMinuteTicksProvider).listen((now) {
      final next = _label(date, now);
      if (next != state) state = next;
    });
    ref.onDispose(() => unawaited(subscription.cancel()));
    return initial;
  }
}

/// The normal chat day marker, kept inside an existing history item.
class HermesMessageDay extends ConsumerWidget {
  const HermesMessageDay({super.key, required this.date});
  final DateTime date;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final locale = Localizations.localeOf(context).toString();
    final label = switch (ref.watch(_dayLabel(date))) {
      _Label.today => l10n.today,
      _Label.yesterday => l10n.yesterday,
      _Label.weekday => DateFormat.EEEE(locale).format(date),
      _Label.date => DateFormat.yMMMd(locale).format(date),
    };
    return Padding(
      padding: const EdgeInsets.only(top: 16, bottom: 8),
      child: Row(
        children: [
          Expanded(
            child: SizedBox(
              height: 1,
              child: ColoredBox(color: context.chroma.borderSubtle),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Text(
              label.toUpperCase(),
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w500,
                letterSpacing: 0.88,
                color: context.chroma.textTertiary,
              ),
            ),
          ),
          Expanded(
            child: SizedBox(
              height: 1,
              child: ColoredBox(color: context.chroma.borderSubtle),
            ),
          ),
        ],
      ),
    );
  }
}
