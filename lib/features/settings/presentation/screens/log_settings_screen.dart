// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_settings_provider.dart';
import '../../../../services/logging/performance_models.dart';
import '../../../../services/logging/performance_settings_provider.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/pixel_slider_thumb.dart';
import '../../data/providers/settings_service_providers.dart';
import '../widgets/settings_card.dart';
import '../widgets/diagnostic_log_export_dialog.dart';
import '../widgets/settings_row.dart';
import '../widgets/settings_scaffold.dart';
import '../widgets/settings_toggle_row.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

class LogSettingsScreen extends ConsumerStatefulWidget {
  const LogSettingsScreen({super.key});

  @override
  ConsumerState<LogSettingsScreen> createState() => _LogSettingsScreenState();
}

class _LogSettingsScreenState extends ConsumerState<LogSettingsScreen> {
  /// How much of the log the in-app viewer renders, newest first.
  ///
  /// Roughly a few thousand entries — far more than anyone scrolls, and small
  /// enough to build into a single selectable widget without stalling a
  /// low-end device.
  static const int _viewerTailChars = 256 * 1024;

  LogStats? _logStats;
  bool _isLoadingStats = true;
  bool _loadingPreview = false;
  String? _inlinePreview;
  PerformanceStats _perfStats = PerformanceStats.empty;

  @override
  void initState() {
    super.initState();
    _loadLogStats();
    _loadPerfStats();
  }

  void _loadPerfStats() {
    if (mounted) {
      setState(() {
        _perfStats = ref
            .read(performanceMonitorServiceProvider)
            .getSessionStats();
      });
    }
  }

