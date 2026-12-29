// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/kit/pixel_meter.dart';
import '../../data/models/budget_settings.dart';
import '../../data/providers/budget_provider.dart';
import 'settings_card.dart';
import 'settings_scaffold.dart';
import 'settings_toggle_row.dart';

bool isBudgetSpendingWarning({
  required double value,
  required double? limit,
  double alertThreshold = 0.8,
}) {
  return limit != null && value >= limit * alertThreshold && value < limit;
}

class BudgetSettingsScreen extends StatelessWidget {
  final BudgetSettings budget;
  final BudgetNotifier notifier;

  const BudgetSettingsScreen({
    super.key,
    required this.budget,
    required this.notifier,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsScaffold(
      title: l10n.budgetSettings,
      child: BudgetSettingsSheet(
        budget: budget,
        notifier: notifier,
        asPane: true,
      ),
    );
  }
}

/// Bottom-sheet editor for the user's daily/weekly/monthly spending caps,
/// alert threshold, and "block on exceed" toggle. Shown from the Budget
/// settings row in the Data section.
class BudgetSettingsSheet extends ConsumerStatefulWidget {
  final BudgetSettings budget;
  final BudgetNotifier notifier;
  final bool asPane;

  const BudgetSettingsSheet({
    super.key,
    required this.budget,
    required this.notifier,
    this.asPane = false,
  });

  @override
  ConsumerState<BudgetSettingsSheet> createState() =>
      _BudgetSettingsSheetState();
}

class _BudgetSettingsSheetState extends ConsumerState<BudgetSettingsSheet> {
  late TextEditingController _dailyController;
  late TextEditingController _weeklyController;
  late TextEditingController _monthlyController;
  late double _threshold;
  late bool _blockOnExceed;
  bool _saving = false;
  late LocalDataIdentity _owner;
  final _formKey = GlobalKey<FormState>();

  @override
  void initState() {
    super.initState();
    _owner = ref.read(localDataIdentityProvider);
    _dailyController = TextEditingController(
      text: widget.budget.dailyLimit?.toStringAsFixed(2) ?? '',
    );
    _weeklyController = TextEditingController(
      text: widget.budget.weeklyLimit?.toStringAsFixed(2) ?? '',
    );
    _monthlyController = TextEditingController(
      text: widget.budget.monthlyLimit?.toStringAsFixed(2) ?? '',
    );
    _threshold = widget.budget.alertThreshold;
    _blockOnExceed = widget.budget.blockOnExceed;
  }

