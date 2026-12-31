// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/spacing.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';

/// The settings export flow also works before a database or router exists.
Future<void> showDiagnosticLogExport(
  BuildContext context, {
  AppLogger? logger,
  String? source,
}) async {
  // Keep the source view's bounds while the mode dialog opens and closes.
  // iPad requires a nonempty popover anchor in the presenting view.
  final sourceBox = context.findRenderObject()! as RenderBox;
  final sharePositionOrigin =
      sourceBox.localToGlobal(Offset.zero) & sourceBox.size;
  final l10n = AppLocalizations.of(context)!;
  final exportLogger = logger ?? AppLogger.instance;

  // The two modes disclose materially different amounts, so the choice is
  // explicit rather than a default. Full diagnostic is listed first because
  // it is the one that makes a bug report actionable.
  final mode = await showAppDialog<LogExportMode>(
    context: context,
    builder: (context) => AlertDialog(
      scrollable: true,
      title: Text(l10n.exportLogs),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _ExportModeOption(
            title: l10n.exportLogsFullDiagnostic,
            description: l10n.exportLogsFullDiagnosticDesc,
            onTap: () => Navigator.pop(context, LogExportMode.fullDiagnostic),
          ),
          const SizedBox(height: AppSpacing.s),
          _ExportModeOption(
            title: l10n.exportLogsMetadataOnly,
            description: l10n.exportLogsMetadataOnlyDesc,
            onTap: () => Navigator.pop(context, LogExportMode.metadataOnly),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.cancel),
        ),
      ],
    ),
  );

  if (mode == null) return;

  final watch = Stopwatch()..start();
  exportLogger.event(
    LogEvents.settingsDiagnosticLogsExportStarted,
    fields: {
      'mode': LogValue.name(mode),
      if (source != null) 'source': LogValue.token(source),
    },
  );
  try {
    final saved = source == 'startup_screen'
        ? await exportLogger.exportLogsWithOutcome(
            mode: mode,
            sharePositionOrigin: sharePositionOrigin,
          )
        : await exportLogger
              .exportLogs(mode: mode, sharePositionOrigin: sharePositionOrigin)
              .then((_) => true);
    if (!saved) {
      exportLogger.event(
        LogEvents.settingsDiagnosticLogsExportCancelled,
        fields: {
          'mode': LogValue.name(mode),
          if (source != null) 'source': LogValue.token(source),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      return;
    }
    exportLogger.event(
      LogEvents.settingsDiagnosticLogsExportOk,
      fields: {
        'mode': LogValue.name(mode),
        if (source != null) 'source': LogValue.token(source),
        'elapsedMs': LogValue.elapsed(watch.elapsed),
      },
    );
    if (source == 'startup_screen' && PlatformUI.isDesktop && context.mounted) {
      AppFeedback.success(context, l10n.startupLogReady);
    }
  } catch (error, stackTrace) {
    exportLogger.event(
      LogEvents.settingsDiagnosticLogsExportFailed,
      fields: {
        'mode': LogValue.name(mode),
        if (source != null) 'source': LogValue.token(source),
        'elapsedMs': LogValue.elapsed(watch.elapsed),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.diagnosticLogExportFailed),
      },
      error: error,
      stackTrace: stackTrace,
    );
    if (!context.mounted) return;
    AppFeedback.error(context, l10n.failedToExportLogs(l10n.unknownError));
  }
}

class _ExportModeOption extends StatelessWidget {
  const _ExportModeOption({
    required this.title,
    required this.description,
    required this.onTap,
  });

  final String title;
  final String description;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: '$title. $description',
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppRadius.m),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.m,
            vertical: AppSpacing.s,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(title, style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: AppSpacing.xs),
              Text(
                description,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