  Future<void> _loadLogStats() async {
    setState(() => _isLoadingStats = true);
    final stats = await ref.read(logCleanupServiceProvider).getLogStats();
    if (mounted) {
      setState(() {
        _logStats = stats;
        _isLoadingStats = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final settings = ref.watch(logSettingsProvider);
    final perfSettings = ref.watch(performanceSettingsProvider);

    // Log settings are delivered to AppLogger by a container-level listener
    // in main.dart, so they apply whether or not this screen is mounted.
    ref.listen(performanceSettingsProvider, (_, next) {
      ref.read(performanceMonitorServiceProvider).updateConfig(next.toConfig());
    });

    return SettingsScaffold(
      title: l10n.logSettings,
      child: ListView(
        padding: EdgeInsets.only(
          top: AppSpacing.s,
          bottom: 24 + MediaQuery.of(context).padding.bottom,
        ),
        children: [
          _StatusCard(
            isLoading: _isLoadingStats,
            stats: _logStats,
            l10n: l10n,
            formatDate: _formatDate,
            formatTimestamp: _formatTimestamp,
          ),
          SectionHeader(label: l10n.enableLogging),
          SettingsCard(
            children: [
              SettingsToggleRow(
                icon: settings.loggingEnabled
                    ? AppIcons.checkCircle
                    : AppIcons.cancel,
                iconColor: settings.loggingEnabled
                    ? context.chroma.success
                    : context.chroma.textTertiary,
                title: l10n.enableLogging,
                subtitle: settings.loggingEnabled
                    ? l10n.loggingEnabledDesc
                    : l10n.loggingDisabledDesc,
                value: settings.loggingEnabled,
                onChanged: (v) =>
                    ref.read(logSettingsProvider.notifier).setLoggingEnabled(v),
              ),
            ],
          ),
          SectionHeader(label: l10n.logCategories),
          SettingsCard(
            children: [
              _CategoryToggle(
                icon: AppIcons.errorOutline,
                title: l10n.essentialLogs,
                subtitle: l10n.essentialLogsDesc,
                value: settings.essentialEnabled,
                enabled: settings.loggingEnabled,
                onChanged: (v) => ref
                    .read(logSettingsProvider.notifier)
                    .setEssentialEnabled(v),
              ),
              _CategoryToggle(
                icon: AppIcons.bugReportOutlined,
                title: l10n.troubleshootingLogs,
                subtitle: l10n.troubleshootingLogsDesc,
                value: settings.troubleshootingEnabled,
                enabled: settings.loggingEnabled,
                onChanged: (v) => ref
                    .read(logSettingsProvider.notifier)
                    .setTroubleshootingEnabled(v),
              ),
              _CategoryToggle(
                icon: AppIcons.analyticsOutlined,
                title: l10n.analyticsLogs,
                subtitle: l10n.analyticsLogsDesc,
                value: settings.analyticsEnabled,
                enabled: settings.loggingEnabled,
                onChanged: (v) => ref
                    .read(logSettingsProvider.notifier)
                    .setAnalyticsEnabled(v),
              ),
              _CategoryToggle(
                icon: AppIcons.code,
                title: l10n.debugLogs,
                subtitle: l10n.debugLogsDesc,
                value: settings.debugEnabled,
                enabled: settings.loggingEnabled,
                onChanged: (v) =>
                    ref.read(logSettingsProvider.notifier).setDebugEnabled(v),
              ),
            ],
          ),
          SectionHeader(label: l10n.logRetention),
          SettingsCard(
            children: [
              SettingsRow(
                icon: AppIcons.timerOutlined,
                title: l10n.keepLogsFor,
                subtitle: settings.retentionPeriod.shouldCleanup
                    ? l10n.logsOlderWillBeDeleted(
                        settings.retentionPeriod.displayName,
                      )
                    : l10n.logsKeptForever,
                rightText: settings.retentionPeriod.displayName,
                showChevron: false,
              ),
              _RetentionSlider(
                period: settings.retentionPeriod,
                onSelected: (period) => ref
                    .read(logSettingsProvider.notifier)
                    .setRetentionPeriod(period),
              ),
            ],
          ),
          SectionHeader(label: l10n.logActions),
          SettingsCard(
            children: [
              SettingsRow(
                icon: AppIcons.visibilityOutlined,
                title: l10n.viewLogs,
                subtitle: l10n.previewLogEntries,
                onTap: _loadingPreview
                    ? null
                    : () => _toggleLogPreview(context),
              ),
              if (_loadingPreview)
                Padding(
                  padding: const EdgeInsetsDirectional.symmetric(
                    horizontal: AppSpacing.l,
                  ),
                  child: LinearProgressIndicator(color: context.chroma.accent),
                ),
              if (_inlinePreview case final preview?)
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(
                    AppSpacing.l,
                    AppSpacing.s,
                    AppSpacing.l,
                    0,
                  ),
                  child: _InlineLogPreview(
                    content: preview,
                    onOpen: () =>
                        _showLogViewer(context, settings.loggingEnabled),
                    label: l10n.viewLogs,
                  ),
                ),
              SettingsRow(
                icon: AppIcons.shareOutlined,
                title: l10n.exportLogs,
                subtitle: l10n.shareLogFile,
                onTap: () => _exportLogs(context),
              ),
              SettingsRow(
                icon: AppIcons.cleaningServicesOutlined,
                iconColor: context.chroma.warning,
                title: l10n.runCleanupNow,
                subtitle: l10n.runCleanupNowDesc,
                onTap: () => _runCleanup(context),
              ),
              SettingsRow(
                icon: AppIcons.deleteOutline,
                iconColor: context.chroma.danger,
                titleColor: context.chroma.danger,
                title: l10n.clearLogs,
                subtitle: l10n.deleteAllLogEntries,
                showChevron: false,
                onTap: () => _clearLogs(context),
              ),
            ],
          ),
          const SectionHeader(label: 'Performance Monitoring'),
          SettingsCard(
            children: [
              SettingsToggleRow(
                icon: perfSettings.enabled
                    ? AppIcons.speed
                    : AppIcons.speedOutlined,
                iconColor: perfSettings.enabled
                    ? context.chroma.success
                    : context.chroma.textTertiary,
                title: l10n.enablePerformanceMonitoring,
                subtitle: perfSettings.enabled
                    ? l10n.trackingFrameTiming
                    : l10n.performanceMonitoringDisabled,
                value: perfSettings.enabled,
                onChanged: (v) => ref
                    .read(performanceSettingsProvider.notifier)
                    .setEnabled(v),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.l,
              vertical: AppSpacing.s,
            ),
            child: _JankSlider(
              settings: perfSettings,
              onChanged: (v) => ref
                  .read(performanceSettingsProvider.notifier)
                  .setSevereJankThreshold(v),
              label: l10n.severeJankThreshold,
            ),
          ),
          if (perfSettings.enabled)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: _PerfStatsCard(
                stats: _perfStats,
                onRefresh: _loadPerfStats,
                refreshTooltip: l10n.refreshStats,
              ),
            ),
          const SizedBox(height: AppSpacing.l),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: _PrivacyNote(l10n: l10n),
          ),
        ],
      ),
    );
  }

  Future<void> _toggleLogPreview(BuildContext context) async {
    if (_inlinePreview != null) {
      setState(() => _inlinePreview = null);
      return;
    }
    setState(() => _loadingPreview = true);
    final logger = ref.read(appLoggerProvider);
    try {
      final content = await logger.getLogContent(tailChars: 4000);
      if (mounted) setState(() => _inlinePreview = content);
    } catch (error, stackTrace) {
      logger.event(
        LogEvents.settingsDiagnosticLogsLoadFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (context.mounted) {
        final l10n = AppLocalizations.of(context)!;
        AppFeedback.error(context, l10n.failedToLoadLogs(l10n.unknownError));
      }
    } finally {
      if (mounted) setState(() => _loadingPreview = false);
    }
  }

  String _formatDate(DateTime date) {
    final now = DateTime.now();
    final difference = now.difference(date);
    if (difference.inDays == 0) return 'Today';
    if (difference.inDays == 1) return 'Yesterday';
    if (difference.inDays < 7) return '${difference.inDays} days ago';
    return '${date.day}/${date.month}/${date.year}';
  }

  String _formatTimestamp(DateTime date) {
    return DateFormat('yyyy-MM-dd HH:mm:ss').format(date);
  }

  Future<void> _showLogViewer(BuildContext context, bool loggingEnabled) async {
    final l10n = AppLocalizations.of(context)!;
    final logger = ref.read(appLoggerProvider);
    try {
      // Bounded: the sheet renders this into one selectable widget, and the
      // newest slice is what on-screen inspection needs. Export carries the
      // full history.
      //
      // The source inventory leads, and is deliberately duplicated from the
      // export header: when the export itself is the thing misbehaving, the
      // viewer is the only working way to see which files the history was
      // assembled from, and a screenshot of it is enough to diagnose.
      final sources = await logger.describeLogSources();
      final logContent =
          '$sources\n'
          '${await logger.getLogContent(tailChars: _viewerTailChars)}';
      if (!context.mounted) return;
      await showAppSheet<void>(
        context: context,
        isScrollControlled: true,
        builder: (context) => LogViewerSheet(
          logContent: logContent,
          loggingEnabled: loggingEnabled,
          onShare: () {
            Navigator.pop(context);
            _exportLogs(context);
          },
        ),
      );
    } catch (error, stackTrace) {
      logger.event(
        LogEvents.settingsDiagnosticLogsLoadFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (!context.mounted) return;
      AppFeedback.error(context, l10n.failedToLoadLogs(l10n.unknownError));
    }
  }

  Future<void> _exportLogs(BuildContext context) =>
      showDiagnosticLogExport(context, logger: ref.read(appLoggerProvider));

  Future<void> _runCleanup(BuildContext context) async {
    final l10n = AppLocalizations.of(context)!;
    try {
      final removedCount = await ref
          .read(logCleanupServiceProvider)
          .runCleanup();
      await _loadLogStats();
      if (context.mounted) {
        if (removedCount > 0) {
          AppFeedback.success(context, l10n.logsCleanedUp(removedCount));
        } else {
          AppFeedback.info(context, l10n.noOldLogsToClean);
        }
      }
    } catch (e) {
      if (!context.mounted) return;
      AppFeedback.error(context, l10n.failedToCleanLogs);
    }
  }

  Future<void> _clearLogs(BuildContext context) async {
    final l10n = AppLocalizations.of(context)!;
    final logger = ref.read(appLoggerProvider);

    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.clearLogsConfirm),
        content: Text(l10n.clearLogsWarning),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(foregroundColor: context.chroma.danger),
            child: Text(l10n.clearLogs),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      try {
        await logger.clearLogs();
        await _loadLogStats();
        if (context.mounted) {
          AppFeedback.success(context, l10n.logsCleared);
        }
      } catch (error, stackTrace) {
        logger.event(
          LogEvents.settingsDiagnosticLogsClearFailed,
          error: error,
          stackTrace: stackTrace,
        );
        if (!context.mounted) return;
        AppFeedback.error(context, l10n.failedToClearLogs(l10n.unknownError));
      }
    }
  }
}

/// The bounded, selectable log viewer shown from [LogSettingsScreen].
///
/// This stays independent of the logger singleton so the UI contract can be
/// exercised without starting file or performance-monitoring services.
class LogViewerSheet extends StatelessWidget {
  const LogViewerSheet({
    super.key,
    required this.logContent,
    required this.loggingEnabled,
    required this.onShare,
  });