  @override
  void dispose() {
    _dailyController.dispose();
    _weeklyController.dispose();
    _monthlyController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final notifier = widget.notifier;
    final monthlyLimit = widget.budget.monthlyLimit;
    final ratio = monthlyLimit == null || monthlyLimit <= 0
        ? 0.0
        : notifier.monthlySpend / monthlyLimit;
    final pending = notifier.pendingSpend;
    final hasPending =
        pending.daily > 0 ||
        pending.weekly > 0 ||
        pending.monthly > 0 ||
        pending.unpricedDaily ||
        pending.unpricedWeekly ||
        pending.unpricedMonthly;

    final content = SingleChildScrollView(
      padding: EdgeInsets.only(
        top: AppSpacing.l,
        bottom: AppSpacing.l + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!widget.asPane) ...[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: context.chroma.accentContainer,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: context.chroma.accentBorder),
                    ),
                    alignment: Alignment.center,
                    child: Icon(
                      AppIcons.wallet,
                      color: context.chroma.accent,
                      size: 18,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.m),
                  Expanded(
                    child: Text(
                      l10n.budgetSettings,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: context.chroma.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: AppSpacing.s),
          ],
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: Text(
              l10n.budgetSettingsSubtitle,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12.5,
                color: context.chroma.textTertiary,
                height: 1.4,
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.l),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text(
                      _SpendingChip._formatMoney(notifier.monthlySpend),
                      style: AppTypography.stubTitleSerif.copyWith(
                        color: context.chroma.textPrimary,
                      ),
                    ),
                    if (widget.budget.monthlyLimit != null) ...[
                      const SizedBox(width: AppSpacing.s),
                      Flexible(
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text(
                            l10n.budgetSpendMonth,
                            style: AppTypography.supporting.copyWith(
                              color: context.chroma.textTertiary,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: AppSpacing.s),
                SegmentMeter(
                  segments: 24,
                  filled: (ratio * 24).round().clamp(0, 24),
                  fillColor: ratio > .8 ? context.chroma.warning : null,
                  semanticLabel: l10n.budgetSpendMonth,
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.l),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: Container(
              padding: const EdgeInsets.all(AppSpacing.m),
              decoration: BoxDecoration(
                color: context.chroma.surface,
                borderRadius: AppRadius.rM,
                border: Border.all(color: context.chroma.borderSubtle),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.currentSpending,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 12,
                      color: context.chroma.textTertiary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.s),
                  Row(
                    children: [
                      Expanded(
                        child: _SpendingChip(
                          label: l10n.budgetSpendDay,
                          value: notifier.dailySpend,
                          pending: pending.daily,
                          pendingUnpriced: pending.unpricedDaily,
                          limit: widget.budget.dailyLimit,
                          alertThreshold: widget.budget.alertThreshold,
                        ),
                      ),
                      const SizedBox(width: AppSpacing.s),
                      Expanded(
                        child: _SpendingChip(
                          label: l10n.budgetSpendWeek,
                          value: notifier.weeklySpend,
                          pending: pending.weekly,
                          pendingUnpriced: pending.unpricedWeekly,
                          limit: widget.budget.weeklyLimit,
                          alertThreshold: widget.budget.alertThreshold,
                        ),
                      ),
                      const SizedBox(width: AppSpacing.s),
                      Expanded(
                        child: _SpendingChip(
                          label: l10n.budgetSpendMonth,
                          value: notifier.monthlySpend,
                          pending: pending.monthly,
                          pendingUnpriced: pending.unpricedMonthly,
                          limit: widget.budget.monthlyLimit,
                          alertThreshold: widget.budget.alertThreshold,
                        ),
                      ),
                    ],
                  ),
                  if (hasPending) ...[
                    const SizedBox(height: AppSpacing.s),
                    Text(
                      l10n.budgetPendingNote,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 12,
                        color: context.chroma.textTertiary,
                        height: 1.4,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.l),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: Form(
              key: _formKey,
              child: Column(
                children: [
                  _LimitTextField(
                    controller: _dailyController,
                    label: l10n.dailyLimit,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _LimitTextField(
                    controller: _weeklyController,
                    label: l10n.weeklyLimit,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _LimitTextField(
                    controller: _monthlyController,
                    label: l10n.monthlyLimit,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.l),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    l10n.alertThreshold,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 13.5,
                      color: context.chroma.textPrimary,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.s,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: context.chroma.accentContainer,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '${(_threshold * 100).round()}%',
                    style: AppTypography.mono.copyWith(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: context.chroma.accent,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: Slider(
              value: _threshold,
              min: 0.5,
              max: 1.0,
              divisions: 10,
              activeColor: context.chroma.accent,
              inactiveColor: context.chroma.surfaceRaised,
              onChanged: (value) => setState(() => _threshold = value),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: Text(
              l10n.alertThresholdDescription,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                color: context.chroma.textTertiary,
                height: 1.4,
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.m),
          SettingsCard(
            children: [
              SettingsToggleRow(
                icon: AppIcons.warningAmber,
                title: l10n.blockOnExceed,
                subtitle: l10n.blockOnExceedDescription,
                value: _blockOnExceed,
                onChanged: (value) => setState(() => _blockOnExceed = value),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.l),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: Interactive(
              style: InteractiveStyle.cta,
              enabled: !_saving,
              onTap: () => _save(context, notifier, l10n),
              semanticLabel: l10n.save,
              child: Text(
                l10n.save,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: Colors.white,
                ),
              ),
            ),
          ),
        ],
      ),
    );

    if (widget.asPane) return content;
    return SafeArea(child: content);
  }

  Future<void> _save(
    BuildContext context,
    BudgetNotifier notifier,
    AppLocalizations l10n,
  ) async {
    if (_saving) return;
    if (!_formKey.currentState!.validate()) {
      AppLogger.instance.event(
        LogEvents.settingsBudgetTotalsDegraded,
        fields: {
          'phase': LogValue.token('amount_validation'),
          'errorRuntimeType': LogValue.errorType(ArgumentError()),
          'errorCode': LogValue.errorCode(
            AppErrorCode.operationInvalidArgument,
          ),
        },
      );
      return;
    }
    setState(() => _saving = true);
    final outcome = await notifier.updateSettings(
      widget.budget.copyWith(
        dailyLimit: double.tryParse(_dailyController.text),
        weeklyLimit: double.tryParse(_weeklyController.text),
        monthlyLimit: double.tryParse(_monthlyController.text),
        alertThreshold: _threshold,
        blockOnExceed: _blockOnExceed,
        clearDailyLimit: _dailyController.text.trim().isEmpty,
        clearWeeklyLimit: _weeklyController.text.trim().isEmpty,
        clearMonthlyLimit: _monthlyController.text.trim().isEmpty,
      ),
      expectedIdentity: _owner,
    );
    if (!context.mounted) return;
    setState(() => _saving = false);
    if (outcome != BudgetSaveOutcome.saved) {
      AppFeedback.error(
        context,
        outcome == BudgetSaveOutcome.unknown
            ? l10n.runtimeFaultTimeout
            : l10n.failedToSave(l10n.unknownError),
      );
      return;
    }
    AppFeedback.success(context, l10n.settingsSaved);
    Navigator.pop(context);
  }
}

class _LimitTextField extends StatelessWidget {
  final TextEditingController controller;
  final String label;

  const _LimitTextField({required this.controller, required this.label});

  @override
  Widget build(BuildContext context) {
    return TextFormField(
      controller: controller,
      validator: (text) {
        if (text == null || text.trim().isEmpty) return null;
        final amount = double.tryParse(text);
        return amount != null && amount.isFinite && amount >= 0
            ? null
            : AppLocalizations.of(context)!.uiBlockInvalidNumber;
      },
      decoration: InputDecoration(
        labelText: label,
        prefixText: '\$ ',
        border: const OutlineInputBorder(),
        hintText: '0.00',
      ),
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
    );
  }
}

class _SpendingChip extends StatelessWidget {
  final String label;

  /// Settled spend only; unconfirmed holds are shown apart as [pending].
  final double value;
  final double pending;
  final bool pendingUnpriced;
  final double? limit;
  final double alertThreshold;

  const _SpendingChip({
    required this.label,
    required this.value,
    this.pending = 0,
    this.pendingUnpriced = false,
    this.limit,
    this.alertThreshold = 0.8,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final spentText = _formatMoney(value);
    final pendingText = pending > 0
        ? l10n.budgetPendingAmount(_formatMoney(pending))
        : (pendingUnpriced ? l10n.budgetPendingUnpriced : null);
    final isExceeded = limit != null && value >= limit!;
    final isWarning = isBudgetSpendingWarning(
      value: value,
      limit: limit,
      alertThreshold: alertThreshold,
    );

    Color bgColor;
    Color textColor;
    if (isExceeded) {
      bgColor = context.chroma.danger.withValues(alpha: 0.18);
      textColor = context.chroma.danger;
    } else if (isWarning) {
      bgColor = context.chroma.warningContainer;
      textColor = context.chroma.warning;
    } else {
      bgColor = context.chroma.accentContainer;
      textColor = context.chroma.accent;
    }

    return Semantics(
      container: true,
      excludeSemantics: true,
      label: [label, spentText, ?pendingText].join(', '),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 8),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          children: [
            Text(
              label,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: textColor.withValues(alpha: 0.7),
              ),
            ),
            Text(
              spentText,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: textColor,
                fontWeight: FontWeight.bold,
              ),
            ),
            if (pendingText != null)
              Text(
                pendingText,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: context.chroma.textTertiary,
                ),
              ),
          ],
        ),
      ),
    );
  }

  static String _formatMoney(double value) => '\$${value.toStringAsFixed(2)}';
}
