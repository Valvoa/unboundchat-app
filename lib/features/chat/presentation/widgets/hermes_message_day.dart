// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../l10n/app_localizations.dart';
import '../providers/chat_providers.dart' show chatNowProvider;

/// The normal chat day marker, kept inside an existing history item.
class HermesMessageDay extends ConsumerWidget {
  const HermesMessageDay({super.key, required this.date});
  final DateTime date;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final now = ref.watch(chatNowProvider);
    final today = DateUtils.dateOnly(now);
    final day = DateUtils.dateOnly(date);
    final l10n = AppLocalizations.of(context)!;
    final locale = Localizations.localeOf(context).toString();
    final label = day == today
        ? l10n.today
        : day == today.subtract(const Duration(days: 1))
        ? l10n.yesterday
        : now.difference(date).inDays < 7
        ? DateFormat.EEEE(locale).format(date)
        : DateFormat.yMMMd(locale).format(date);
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