  final String logContent;
  final bool loggingEnabled;
  final VoidCallback onShare;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return DraggableScrollableSheet(
      initialChildSize: 0.7,
      minChildSize: 0.3,
      maxChildSize: 0.95,
      expand: false,
      builder: (context, scrollController) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(AppSpacing.l),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    l10n.logViewer,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: context.chroma.textPrimary,
                    ),
                  ),
                ),
                Interactive(
                  style: InteractiveStyle.icon,
                  onTap: onShare,
                  semanticLabel: l10n.share,
                  child: const Icon(AppIcons.share, size: 18),
                ),
              ],
            ),
          ),
          if (!loggingEnabled)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.l,
                0,
                AppSpacing.l,
                AppSpacing.m,
              ),
              child: Semantics(
                container: true,
                child: Container(
                  key: const ValueKey('log-viewer-logging-disabled-notice'),
                  padding: const EdgeInsets.all(AppSpacing.m),
                  decoration: BoxDecoration(
                    color: context.chroma.warningContainer,
                    borderRadius: AppRadius.rM,
                    border: Border.all(color: context.chroma.warning),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        AppIcons.infoOutline,
                        size: 18,
                        color: context.chroma.warning,
                      ),
                      const SizedBox(width: AppSpacing.s),
                      Expanded(
                        child: Text(
                          l10n.loggingDisabledDesc,
                          style: TextStyle(
                            fontFamily: AppTypography.fontFamily,
                            fontSize: 13,
                            color: context.chroma.textPrimary,
                            height: 1.4,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          Container(height: 1, color: context.chroma.borderSubtle),
          Expanded(
            child: SingleChildScrollView(
              controller: scrollController,
              padding: const EdgeInsets.all(AppSpacing.l),
              child: SelectableText(
                logContent,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11,
                  color: context.chroma.textSecondary,
                  height: 1.5,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// One selectable export mode inside the export dialog.
///
/// Deliberately a plain tappable card rather than a bare list tile: each mode
/// needs its disclosure consequence stated next to it, so the user is choosing
/// between two described outcomes rather than two labels.

class _StatusCard extends StatelessWidget {
  final bool isLoading;
  final LogStats? stats;
  final AppLocalizations l10n;
  final String Function(DateTime) formatDate;
  final String Function(DateTime) formatTimestamp;

  const _StatusCard({
    required this.isLoading,
    required this.stats,
    required this.l10n,
    required this.formatDate,
    required this.formatTimestamp,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
      child: Container(
        padding: const EdgeInsets.all(AppSpacing.l),
        decoration: BoxDecoration(
          color: context.chroma.surface,
          borderRadius: AppRadius.rL,
          border: Border.all(color: context.chroma.borderSubtle, width: 1),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: context.chroma.accentContainer,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: context.chroma.accentBorder,
                      width: 1,
                    ),
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    AppIcons.descriptionOutlined,
                    size: 18,
                    color: context.chroma.accent,
                  ),
                ),
                const SizedBox(width: AppSpacing.m),
                Text(
                  l10n.logStatus,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: context.chroma.textPrimary,
                    height: 1.3,
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.m),
            if (isLoading)
              Padding(
                padding: const EdgeInsets.all(AppSpacing.s),
                child: Center(
                  child: CircularProgressIndicator(
                    color: context.chroma.accent,
                    strokeWidth: 2,
                  ),
                ),
              )
            else if (stats != null) ...[
              _StatusRow(
                icon: AppIcons.storage,
                text: '${l10n.logFileSize}: ${stats!.fileSizeFormatted}',
              ),
              const SizedBox(height: AppSpacing.s),
              _StatusRow(
                icon: AppIcons.formatListNumbered,
                text: '${l10n.logEntries}: ${stats!.entryCount}',
              ),
              if (stats!.archivedFileCount > 0) ...[
                const SizedBox(height: AppSpacing.s),
                _StatusRow(
                  icon: AppIcons.descriptionOutlined,
                  text: l10n.logActiveLogBreakdown(
                    LogStats.formatFileSize(stats!.activeFileSize),
                    stats!.activeEntryCount,
                  ),
                ),
                const SizedBox(height: AppSpacing.s),
                _StatusRow(
                  icon: AppIcons.storage,
                  text: l10n.logArchivedLogBreakdown(
                    LogStats.formatFileSize(stats!.archivedFileSize),
                    stats!.archivedEntryCount,
                  ),
                ),
              ],
              if (stats!.newestEntry != null) ...[
                const SizedBox(height: AppSpacing.s),
                _StatusRow(
                  icon: AppIcons.schedule,
                  text:
                      '${l10n.newestLog}: '
                      '${formatTimestamp(stats!.newestEntry!)}',
                ),
              ],
              if (stats!.oldestEntry != null) ...[
                const SizedBox(height: AppSpacing.s),
                _StatusRow(
                  icon: AppIcons.schedule,
                  text: '${l10n.oldestLog}: ${formatDate(stats!.oldestEntry!)}',
                ),
              ],
            ] else
              _StatusRow(
                icon: AppIcons.infoOutline,
                text: l10n.noLogsAvailable,
              ),
          ],
        ),
      ),
    );
  }
}

class _StatusRow extends StatelessWidget {
  final IconData icon;
  final String text;

  const _StatusRow({required this.icon, required this.text});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 16, color: context.chroma.textTertiary),
        const SizedBox(width: AppSpacing.s),
        Expanded(
          child: Text(
            text,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 13,
              color: context.chroma.textSecondary,
              height: 1.4,
            ),
          ),
        ),
      ],
    );
  }
}

