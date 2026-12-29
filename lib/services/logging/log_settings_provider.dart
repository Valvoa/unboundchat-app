// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_logger.dart';
import 'log_events.dart';
import 'log_fields.dart';

/// User-facing log groups that consolidate technical categories
enum LogGroup { essential, troubleshooting, analytics, debug }

/// Maps user-friendly groups to technical log categories
class LogGroupMapping {
  static const Map<LogGroup, Set<LogCategory>> groupCategories = {
    LogGroup.essential: {LogCategory.general},
    LogGroup.troubleshooting: {
      LogCategory.api,
      LogCategory.model,
      LogCategory.chat,
      LogCategory.sync,
      LogCategory.backup,
      LogCategory.agent,
      LogCategory.tools,
    },
    LogGroup.analytics: {LogCategory.ui, LogCategory.storage},
    LogGroup.debug: {LogCategory.performance, LogCategory.auth},
  };

  /// Get the user-facing group for a technical category
  static LogGroup? getGroupForCategory(LogCategory category) {
    for (final entry in groupCategories.entries) {
      if (entry.value.contains(category)) {
        return entry.key;
      }
    }
    return null;
  }
}

/// Available retention periods for log cleanup
enum LogRetentionPeriod {
  twentyFourHours('24 hours', Duration(hours: 24)),
  threeDays('3 days', Duration(days: 3)),
  sevenDays('7 days', Duration(days: 7)),
  thirtyDays('30 days', Duration(days: 30)),
  forever('Forever', Duration.zero);

  final String displayName;
  final Duration duration;
  const LogRetentionPeriod(this.displayName, this.duration);

  /// The single source of truth for the retention default.
  ///
  /// Three call sites resolve this independently (settings, the logger's own
  /// pre-container load, and the cleanup service). They must agree, or
  /// cleanup silently prunes on a different schedule than the UI reports.
  static const LogRetentionPeriod defaultPeriod = sevenDays;

  /// Returns true if logs should be cleaned up (not forever)
  bool get shouldCleanup => this != LogRetentionPeriod.forever;

  /// Calculate the cutoff date based on the retention period
  DateTime get cutoffDate => DateTime.now().subtract(duration);
}

/// Settings state for log configuration
class LogSettings {
  final bool loggingEnabled;
  final bool essentialEnabled;
  final bool troubleshootingEnabled;
  final bool analyticsEnabled;
  final bool debugEnabled;
  final LogRetentionPeriod retentionPeriod;

  /// Defaults: essential and content-free troubleshooting detail on.
  ///
  /// Retention defaults to the shared seven-day product policy.
  const LogSettings({
    this.loggingEnabled = true,
    this.essentialEnabled = true,
    this.troubleshootingEnabled = true,
    this.analyticsEnabled = false,
    this.debugEnabled = false,
    this.retentionPeriod = LogRetentionPeriod.defaultPeriod,
  });

  /// Both pre-container startup and Riverpod use the same absence policy.
  /// A stored false is an explicit choice and must survive an upgrade.
  factory LogSettings.fromPreferences(SharedPreferences prefs) {
    const defaults = LogSettings();
    final retentionIndex =
        prefs.getInt('log_retention_period') ?? defaults.retentionPeriod.index;
    return LogSettings(
      loggingEnabled:
          prefs.getBool('log_logging_enabled') ?? defaults.loggingEnabled,
      essentialEnabled:
          prefs.getBool('log_essential_enabled') ?? defaults.essentialEnabled,
      troubleshootingEnabled:
          prefs.getBool('log_troubleshooting_enabled') ??
          defaults.troubleshootingEnabled,
      analyticsEnabled:
          prefs.getBool('log_analytics_enabled') ?? defaults.analyticsEnabled,
      debugEnabled: prefs.getBool('log_debug_enabled') ?? defaults.debugEnabled,
      retentionPeriod:
          LogRetentionPeriod.values[retentionIndex.clamp(
            0,
            LogRetentionPeriod.values.length - 1,
          )],
    );
  }

  LogSettings copyWith({
    bool? loggingEnabled,
    bool? essentialEnabled,
    bool? troubleshootingEnabled,
    bool? analyticsEnabled,
    bool? debugEnabled,
    LogRetentionPeriod? retentionPeriod,
  }) {
    return LogSettings(
      loggingEnabled: loggingEnabled ?? this.loggingEnabled,
      essentialEnabled: essentialEnabled ?? this.essentialEnabled,
      troubleshootingEnabled:
          troubleshootingEnabled ?? this.troubleshootingEnabled,
      analyticsEnabled: analyticsEnabled ?? this.analyticsEnabled,
      debugEnabled: debugEnabled ?? this.debugEnabled,
      retentionPeriod: retentionPeriod ?? this.retentionPeriod,
    );
  }

  /// Check if a specific log group is enabled
  bool isGroupEnabled(LogGroup group) {
    if (!loggingEnabled) return false;

    switch (group) {
      case LogGroup.essential:
        return essentialEnabled;
      case LogGroup.troubleshooting:
        return troubleshootingEnabled;
      case LogGroup.analytics:
        return analyticsEnabled;
      case LogGroup.debug:
        return debugEnabled;
    }
  }

