// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import 'agent_workbench_surface.dart';

class AgentPlanChecklist extends StatelessWidget {
  const AgentPlanChecklist({
    super.key,
    required this.plan,
    required this.compact,
  });

  final AgentPlanView plan;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      key: const ValueKey('agent-plan-card'),
      container: true,
      label: '${l10n.agentPlanTitle}. ${plan.goal}',
      child: AgentWorkbenchSurface(
        margin: const EdgeInsets.fromLTRB(12, AppSpacing.s, 12, 0),
        padding: EdgeInsets.all(compact ? AppSpacing.s : AppSpacing.m),
        borderRadius: AppRadius.rM,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AgentWorkbenchSectionLabel(
              label: l10n.agentPlanTitle,
              icon: AppIcons.formatListNumbered,
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              plan.goal,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: context.chroma.textPrimary,
                height: 1.35,
              ),
            ),
            const SizedBox(height: AppSpacing.s),
            for (final step in plan.steps)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.xs),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 20,
                      height: 20,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: step.isChecked
                            ? context.chroma.successContainer
                            : context.chroma.surfaceRaised,
                        borderRadius: AppRadius.rS,
                        border: Border.all(
                          color: step.isChecked
                              ? context.chroma.success.withValues(alpha: 0.36)
                              : context.chroma.borderSubtle,
                        ),
                      ),
                      child: Icon(
                        step.isChecked
                            ? AppIcons.checkCircle
                            : AppIcons.radioButtonUnchecked,
                        size: 13,
                        color: step.isChecked
                            ? context.chroma.success
                            : context.chroma.textDisabled,
                      ),
                    ),
                    const SizedBox(width: AppSpacing.s),
                    Expanded(
                      child: Text(
                        '${step.title} — ${step.successCriteria}',
                        style: TextStyle(
                          fontFamily: AppTypography.fontFamily,
                          fontSize: 12,
                          color: step.isChecked
                              ? context.chroma.textTertiary
                              : context.chroma.textSecondary,
                          height: 1.35,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class AgentPlanView {
  const AgentPlanView({required this.goal, required this.steps});

  final String goal;
  final List<AgentPlanStepView> steps;

  int get doneCount => steps.where((step) => step.isChecked).length;
  int get totalCount => steps.length;

  static AgentPlanView? fromRun(AgentRun run) {
    final rawMetadata = run.metadata;
    if (rawMetadata == null || rawMetadata.isEmpty) return null;
    try {
      final decoded = jsonDecode(rawMetadata);
      if (decoded is! Map) {
        throw const FormatException('Expected run metadata object');
      }
      final rawPlan = decoded['agentPlan'];
      if (rawPlan is! Map) return null;
      final goal = rawPlan['goal'];
      final rawSteps = rawPlan['steps'];
      if (goal is! String || goal.isEmpty || rawSteps is! List) {
        throw const FormatException('Invalid agent plan shape');
      }
      final steps = <AgentPlanStepView>[];
      for (final rawStep in rawSteps) {
        if (rawStep is! Map) {
          throw const FormatException('Invalid agent plan step');
        }
        final title = rawStep['title'];
        final criteria = rawStep['successCriteria'];
        final status = rawStep['status'];
        if (title is! String ||
            criteria is! String ||
            status is! String ||
            title.isEmpty ||
            criteria.isEmpty) {
          throw const FormatException('Invalid agent plan step fields');
        }
        steps.add(
          AgentPlanStepView(
            title: title,
            successCriteria: criteria,
            status: status,
          ),
        );
      }
      if (steps.isEmpty) {
        throw const FormatException('Agent plan has no steps');
      }
      return AgentPlanView(goal: goal, steps: steps);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentPlanChecklistTrace,
        fields: {'run': LogValue.ref(LogRef.rowId(run.id))},
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }
}

class AgentPlanStepView {
  const AgentPlanStepView({
    required this.title,
    required this.successCriteria,
    required this.status,
  });

  final String title;
  final String successCriteria;
  final String status;

  bool get isChecked => status == 'done' || status == 'revised';
}