class _RetentionSlider extends StatefulWidget {
  const _RetentionSlider({required this.period, required this.onSelected});

  final LogRetentionPeriod period;
  final ValueChanged<LogRetentionPeriod> onSelected;

  @override
  State<_RetentionSlider> createState() => _RetentionSliderState();
}

class _RetentionSliderState extends State<_RetentionSlider> {
  late double _value = widget.period.index.toDouble();

  @override
  void didUpdateWidget(_RetentionSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.period != widget.period) {
      _value = widget.period.index.toDouble();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    const periods = LogRetentionPeriod.values;
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.m,
        0,
        AppSpacing.m,
        AppSpacing.s,
      ),
      child: SliderTheme(
        data: SliderTheme.of(context).copyWith(
          thumbColor: c.accent,
          activeTrackColor: c.accent,
          inactiveTrackColor: c.surfaceRaised,
          thumbShape: PixelSliderThumbShape(ringColor: c.accentContainer),
        ),
        child: Slider(
          value: _value,
          min: 0,
          max: (periods.length - 1).toDouble(),
          divisions: periods.length - 1,
          label: periods[_value.round()].displayName,
          semanticFormatterCallback: (value) =>
              periods[value.round()].displayName,
          onChanged: (value) => setState(() => _value = value),
          onChangeEnd: (value) => widget.onSelected(periods[value.round()]),
        ),
      ),
    );
  }
}

