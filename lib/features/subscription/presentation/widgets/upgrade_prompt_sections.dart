// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../data/providers/server_alert_providers.dart'
    show cloudPlansLiveProvider;

/// Cloud limits as sold. The relay enforces the same numbers from grants.
abstract final class CloudPlanTable {
  static const freeHistoryDays = 7;
  static const paidHistoryYears = 1;
  static const freeStorageMb = 256;
  static const paidStorageGb = 50;
  static const freeDevices = 2;
  static const paidDevices = 10;
  static const freeServers = 1;
  static const paidServers = 5;
}

/// Free next to Pro, row by row: what changes when you pay.
///
/// [proOnly] drops the Free column for people who already have Pro.
class PlanComparisonTable extends ConsumerWidget {
  const PlanComparisonTable({super.key, this.proOnly = false});

  final bool proOnly;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.chroma;
    final l = AppLocalizations.of(context)!;
    final numbers = NumberFormat.decimalPattern(
      Localizations.localeOf(context).toString(),
    );
    String n(int value) => numbers.format(value);
    final rows = <(String, String?, String?)>[
      (
        l.planRowHistory,
        l.planDays(CloudPlanTable.freeHistoryDays),
        l.planYears(CloudPlanTable.paidHistoryYears),
      ),
      (
        l.planRowStorage,
        l.planMegabytes(n(CloudPlanTable.freeStorageMb)),
        l.planGigabytes(n(CloudPlanTable.paidStorageGb)),
      ),
      (
        l.planRowDevices,
        n(CloudPlanTable.freeDevices),
        n(CloudPlanTable.paidDevices),
      ),
      (
        l.planRowServers,
        n(CloudPlanTable.freeServers),
        n(CloudPlanTable.paidServers),
      ),
      if (ref.watch(cloudPlansLiveProvider)) (l.planRowAlerts, null, ''),
      (l.premiumFeatureCloudSync, null, ''),
    ];
    Widget value(String? text, {required bool pro}) => switch (text) {
      null => Text(
        '—',
        textAlign: TextAlign.end,
        style: AppTypography.supporting.copyWith(color: c.textTertiary),
      ),
      '' => Align(
        alignment: AlignmentDirectional.centerEnd,
        child: Icon(AppIcons.check, size: 16, color: c.accentInk),
      ),
      final text => Text(
        text,
        textAlign: TextAlign.end,
        style: pro
            ? AppTypography.rowTitle.copyWith(color: c.accentInk)
            : AppTypography.supporting.copyWith(color: c.textSecondary),
      ),
    };
    const kicker = AppTypography.kicker;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
      child: Container(
        key: const ValueKey('plan-comparison'),
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: AppRadius.rM,
          border: Border.all(color: c.borderSubtle),
        ),
        child: Column(
          children: [
            if (!proOnly)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.l,
                  AppSpacing.m,
                  AppSpacing.l,
                  AppSpacing.s,
                ),
                child: Row(
                  children: [
                    const Spacer(),
                    SizedBox(
                      width: 72,
                      child: Text(
                        l.planColumnFree.toUpperCase(),
                        textAlign: TextAlign.end,
                        style: kicker.copyWith(color: c.textTertiary),
                      ),
                    ),
                    SizedBox(
                      width: 92,
                      child: Text(
                        l.planColumnPro.toUpperCase(),
                        textAlign: TextAlign.end,
                        style: kicker.copyWith(color: c.accentInk),
                      ),
                    ),
                  ],
                ),
              ),
            for (final (i, (label, free, pro)) in rows.indexed)
              DecoratedBox(
                decoration: BoxDecoration(
                  border: i == 0 && proOnly
                      ? null
                      : Border(top: BorderSide(color: c.borderSubtle)),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.l,
                    vertical: AppSpacing.m,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          label,
                          style: AppTypography.rowTitle.copyWith(
                            color: c.textPrimary,
                          ),
                        ),
                      ),
                      if (!proOnly)
                        SizedBox(width: 72, child: value(free, pro: false)),
                      SizedBox(width: 92, child: value(pro, pro: true)),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Existing upgrade error presentation, shared by the purchase CTA states.
class UpgradePromptErrorBanner extends StatelessWidget {
  final String message;
  const UpgradePromptErrorBanner({super.key, required this.message});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.m,
        vertical: AppSpacing.s,
      ),
      decoration: BoxDecoration(
        color: context.chroma.danger.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: context.chroma.danger.withValues(alpha: 0.4),
          width: 1,
        ),
      ),
      child: Row(
        children: [
          Icon(AppIcons.errorOutline, size: 16, color: context.chroma.danger),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                color: context.chroma.danger,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
