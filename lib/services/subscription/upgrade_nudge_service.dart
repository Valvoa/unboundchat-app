// SPDX-License-Identifier: MIT
import 'package:shared_preferences/shared_preferences.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'premium_features.dart';

/// Tracks app opens and nudge state to decide when to show
/// upgrade prompts to free users.
class UpgradeNudgeService {
  static const _keyAppOpenCount = 'nudge_app_open_count';
  static const _keyLastShownAt = 'nudge_last_shown_at';
  static const _keyDismissCount = 'nudge_dismiss_count';
  static const _keyLastFeatureIndex = 'nudge_last_feature_index';
  static const _keyLaunchPromptLastShownAt =
      'nudge_launch_prompt_last_shown_at';

  /// Minimum app opens before showing launch prompt
  static const int _launchPromptMinOpens = 5;

  /// Minimum days between launch prompts
  static const int _launchPromptCooldownDays = 3;

  /// Maximum times user can dismiss before we stop showing
  static const int _maxDismissals = 15;

  /// Minimum app opens before showing nudge banner
  static const int _bannerMinOpens = 3;

  /// Show banner every N-th open
  static const int _bannerOpenInterval = 5;

  /// Minimum hours between banner appearances
  static const int _bannerCooldownHours = 24;

  /// Record an app open. Call once per cold start.
  Future<void> recordAppOpen() async {
    final prefs = await SharedPreferences.getInstance();
    final current = prefs.getInt(_keyAppOpenCount) ?? 0;
    await prefs.setInt(_keyAppOpenCount, current + 1);

    AppLogger.instance.event(
      LogEvents.subscriptionNudgeTrace,
      fields: {
        'phase': LogValue.token('app_open'),
        'count': LogValue.count(current + 1),
      },
    );
  }

  /// Whether to show the periodic app-launch upgrade dialog.
  ///
  /// True when:
  /// - User is not Pro
  /// - Subscriptions enabled
  /// - App opens >= [_launchPromptMinOpens]
  /// - >= [_launchPromptCooldownDays] since last prompt
  /// - Dismissed < [_maxDismissals] times
  Future<bool> shouldShowLaunchPrompt({
    required bool isPro,
    required bool subsEnabled,
  }) async {
    if (isPro) return false;
    if (!subsEnabled) return false;

    final prefs = await SharedPreferences.getInstance();

    final opens = prefs.getInt(_keyAppOpenCount) ?? 0;
    if (opens < _launchPromptMinOpens) return false;

    final dismissals = prefs.getInt(_keyDismissCount) ?? 0;
    if (dismissals >= _maxDismissals) return false;

    final lastShownStr = prefs.getString(_keyLaunchPromptLastShownAt);
    if (lastShownStr != null) {
      final lastShown = DateTime.tryParse(lastShownStr);
      if (lastShown != null) {
        final daysSince = DateTime.now().difference(lastShown).inDays;
        if (daysSince < _launchPromptCooldownDays) return false;
      }
    }

    return true;
  }

  /// Whether to show the inline nudge banner on conversations
  /// list.
  ///
  /// True when:
  /// - User is not Pro
  /// - Subscriptions enabled
  /// - App opens >= [_bannerMinOpens]
  /// - Current open is a multiple of [_bannerOpenInterval]
  /// - >= [_bannerCooldownHours] since last shown
  Future<bool> shouldShowNudgeBanner({
    required bool isPro,
    required bool subsEnabled,
  }) async {
    if (isPro) return false;
    if (!subsEnabled) return false;

    final prefs = await SharedPreferences.getInstance();

    final opens = prefs.getInt(_keyAppOpenCount) ?? 0;
    if (opens < _bannerMinOpens) return false;
    if (opens % _bannerOpenInterval != 0) return false;

    final lastShownStr = prefs.getString(_keyLastShownAt);
    if (lastShownStr != null) {
      final lastShown = DateTime.tryParse(lastShownStr);
      if (lastShown != null) {
        final hoursSince = DateTime.now().difference(lastShown).inHours;
        if (hoursSince < _bannerCooldownHours) return false;
      }
    }

    return true;
  }

  /// Get the next paid feature to highlight in the nudge
  /// banner. Cycles through [PremiumFeatureList.paidFeatures], skipping
  /// every feature in [exclude] (paid features that are not on offer yet).
  Future<PremiumFeature> getNextHighlightFeature({
    Set<PremiumFeature> exclude = const {},
  }) async {
    final paid = PremiumFeatureList.paidFeatures
        .where((feature) => !exclude.contains(feature))
        .toList();
    if (paid.isEmpty) return PremiumFeature.cloudSync;

    final prefs = await SharedPreferences.getInstance();
    final lastIndex = prefs.getInt(_keyLastFeatureIndex) ?? -1;
    final nextIndex = (lastIndex + 1) % paid.length;
    await prefs.setInt(_keyLastFeatureIndex, nextIndex);

    return paid[nextIndex];
  }

  /// Record that the user dismissed a nudge (banner or dialog).
  Future<void> recordDismissed() async {
    final prefs = await SharedPreferences.getInstance();
    final current = prefs.getInt(_keyDismissCount) ?? 0;
    await prefs.setInt(_keyDismissCount, current + 1);
    await prefs.setString(_keyLastShownAt, DateTime.now().toIso8601String());

    AppLogger.instance.event(
      LogEvents.subscriptionNudgeTrace,
      fields: {
        'phase': LogValue.token('dismissed'),
        'count': LogValue.count(current + 1),
      },
    );
  }

  /// Record that the launch prompt was shown.
  Future<void> recordLaunchPromptShown() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _keyLaunchPromptLastShownAt,
      DateTime.now().toIso8601String(),
    );
    // Also count as a general dismissal to respect
    // the global cap
    await recordDismissed();
  }
}