class _CategoryToggle extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final bool value;
  final bool enabled;
  final ValueChanged<bool> onChanged;

  const _CategoryToggle({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.enabled,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return SettingsToggleRow(
      icon: icon,
      title: title,
      subtitle: subtitle,
      value: value,
      onChanged: enabled ? onChanged : null,
    );
  }
}

class _JankSlider extends StatelessWidget {
  final PerformanceSettings settings;
  final ValueChanged<double> onChanged;
  final String label;

  const _JankSlider({
    required this.settings,
    required this.onChanged,
    required this.label,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: context.chroma.surface,
        borderRadius: AppRadius.rM,
        border: Border.all(color: context.chroma.borderSubtle, width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                AppIcons.warningAmberOutlined,
                size: 16,
                color: context.chroma.warning,
              ),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: context.chroma.textPrimary,
                    height: 1.3,
                  ),
                ),
              ),
              Text(
                '${settings.severeJankThresholdMs.toInt()}ms',
                style: TextStyle(
                  fontFamily: 'JetBrainsMono',
                  fontSize: 12,
                  color: context.chroma.accent,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'Frames slower than this are logged immediately.',
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 12,
              color: context.chroma.textTertiary,
              height: 1.4,
            ),
          ),
          SliderTheme(
            data: SliderThemeData(
              activeTrackColor: context.chroma.accent,
              inactiveTrackColor: context.chroma.surfaceRaised,
              thumbColor: context.chroma.accent,
              overlayColor: context.chroma.accent.withValues(alpha: 0.18),
              valueIndicatorColor: context.chroma.accent,
              valueIndicatorTextStyle: const TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                color: Colors.white,
              ),
            ),
            child: Slider(
              value: settings.severeJankThresholdMs,
              min: 30,
              max: 100,
              divisions: 14,
              label: '${settings.severeJankThresholdMs.toInt()}ms',
              onChanged: settings.enabled ? onChanged : null,
            ),
          ),
        ],
      ),
    );
  }
}