  /// Check whether an entry should be written, by category and level.
  ///
  /// The group toggles used to decide *whether a subsystem was logged at all*,
  /// with only [LogCategory.general] enabled by default. That meant a stock
  /// install discarded every sync, api, chat, backup and agent line below
  /// error level, so a user-submitted export contained almost nothing — the
  /// single largest cause of undiagnosable bug reports after the write path
  /// itself.
  ///
  /// The groups now gate *verbosity* instead: info and above are written for
  /// every category whenever logging is on, and the group toggles control
  /// which subsystems additionally emit debug-level detail. Suppressing whole
  /// subsystems bought no privacy — entries are redacted and bounded at write
  /// time regardless — and cost all diagnosability.
  bool shouldLog(LogCategory? category, LogLevel level) {
    // "Disabled" mutes debug, info, and warning chatter. Errors are always
    // kept so failures reported from the field remain diagnosable.
    if (!loggingEnabled) {
      return level == LogLevel.error;
    }

    // Errors are always retained, whatever the toggles say.
    if (level == LogLevel.error) {
      return true;
    }

    if (level != LogLevel.debug) {
      return essentialEnabled;
    }

    // Debug detail follows the enabled group.
    if (!debugEnabled && category == null) return false;
    if (category == null) return true;

    final group = LogGroupMapping.getGroupForCategory(category);
    if (group == null) return debugEnabled;

    return isGroupEnabled(group);
  }
}

/// Notifier for log settings
class LogSettingsNotifier extends Notifier<LogSettings> {
  static const _loggingEnabledKey = 'log_logging_enabled';
  static const _essentialEnabledKey = 'log_essential_enabled';
  static const _troubleshootingEnabledKey = 'log_troubleshooting_enabled';
  static const _analyticsEnabledKey = 'log_analytics_enabled';
  static const _debugEnabledKey = 'log_debug_enabled';
  static const _retentionPeriodKey = 'log_retention_period';
  static const _lastCleanupKey = 'log_last_cleanup';
  int _settingsRevision = 0;

  @override
  LogSettings build() {
    final loadRevision = _settingsRevision;
    _loadSettings(loadRevision);
    // Startup has already restored the logger's preferences. Reusing that
    // snapshot prevents a transient default from overriding an explicit opt-out.
    return AppLogger.instance.settings;
  }

  Future<void> _loadSettings(int loadRevision) async {
    try {
      final prefs = await SharedPreferences.getInstance();

      // A newer user choice wins over the snapshot from this load.
      if (loadRevision != _settingsRevision) return;
      state = LogSettings.fromPreferences(prefs);
    } catch (error) {
      if (loadRevision == _settingsRevision) {
        state = state.copyWith(troubleshootingEnabled: false);
      }
      AppLogger.instance.event(
        LogEvents.settingsLogModeDegraded,
        fields: {
          'phase': LogValue.token('settings_load'),
          'errorCode': LogValue.errorCode(
            stableDiagnosticErrorCode(error, 'storage'),
          ),
        },
        error: error,
        releaseVisible: true,
      );
    }
  }

  Future<void> setLoggingEnabled(bool enabled) async {
    _settingsRevision++;
    state = state.copyWith(loggingEnabled: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_loggingEnabledKey, enabled);
  }

  Future<void> setEssentialEnabled(bool enabled) async {
    _settingsRevision++;
    state = state.copyWith(essentialEnabled: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_essentialEnabledKey, enabled);
  }

  Future<void> setTroubleshootingEnabled(bool enabled) async {
    _settingsRevision++;
    state = state.copyWith(troubleshootingEnabled: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_troubleshootingEnabledKey, enabled);
  }

  Future<void> setAnalyticsEnabled(bool enabled) async {
    _settingsRevision++;
    state = state.copyWith(analyticsEnabled: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_analyticsEnabledKey, enabled);
  }

  Future<void> setDebugEnabled(bool enabled) async {
    _settingsRevision++;
    state = state.copyWith(debugEnabled: enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_debugEnabledKey, enabled);
  }

  Future<void> setRetentionPeriod(LogRetentionPeriod period) async {
    _settingsRevision++;
    state = state.copyWith(retentionPeriod: period);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_retentionPeriodKey, period.index);
  }

  /// Get the last cleanup timestamp
  static Future<DateTime?> getLastCleanup() async {
    final prefs = await SharedPreferences.getInstance();
    final timestamp = prefs.getInt(_lastCleanupKey);
    if (timestamp == null) return null;
    return DateTime.fromMillisecondsSinceEpoch(timestamp);
  }

  /// Update the last cleanup timestamp
  static Future<void> setLastCleanup(DateTime time) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_lastCleanupKey, time.millisecondsSinceEpoch);
  }

  /// Enable all log groups
  Future<void> enableAll() async {
    _settingsRevision++;
    state = state.copyWith(
      loggingEnabled: true,
      essentialEnabled: true,
      troubleshootingEnabled: true,
      analyticsEnabled: true,
      debugEnabled: true,
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_loggingEnabledKey, true);
    await prefs.setBool(_essentialEnabledKey, true);
    await prefs.setBool(_troubleshootingEnabledKey, true);
    await prefs.setBool(_analyticsEnabledKey, true);
    await prefs.setBool(_debugEnabledKey, true);
  }

  /// Disable all log groups except essential errors
  Future<void> disableAll() async {
    _settingsRevision++;
    state = state.copyWith(loggingEnabled: false);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_loggingEnabledKey, false);
  }
}

/// Provider for log settings
final logSettingsProvider = NotifierProvider<LogSettingsNotifier, LogSettings>(
  LogSettingsNotifier.new,
);
