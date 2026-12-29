// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

final syncUnlockNudgeServiceProvider = Provider<SyncUnlockNudgeService>(
  (_) => SyncUnlockNudgeService(),
);

final syncUnlockNudgeEpochProvider =
    NotifierProvider<SyncUnlockNudgeEpoch, int>(SyncUnlockNudgeEpoch.new);

/// Revision counter that re-triggers a cadence re-evaluation.
///
/// [SyncUnlockNudgeService] state lives in SharedPreferences, which Riverpod
/// cannot observe. Bumping this after a recorded prompt or skip is what makes
/// the prompt host re-read the cadence instead of holding a stale decision for
/// the rest of the session.
class SyncUnlockNudgeEpoch extends Notifier<int> {
  @override
  int build() => 0;

  void bump() => state++;
}

/// Persists the cadence for automatic sync-unlock prompts.
///
/// The first observation of a new locked episode is immediate. After a skip,
/// both the launch interval and wall-clock interval must pass. Inline locked
/// indicators are intentionally independent of this service.
class SyncUnlockNudgeService {
  SyncUnlockNudgeService({DateTime Function()? now})
    : _now = now ?? DateTime.now;

  static const String _keyAppOpenCount = 'sync_unlock_nudge_app_open_count';
  static const String _keyLockActive = 'sync_unlock_nudge_lock_active';
  static const String _keyLastPromptOpen = 'sync_unlock_nudge_last_prompt_open';
  static const String _keyLastPromptAt = 'sync_unlock_nudge_last_prompt_at';
  static const String _keyDismissCount = 'sync_unlock_nudge_dismiss_count';

  /// A skipped modal can return no sooner than the third later app launch.
  static const int repromptLaunchInterval = 3;

  /// A skipped modal can return no sooner than three days later.
  static const Duration minimumPromptInterval = Duration(days: 3);

  /// Automatic modal reminders stop after eight skips for one locked episode.
  static const int maxDismissals = 8;

  final DateTime Function() _now;

  Future<void> recordAppOpen() async {
    final preferences = await SharedPreferences.getInstance();
    final opens = preferences.getInt(_keyAppOpenCount) ?? 0;
    await preferences.setInt(_keyAppOpenCount, opens + 1);
  }

  Future<bool> shouldShowPrompt() async {
    final preferences = await SharedPreferences.getInstance();
    if (preferences.getBool(_keyLockActive) != true) {
      await preferences.setBool(_keyLockActive, true);
      return true;
    }

    final dismissals = preferences.getInt(_keyDismissCount) ?? 0;
    if (dismissals >= maxDismissals) return false;

    final lastPromptOpen = preferences.getInt(_keyLastPromptOpen);
    final lastPromptAtRaw = preferences.getString(_keyLastPromptAt);
    final lastPromptAt = lastPromptAtRaw == null
        ? null
        : DateTime.tryParse(lastPromptAtRaw);
    if (lastPromptOpen == null || lastPromptAt == null) return true;

    final opens = preferences.getInt(_keyAppOpenCount) ?? 0;
    if (opens - lastPromptOpen < repromptLaunchInterval) return false;
    return !_now().isBefore(lastPromptAt.add(minimumPromptInterval));
  }

  Future<void> recordPromptShown() async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.setBool(_keyLockActive, true);
    await preferences.setInt(
      _keyLastPromptOpen,
      preferences.getInt(_keyAppOpenCount) ?? 0,
    );
    await preferences.setString(_keyLastPromptAt, _now().toIso8601String());
  }

  Future<void> recordDismissed() async {
    final preferences = await SharedPreferences.getInstance();
    final dismissals = preferences.getInt(_keyDismissCount) ?? 0;
    await preferences.setInt(_keyDismissCount, dismissals + 1);
  }

  Future<void> recordResolved() async {
    final preferences = await SharedPreferences.getInstance();
    await preferences.remove(_keyLockActive);
    await preferences.remove(_keyLastPromptOpen);
    await preferences.remove(_keyLastPromptAt);
    await preferences.remove(_keyDismissCount);
  }
}