class _PerfStatsCard extends StatelessWidget {
  final PerformanceStats stats;
  final VoidCallback onRefresh;
  final String refreshTooltip;

  const _PerfStatsCard({
    required this.stats,
    required this.onRefresh,
    required this.refreshTooltip,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: context.chroma.surface,
        borderRadius: AppRadius.rM,
        border: Border.all(color: context.chroma.borderSubtle, width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                AppIcons.analyticsOutlined,
                size: 16,
                color: context.chroma.accent,
              ),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Text(
                  'Current Session',
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: context.chroma.textPrimary,
                    height: 1.3,
                  ),
                ),
              ),
              Interactive(
                style: InteractiveStyle.icon,
                onTap: onRefresh,
                semanticLabel: refreshTooltip,
                child: const Icon(AppIcons.refresh, size: 16),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.s),
          _StatRow(label: 'Total frames', value: stats.totalFrames.toString()),
          _StatRow(
            label: 'Average frame time',
            value: '${stats.avgFrameTimeMs.toStringAsFixed(1)}ms',
          ),
          _StatRow(
            label: 'p95 frame time',
            value: '${stats.p95FrameTimeMs.toStringAsFixed(1)}ms',
          ),
          _StatRow(
            label: 'Max frame time',
            value: '${stats.maxFrameTimeMs.toStringAsFixed(1)}ms',
          ),
          _StatRow(
            label: 'Jank frames',
            value: '${stats.jankCount} (${stats.jankRate.toStringAsFixed(1)}%)',
            warning: stats.jankRate > 5,
          ),
          _StatRow(
            label: 'Severe jank',
            value: stats.severeJankCount.toString(),
            warning: stats.severeJankCount > 0,
          ),
        ],
      ),
    );
  }
}

