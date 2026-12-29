// SPDX-License-Identifier: MIT
/// Account balance and usage information from OpenRouter.
class OpenRouterBalance {
  final String? label;
  final double? limit;
  final double? limitRemaining;
  final double usage;
  final double usageDaily;
  final double usageWeekly;
  final double usageMonthly;
  final bool isFreeTier;

  const OpenRouterBalance({
    this.label,
    this.limit,
    this.limitRemaining,
    required this.usage,
    required this.usageDaily,
    required this.usageWeekly,
    required this.usageMonthly,
    required this.isFreeTier,
  });

  factory OpenRouterBalance.fromJson(Map<String, dynamic> json) {
    return OpenRouterBalance(
      label: json['label'] as String?,
      limit: (json['limit'] as num?)?.toDouble(),
      limitRemaining: (json['limit_remaining'] as num?)?.toDouble(),
      usage: (json['usage'] as num?)?.toDouble() ?? 0.0,
      usageDaily: (json['usage_daily'] as num?)?.toDouble() ?? 0.0,
      usageWeekly: (json['usage_weekly'] as num?)?.toDouble() ?? 0.0,
      usageMonthly: (json['usage_monthly'] as num?)?.toDouble() ?? 0.0,
      isFreeTier: json['is_free_tier'] as bool? ?? true,
    );
  }

  /// Get the available balance (limit - usage, or just remaining if set).
  double? get availableBalance {
    if (limitRemaining != null) return limitRemaining;
    if (limit != null) return limit! - usage;
    return null;
  }

  /// Check if the account has unlimited credits.
  bool get isUnlimited => limit == null;
}
