// SPDX-License-Identifier: MIT
import 'dart:convert';

/// Settings for usage budget alerts and limits.
class BudgetSettings {
  /// Whether the account-scoped persisted settings have been read.
  final bool isResolved;

  /// Daily spending limit in USD (null = no limit)
  final double? dailyLimit;

  /// Weekly spending limit in USD (null = no limit)
  final double? weeklyLimit;

  /// Monthly spending limit in USD (null = no limit)
  final double? monthlyLimit;

  /// Threshold (0.0-1.0) at which to show warning alert
  /// Default is 0.8 (80%)
  final double alertThreshold;

  /// Whether to block API calls when budget is exceeded
  final bool blockOnExceed;

  const BudgetSettings({
    this.isResolved = true,
    this.dailyLimit,
    this.weeklyLimit,
    this.monthlyLimit,
    this.alertThreshold = 0.8,
    this.blockOnExceed = false,
  });

  /// Create from JSON map
  factory BudgetSettings.fromJson(Map<String, dynamic> json) {
    return BudgetSettings(
      isResolved: true,
      dailyLimit: (json['dailyLimit'] as num?)?.toDouble(),
      weeklyLimit: (json['weeklyLimit'] as num?)?.toDouble(),
      monthlyLimit: (json['monthlyLimit'] as num?)?.toDouble(),
      alertThreshold: (json['alertThreshold'] as num?)?.toDouble() ?? 0.8,
      blockOnExceed: json['blockOnExceed'] as bool? ?? false,
    );
  }

  /// Convert to JSON map
  Map<String, dynamic> toJson() {
    return {
      'dailyLimit': dailyLimit,
      'weeklyLimit': weeklyLimit,
      'monthlyLimit': monthlyLimit,
      'alertThreshold': alertThreshold,
      'blockOnExceed': blockOnExceed,
    };
  }

  /// Encode to JSON string
  String encode() => jsonEncode(toJson());

  /// Decode from JSON string
  static BudgetSettings decode(String jsonStr) {
    return BudgetSettings.fromJson(jsonDecode(jsonStr) as Map<String, dynamic>);
  }

  /// Create a copy with updated fields
  BudgetSettings copyWith({
    bool? isResolved,
    double? dailyLimit,
    double? weeklyLimit,
    double? monthlyLimit,
    double? alertThreshold,
    bool? blockOnExceed,
    bool clearDailyLimit = false,
    bool clearWeeklyLimit = false,
    bool clearMonthlyLimit = false,
  }) {
    return BudgetSettings(
      isResolved: isResolved ?? this.isResolved,
      dailyLimit: clearDailyLimit ? null : (dailyLimit ?? this.dailyLimit),
      weeklyLimit: clearWeeklyLimit ? null : (weeklyLimit ?? this.weeklyLimit),
      monthlyLimit: clearMonthlyLimit
          ? null
          : (monthlyLimit ?? this.monthlyLimit),
      alertThreshold: alertThreshold ?? this.alertThreshold,
      blockOnExceed: blockOnExceed ?? this.blockOnExceed,
    );
  }

  /// Zero is a supported hard cap; nonfinite and negative caps are unknown.
  bool get hasValidLimits => [
    dailyLimit,
    weeklyLimit,
    monthlyLimit,
  ].every((limit) => limit == null || (limit.isFinite && limit >= 0));

  /// Whether any budget limit is configured
  bool get hasLimits =>
      dailyLimit != null || weeklyLimit != null || monthlyLimit != null;

  /// Default settings with no limits
  static const BudgetSettings defaults = BudgetSettings();

  /// Safe startup state before account-scoped settings have loaded.
  static const BudgetSettings unresolved = BudgetSettings(isResolved: false);
}

/// Whether the current budget figures come from OpenRouter's API
/// (authoritative) or from local cost_events (fallback estimate).
enum BudgetSource { openRouter, local, unavailable }

class BudgetPeriodBounds {
  const BudgetPeriodBounds({
    required this.dayStart,
    required this.nextDay,
    required this.weekStart,
    required this.monthStart,
    required this.nextMonth,
  });

  final DateTime dayStart;
  final DateTime nextDay;
  final DateTime weekStart;
  final DateTime monthStart;
  final DateTime nextMonth;
}

BudgetPeriodBounds utcBudgetPeriodBounds(DateTime value) {
  final utc = value.toUtc();
  final dayStart = DateTime.utc(utc.year, utc.month, utc.day);
  final monthStart = DateTime.utc(utc.year, utc.month, 1);
  return BudgetPeriodBounds(
    dayStart: dayStart,
    nextDay: DateTime.utc(dayStart.year, dayStart.month, dayStart.day + 1),
    weekStart: DateTime.utc(
      dayStart.year,
      dayStart.month,
      dayStart.day - (dayStart.weekday - 1),
    ),
    monthStart: monthStart,
    nextMonth: DateTime.utc(monthStart.year, monthStart.month + 1, 1),
  );
}

/// Budget status levels
enum BudgetStatus {
  /// Under budget, no warnings
  ok,

  /// Approaching budget limit (warning threshold reached)
  warning,

  /// Budget limit exceeded
  exceeded,

  /// Authoritative OpenRouter spend could not be refreshed.
  unavailable,
}

/// Admission failure for a user-paid or autonomous paid generation.
final class BudgetExceededException implements Exception {
  const BudgetExceededException(this.message);

  final String message;

  @override
  String toString() => message;
}
