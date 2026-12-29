// SPDX-License-Identifier: MIT
/// Sync scheduler settings
class SyncScheduleSettings {
  /// Whether automatic sync is enabled
  final bool enabled;

  /// Minimum interval between syncs (in minutes)
  final int intervalMinutes;

  /// Only sync on WiFi
  final bool wifiOnly;

  const SyncScheduleSettings({
    this.enabled = true,
    this.intervalMinutes = 15,
    this.wifiOnly = false,
  });
}