class _StatRow extends StatelessWidget {
  final String label;
  final String value;
  final bool warning;

  const _StatRow({
    required this.label,
    required this.value,
    this.warning = false,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 12,
              color: context.chroma.textTertiary,
              height: 1.4,
            ),
          ),
          Text(
            value,
            style: TextStyle(
              fontFamily: 'JetBrainsMono',
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: warning
                  ? context.chroma.danger
                  : context.chroma.textPrimary,
            ),
          ),
        ],
      ),
    );
  }
}

class _PrivacyNote extends StatelessWidget {
  final AppLocalizations l10n;
  const _PrivacyNote({required this.l10n});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: context.chroma.accentContainer,
        borderRadius: AppRadius.rM,
        border: Border.all(color: context.chroma.accentBorder, width: 1),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(AppIcons.privacyTip, color: context.chroma.accent, size: 18),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  l10n.privacyNote,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: context.chroma.accent,
                    height: 1.3,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  l10n.logsPrivacyDescription,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12,
                    color: context.chroma.textSecondary,
                    height: 1.5,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

final _logPreviewPrefix = RegExp(
  r'^\[[^\]]+\]\s+(TRACE|DEBUG|INFO|WARN|ERROR)\s*',
);

({String level, String message}) parseLogPreviewLine(String line) {
  final match = _logPreviewPrefix.firstMatch(line);
  if (match == null) return (level: 'INFO', message: line);
  return (level: match.group(1)!, message: line.substring(match.end));
}

class _InlineLogPreview extends StatelessWidget {
  const _InlineLogPreview({
    required this.content,
    required this.onOpen,
    required this.label,
  });

  final String content;
  final VoidCallback onOpen;
  final String label;

  @override
  Widget build(BuildContext context) {
    final lines = content
        .split('\n')
        .where((line) => line.trim().isNotEmpty)
        .toList();
    final recent = lines.length > 5 ? lines.sublist(lines.length - 5) : lines;
    return Semantics(
      button: true,
      label: label,
      child: Material(
        color: context.chroma.surface,
        borderRadius: AppRadius.rM,
        child: InkWell(
          onTap: onOpen,
          borderRadius: AppRadius.rM,
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.all(AppSpacing.m),
            decoration: BoxDecoration(
              borderRadius: AppRadius.rM,
              border: Border.all(color: context.chroma.borderSubtle),
            ),
            child: recent.isEmpty
                ? Text(
                    AppLocalizations.of(context)!.noLogsAvailable,
                    style: AppTypography.codeMono.copyWith(
                      color: context.chroma.textSecondary,
                    ),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final line in recent)
                        Builder(
                          builder: (context) {
                            final parsed = parseLogPreviewLine(line);
                            return Padding(
                              padding: const EdgeInsetsDirectional.only(
                                bottom: 4,
                              ),
                              child: Row(
                                children: [
                                  SizedBox(
                                    width: 48,
                                    child: Text(
                                      parsed.level,
                                      style: AppTypography.metaMono.copyWith(
                                        color: parsed.level == 'ERROR'
                                            ? context.chroma.danger
                                            : parsed.level == 'WARN'
                                            ? context.chroma.warning
                                            : context.chroma.success,
                                      ),
                                    ),
                                  ),
                                  Expanded(
                                    child: Text(
                                      parsed.message,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: AppTypography.codeMono.copyWith(
                                        color: context.chroma.textSecondary,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}
