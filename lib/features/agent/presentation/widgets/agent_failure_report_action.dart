// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../support/domain/developer_contact.dart';
import '../../../support/presentation/widgets/contact_developer_sheet.dart';

/// "Report problem" beside a Retry, one step quieter than that Retry.
///
/// Beside a button-shaped Retry it is an outlined button of the same height;
/// beside a text-only Retry ([quiet]) it is plain secondary text, so it never
/// looks louder than the action the user should try first.
class AgentFailureReportAction extends StatelessWidget {
  const AgentFailureReportAction({super.key}) : quiet = false;

  /// For a text-only Retry, such as the one under a failed message.
  const AgentFailureReportAction.quiet({super.key}) : quiet = true;

  final bool quiet;

  @override
  Widget build(BuildContext context) {
    final label = AppLocalizations.of(context)!.reportProblem;
    void onTap() => showContactDeveloperSheet(
      context: context,
      initialReason: ContactReason.bug,
      initialAttachDiagnostics: true,
    );
    return IntrinsicWidth(
      child: Semantics(
        container: true,
        button: true,
        label: label,
        onTap: onTap,
        excludeSemantics: true,
        child: Interactive(
          style: InteractiveStyle.action,
          onTap: onTap,
          child: SizedBox(
            height: AppLayout.hitTarget,
            child: Center(
              widthFactor: 1,
              child: Container(
                height: AppLayout.hitTarget,
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.m),
                alignment: Alignment.center,
                decoration: quiet
                    ? null
                    : BoxDecoration(
                        borderRadius: AppRadius.rS,
                        border: Border.all(color: context.chroma.danger),
                      ),
                child: Text(
                  label,
                  style: AppTypography.controlLabel.copyWith(
                    fontSize: AppTypography.compactLabel.fontSize,
                    color: quiet
                        ? context.chroma.textSecondary
                        : context.chroma.danger,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
