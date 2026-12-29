// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import '../../core/config/app_icons.dart';

/// All features in the app, split between free and premium (Pro) tiers.
/// Free features are always available. Premium features require a Pro
/// subscription, active trial, or promotional access.
enum PremiumFeature {
  /// Cloud sync across devices via Supabase
  cloudSync(
    'Cloud Sync',
    'cloudSync',
    AppIcons.cloudSyncOutlined,
    isFree: false,
  ),

  /// Offline and recovery alerts for the owner's server.
  serverAlerts(
    'Server-down alerts',
    'serverAlertSettingTitle',
    AppIcons.notifications,
    isFree: false,
  ),

  /// AI web search with citations
  webSearch('Web Search', 'webSearch', AppIcons.travelExplore, isFree: true),

  /// Google Drive backup
  googleDriveBackup(
    'Google Drive Backup',
    'googleDriveBackup',
    AppIcons.backupOutlined,
    isFree: true,
  ),

  /// Local file backup/export (full database backup)
  localBackup(
    'Local Backup',
    'localBackup',
    AppIcons.saveOutlined,
    isFree: true,
  ),

  /// Export individual chats to various formats (PDF/JSON/MD)
  chatExport(
    'Chat Export',
    'chatExport',
    AppIcons.downloadOutlined,
    isFree: true,
  ),

  /// App lock with PIN/biometric
  appLock('App Lock', 'appLock', AppIcons.lockOutline, isFree: true),

  /// Zero Data Retention mode
  zeroDataRetention(
    'Zero Data Retention',
    'zeroDataRetention',
    AppIcons.shieldOutlined,
    isFree: true,
  ),

  /// Conversation folders
  folders('Folders', 'folders', AppIcons.folderOutlined, isFree: true),

  /// Custom system prompts (built-in remain free)
  customSystemPrompts(
    'Custom System Prompts',
    'customSystemPrompts',
    AppIcons.psychologyOutlined,
    isFree: true,
  ),

  /// Usage statistics dashboard
  usageStats(
    'Usage Statistics',
    'usageStats',
    AppIcons.analytics,
    isFree: true,
  );

  /// Display name for the feature
  final String displayName;

  /// Key for localization lookup
  final String localizationKey;

  /// Icon representing the feature
  final IconData icon;

  /// Whether this feature is available for free (no Pro required)
  final bool isFree;

  /// Whether this feature requires Pro subscription
  bool get isPaid => !isFree;

  const PremiumFeature(
    this.displayName,
    this.localizationKey,
    this.icon, {
    required this.isFree,
  });

  /// Get localized display name.
  /// Currently returns the English displayName as premium feature names
  /// are kept consistent across languages for brand recognition.
  String getLocalizedName(BuildContext context) {
    // Feature names are intentionally not localized to maintain consistency
    // across app stores and marketing materials.
    return displayName;
  }

  /// Get a short description of the feature for upgrade prompts
  String get description {
    switch (this) {
      case PremiumFeature.cloudSync:
        return 'Sync your chats across all your devices';
      case PremiumFeature.serverAlerts:
        return 'Get notified when your server goes offline or recovers';
      case PremiumFeature.webSearch:
        return 'AI-powered web search with citations';
      case PremiumFeature.googleDriveBackup:
        return 'Backup your data to Google Drive';
      case PremiumFeature.localBackup:
        return 'Export and import local backups';
      case PremiumFeature.chatExport:
        return 'Export chats as PDF, JSON, Markdown';
      case PremiumFeature.appLock:
        return 'Secure app with PIN or biometrics';
      case PremiumFeature.zeroDataRetention:
        return 'Use only privacy-first AI models';
      case PremiumFeature.folders:
        return 'Organize conversations into folders';
      case PremiumFeature.customSystemPrompts:
        return 'Create your own system prompts';
      case PremiumFeature.usageStats:
        return 'View detailed usage statistics';
    }
  }
}

/// Extension to get all features for display
extension PremiumFeatureList on PremiumFeature {
  /// Get all features as a list
  static List<PremiumFeature> get all => PremiumFeature.values;

  /// Features that require Pro subscription
  static List<PremiumFeature> get paidFeatures =>
      PremiumFeature.values.where((f) => f.isPaid).toList();

  /// Features available for free
  static List<PremiumFeature> get freeFeatures =>
      PremiumFeature.values.where((f) => f.isFree).toList();

  /// Group features by category for organized display
  static Map<String, List<PremiumFeature>> get byCategory => {
    'Sync & Backup': [
      PremiumFeature.cloudSync,
      PremiumFeature.googleDriveBackup,
      PremiumFeature.localBackup,
      PremiumFeature.chatExport,
    ],
    'Privacy & Security': [
      PremiumFeature.appLock,
      PremiumFeature.zeroDataRetention,
    ],
    'Organization': [
      PremiumFeature.folders,
      PremiumFeature.customSystemPrompts,
    ],
    'Features': [PremiumFeature.webSearch, PremiumFeature.usageStats],
  };
}
