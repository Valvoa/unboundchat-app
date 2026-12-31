// SPDX-License-Identifier: MIT
import 'sections/support_section.dart';
import 'sections/danger_zone_section.dart';
import 'sections/security_privacy_section.dart';
import 'sections/data_section.dart';
import 'sections/model_routing_section.dart';
import 'sections/connectors_section.dart';
import 'sections/account_section.dart';
import 'sections/about_section.dart';
import 'sections/api_keys_section.dart';
import 'sections/chat_section.dart';
import 'sections/appearance_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../../../core/config/app_config.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../services/storage/secure_storage_service.dart';
import '../../../../services/sync/sync_providers.dart';
import '../../../subscription/presentation/screens/device_management_screen.dart';
import '../screens/api_key_setup_screen.dart';
import 'sections/notifications_section.dart';
import 'settings_scaffold.dart';
import '../screens/advanced_settings_screen.dart';
import '../screens/app_lock_settings_screen.dart';
import '../screens/backup_settings_screen.dart';
import '../screens/google_connector_settings_screen.dart';
import '../screens/log_settings_screen.dart';
import '../screens/stats_screen.dart';
import '../screens/sync_settings_screen.dart';
import '../../../../features/agent/presentation/settings/runtime_agent_settings_screen.dart';
import '../../../../features/hermes/presentation/screens/hermes_management_screen.dart';
import '../../../../features/models/presentation/screens/model_selection_screen.dart';
import '../../../../features/projects/presentation/screens/projects_screen.dart';
import '../../../../features/subscription/presentation/screens/subscription_screen.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/typography.dart';
import '../../../assistant_hub/presentation/screens/assistant_hub_screen.dart';

/// Searchable setting item
class SettingsItem {
  final String id;
  final IconData icon;
  final String Function(AppLocalizations l10n) titleBuilder;
  final String Function(AppLocalizations l10n)? subtitleBuilder;
  final List<String> Function(AppLocalizations l10n) keywordsBuilder;
  final Widget Function() screenBuilder;

  const SettingsItem({
    required this.id,
    required this.icon,
    required this.titleBuilder,
    this.subtitleBuilder,
    required this.keywordsBuilder,
    required this.screenBuilder,
  });

  /// The title shown for this item.
  String title(AppLocalizations l10n) => titleBuilder(l10n);

  /// The keywords this item matches.
  List<String> keywords(AppLocalizations l10n) => [
    ...keywordsBuilder(l10n),
    ...?_nestedTitles[id]?.call(l10n),
  ];
}

/// All searchable settings in the app
final List<SettingsItem> searchableSettings = [
  SettingsItem(
    id: 'model_routing',
    icon: AppIcons.router,
    titleBuilder: (l10n) => l10n.modelRoutingTitle,
    subtitleBuilder: (l10n) => l10n.advancedSettings,
    keywordsBuilder: (l10n) => [
      'OpenRouter',
      'Exacto',
      'precision',
      'quantization',
      l10n.modelRoutingExacto,
      l10n.modelRoutingNonQuantized,
      l10n.errorBoundaryTitle,
    ],
    screenBuilder: () => const AdvancedSettingsScreen(),
  ),
  ..._sectionEntries((l10n) => l10n.appearance, const AppearanceSection(), {
    'themeMode': (l10n) => l10n.themeMode,
    'accentColor': (l10n) => l10n.accentColor,
    'soundEffects': (l10n) => l10n.soundEffects,
    'language': (l10n) => l10n.language,
    'minimizeToTray': (l10n) => l10n.minimizeToTray,
  }),
  ..._sectionEntries((l10n) => l10n.chat, const ChatSection(), {
    'sshTargets': (l10n) => l10n.sshTargets,
    'assistantHub': (l10n) => l10n.assistantHub,
    'settingsVisualsTitle': (l10n) => l10n.settingsVisualsTitle,
  }),
  ..._sectionEntries((l10n) => l10n.aiApiKeys, const ApiKeysSection(), {
    'chatGptSubscriptionTitle': (l10n) => l10n.chatGptSubscriptionTitle,
    'selfHostedModels': (l10n) => l10n.selfHostedModels,
  }),
  ..._sectionEntries(
    (l10n) => l10n.notifications,
    const NotificationsSection(),
    {'agentRunNotifications': (l10n) => l10n.agentRunNotifications},
  ),
  ..._sectionEntries((l10n) => l10n.about, const AboutSection(), {
    'contactDeveloper': (l10n) => l10n.contactDeveloper,
    'helpImproveApp': (l10n) => l10n.helpImproveApp,
    'checkForUpdates': (l10n) => l10n.checkForUpdates,
    'version': (l10n) => l10n.version,
    'termsOfService': (l10n) => l10n.termsOfService,
    'privacyPolicy': (l10n) => l10n.privacyPolicy,
    'sourceCode': (l10n) => l10n.sourceCode,
  }),
  ..._sectionEntries((l10n) => l10n.account, const AccountSection(), {
    'anonymousAccount': (l10n) => l10n.anonymousAccount,
  }),
  ..._sectionEntries((l10n) => l10n.connectors, const ConnectorsSection(), {
    'mcpServers': (l10n) => l10n.mcpServers,
  }),
  ..._sectionEntries(
    (l10n) => l10n.modelRoutingTitle,
    const ModelRoutingSection(),
    {'helperModels': (l10n) => l10n.helperModels},
  ),
  ..._sectionEntries((l10n) => l10n.data, const DataSection(isDevMode: false), {
    'legacyGuestWorkspaceTitle': (l10n) => l10n.legacyGuestWorkspaceTitle,
    'autoDeleteEmptyChats': (l10n) => l10n.autoDeleteEmptyChats,
    'retentionPeriod': (l10n) => l10n.retentionPeriod,
    'excludeBookmarked': (l10n) => l10n.excludeBookmarked,
    'cleanUpNow': (l10n) => l10n.cleanUpNow,
    'budgetSettings': (l10n) => l10n.budgetSettings,
    'downloadLocationTitle': (l10n) => l10n.downloadLocationTitle,
    'downloadAskEveryTime': (l10n) => l10n.downloadAskEveryTime,
  }),
  ..._sectionEntries(
    (l10n) => l10n.securityAndPrivacy,
    const SecurityPrivacySection(),
    {
      'zeroDataRetention': (l10n) => l10n.zeroDataRetention,
      'aiSharingSettingsTitle': (l10n) => l10n.aiSharingSettingsTitle,
    },
  ),
  ..._sectionEntries((l10n) => l10n.dangerZone, const DangerZoneSection(), {
    'deleteAllConversations': (l10n) => l10n.deleteAllConversations,
    'deleteAccount': (l10n) => l10n.deleteAccount,
  }),
  ..._sectionEntries((l10n) => l10n.settingsSupport, const SupportSection(), {
    'tipJarTitle': (l10n) => l10n.tipJarTitle,
  }),
  SettingsItem(
    id: 'advanced_settings',
    icon: AppIcons.settingsOutlined,
    titleBuilder: (l10n) => l10n.advancedSettings,
    keywordsBuilder: (l10n) => ['advanced', l10n.advancedSettingsSubtitle],
    screenBuilder: () => const AdvancedSettingsScreen(),
  ),
  // API Keys
  SettingsItem(
    id: 'openrouter_api',
    icon: AppIcons.router,
    titleBuilder: (l10n) => l10n.openRouterApiKey,
    subtitleBuilder: (l10n) => l10n.apiKeys,
    keywordsBuilder: (l10n) => [
      'api',
      'key',
      'openrouter',
      'token',
      'authentication',
    ],
    screenBuilder: () =>
        const ApiKeySetupScreen(provider: ApiProvider.openRouter),
  ),
  SettingsItem(
    id: 'openai_api',
    icon: AppIcons.autoAwesome,
    titleBuilder: (l10n) => l10n.openAiApiKey,
    subtitleBuilder: (l10n) => l10n.apiKeys,
    keywordsBuilder: (l10n) => [
      'api',
      'key',
      'openai',
      'gpt',
      'token',
      'dalle',
      'whisper',
    ],
    screenBuilder: () => const ApiKeySetupScreen(provider: ApiProvider.openAi),
  ),
  SettingsItem(
    id: 'google_api',
    icon: AppIcons.gMobiledata,
    titleBuilder: (l10n) => l10n.googleApiKey,
    subtitleBuilder: (l10n) => l10n.apiKeys,
    keywordsBuilder: (l10n) => ['api', 'key', 'google', 'gemini', 'token'],
    screenBuilder: () => const ApiKeySetupScreen(provider: ApiProvider.google),
  ),
  SettingsItem(
    id: 'hermes',
    icon: AppIcons.bot,
    titleBuilder: (l10n) => l10n.hermesAgents,
    subtitleBuilder: (l10n) => l10n.apiKeys,
    keywordsBuilder: (l10n) => [
      'hermes',
      'relay',
      'agent',
      'gateway',
      'channel',
      'messenger',
    ],
    screenBuilder: () => const HermesManagementScreen(),
  ),
  // Account
  SettingsItem(
    id: 'subscription',
    icon: AppIcons.workspacePremium,
    titleBuilder: (l10n) => l10n.subscription,
    subtitleBuilder: (l10n) => l10n.account,
    keywordsBuilder: (l10n) => [
      'subscription',
      'pro',
      'premium',
      'upgrade',
      'plan',
      l10n.proFreeTrial,
      l10n.upgradeToPro,
      'payment',
    ],
    screenBuilder: () => const SubscriptionScreen(),
  ),
  SettingsItem(
    id: 'devices',
    icon: AppIcons.devices,
    titleBuilder: (l10n) => l10n.devices,
    subtitleBuilder: (l10n) => l10n.account,
    keywordsBuilder: (l10n) => [l10n.signedInDevices, 'devices', 'sessions'],
    screenBuilder: () => const DeviceManagementScreen(),
  ),
  // Chat
  SettingsItem(
    id: 'system_prompts',
    icon: AppIcons.psychologyOutlined,
    titleBuilder: (l10n) => l10n.runtimeSettingsPersonalitiesTitle,
    subtitleBuilder: (l10n) => l10n.chat,
    keywordsBuilder: (l10n) => [
      'system',
      'prompt',
      'instruction',
      'personality',
      'persona',
      'personalities',
      'tone',
      'style',
      'behavior',
    ],
    screenBuilder: () =>
        const AssistantHubScreen(initialTab: AssistantHubTab.personas),
  ),
  SettingsItem(
    id: 'agentic_chats',
    icon: AppIcons.autoAwesome,
    titleBuilder: (l10n) => l10n.agentModeBadge,
    subtitleBuilder: (l10n) => l10n.chat,
    keywordsBuilder: (l10n) => [
      'agent',
      'identity',
      'soul',
      'memory',
      'remember',
      'user profile',
      'profile',
      'learning',
      'background',
      'permissions',
      'autonomy',
      'ask every time',
      'semi-autonomous',
      'fully autonomous',
      'browser',
      'signed-in',
      'sign in',
      'sites',
      'forget',
      'citations',
      'sources',
      'images',
      'search',
    ],
    screenBuilder: () => const RuntimeAgentSettingsScreen(),
  ),
  SettingsItem(
    id: 'web_search_sources',
    icon: AppIcons.link,
    titleBuilder: (l10n) => l10n.agentSettingsShowSourcesSection,
    subtitleBuilder: (l10n) => l10n.agentModeBadge,
    keywordsBuilder: (l10n) => ['citations', 'sources', 'web search'],
    screenBuilder: () => const RuntimeAgentSettingsScreen(),
  ),
  SettingsItem(
    id: 'web_search_images',
    icon: AppIcons.image,
    titleBuilder: (l10n) => l10n.agentSettingsShowSearchImages,
    subtitleBuilder: (l10n) => l10n.agentModeBadge,
    keywordsBuilder: (l10n) => ['images', 'search images', 'web search'],
    screenBuilder: () => const RuntimeAgentSettingsScreen(),
  ),
  SettingsItem(
    id: 'skills',
    icon: AppIcons.autoAwesome,
    titleBuilder: (l10n) => l10n.agentRecipes,
    subtitleBuilder: (l10n) => l10n.chat,
    keywordsBuilder: (l10n) => [
      'agent',
      'recipe',
      'skill',
      'workflow',
      'instructions',
    ],
    screenBuilder: () =>
        const AssistantHubScreen(initialTab: AssistantHubTab.skills),
  ),
  SettingsItem(
    id: 'projects',
    icon: AppIcons.folderOpenOutlined,
    titleBuilder: (l10n) => l10n.projects,
    subtitleBuilder: (l10n) => l10n.chat,
    keywordsBuilder: (l10n) => [
      'project',
      'folder',
      'folders',
      'vault',
      'files',
      'workspace',
      'organize',
    ],
    screenBuilder: () => const ProjectsScreen(),
  ),
  SettingsItem(
    id: 'model_defaults',
    icon: AppIcons.tune,
    titleBuilder: (l10n) => l10n.modelDefaults,
    subtitleBuilder: (l10n) => l10n.chat,
    keywordsBuilder: (l10n) => [
      'model',
      'temperature',
      'tokens',
      'settings',
      'configure',
      'ai',
    ],
    screenBuilder: () => const ModelSelectionScreen(),
  ),
  // Data
  SettingsItem(
    id: 'stats',
    icon: AppIcons.barChart,
    titleBuilder: (l10n) => l10n.usageStatistics,
    subtitleBuilder: (l10n) => l10n.data,
    keywordsBuilder: (l10n) => [
      'stats',
      'statistics',
      'usage',
      'tokens',
      'cost',
      'balance',
    ],
    screenBuilder: () => const StatsScreen(),
  ),
  SettingsItem(
    id: 'backup',
    icon: AppIcons.backupOutlined,
    titleBuilder: (l10n) => l10n.backupAndRestore,
    subtitleBuilder: (l10n) => l10n.data,
    keywordsBuilder: (l10n) => [
      'backup',
      'restore',
      'export',
      'import',
      'google drive',
      'save',
    ],
    screenBuilder: () => const BackupSettingsScreen(),
  ),
  SettingsItem(
    id: 'agent_memories',
    icon: AppIcons.memory,
    titleBuilder: (l10n) => l10n.agentMemoryTitle,
    subtitleBuilder: (l10n) => l10n.data,
    keywordsBuilder: (l10n) => [
      'memory',
      'memories',
      'agent',
      'remember',
      'forget',
      'privacy',
      'export',
      'delete',
    ],
    screenBuilder: () =>
        const AssistantHubScreen(initialTab: AssistantHubTab.memories),
  ),
  SettingsItem(
    id: 'google_connectors',
    icon: AppIcons.link,
    titleBuilder: (l10n) => l10n.googleConnectorSettingsTitle,
    subtitleBuilder: (l10n) => l10n.connectors,
    keywordsBuilder: (l10n) => [
      'google',
      'connector',
      'drive',
      'gmail',
      'calendar',
      'contacts',
      'oauth',
      'account',
      'agent',
      'integration',
      'sign in',
      'login',
      'connect',
    ],
    screenBuilder: () => const GoogleConnectorSettingsScreen(),
  ),
  SettingsItem(
    id: 'sync',
    icon: AppIcons.cloudSyncOutlined,
    titleBuilder: (l10n) => l10n.syncSettings,
    subtitleBuilder: (l10n) => l10n.data,
    keywordsBuilder: (l10n) => ['sync', 'cloud', 'supabase', 'cross-device'],
    screenBuilder: () => const SyncSettingsScreen(),
  ),
  SettingsItem(
    id: 'notification_content_visibility',
    icon: AppIcons.notifications,
    titleBuilder: (l10n) => l10n.notificationShowDetailsTitle,
    subtitleBuilder: (l10n) => l10n.notifications,
    keywordsBuilder: (l10n) => [
      'notifications',
      'privacy',
      'anonymous',
      'details',
    ],
    screenBuilder: () => Builder(
      builder: (context) => SettingsScaffold(
        title: AppLocalizations.of(context)!.notifications,
        child: const NotificationsSection(),
      ),
    ),
  ),
  // Security
  SettingsItem(
    id: 'app_lock',
    icon: AppIcons.lockOutline,
    titleBuilder: (l10n) => l10n.appLock,
    subtitleBuilder: (l10n) => l10n.security,
    keywordsBuilder: (l10n) => [
      'lock',
      'pin',
      'biometric',
      'fingerprint',
      'face',
      'password',
      'security',
    ],
    screenBuilder: () => const AppLockSettingsScreen(),
  ),
  // Debug
  SettingsItem(
    id: 'logs',
    icon: AppIcons.bugReportOutlined,
    titleBuilder: (l10n) => l10n.logSettings,
    subtitleBuilder: (l10n) => l10n.about,
    keywordsBuilder: (l10n) => [
      'log',
      'debug',
      'troubleshoot',
      'error',
      'report',
    ],
    screenBuilder: () => const LogSettingsScreen(),
  ),
];

// Nested controls remain discoverable under the screen that owns them.
final _nestedTitles = <String, List<String> Function(AppLocalizations)>{
  'backup': (l10n) => [
    l10n.automaticBackups,
    l10n.backupAndRestore,
    l10n.backupLocation,
    l10n.backupTargetLocal,
    l10n.backupTargetNetworkShare,
    l10n.backupTargetS3,
    l10n.backupTargets,
    l10n.changeEncryptionPassword,
    l10n.creatingBackup,
    l10n.encryptBackup,
    l10n.enterCurrentPassword,
    l10n.enterNewPassword,
    l10n.enterSecurityKey,
    l10n.googleDrive,
    l10n.keepLast,
    l10n.networkShareRequireEncryption,
    l10n.networkShareRequireSigning,
    l10n.preferredTime,
    l10n.resetToDefault,
    l10n.restoreFromBackup,
    l10n.restoreFromFile,
    l10n.restoreWarning,
    l10n.restoringBackup,
    l10n.s3AllowInsecureHttp,
    l10n.s3PathStyle,
    l10n.setupEncryptionPassword,
    l10n.wifiOnly,
  ],
  'logs': (l10n) => [
    l10n.analyticsLogs,
    l10n.clearLogs,
    l10n.debugLogs,
    l10n.enableLogging,
    l10n.enablePerformanceMonitoring,
    l10n.essentialLogs,
    l10n.exportLogs,
    l10n.exportLogsFullDiagnostic,
    l10n.exportLogsMetadataOnly,
    l10n.keepLogsFor,
    l10n.logSettings,
    l10n.runCleanupNow,
    l10n.troubleshootingLogs,
    l10n.viewLogs,
  ],
  'app_lock': (l10n) => [
    l10n.appLockTitle,
    l10n.changePin,
    l10n.lockOnBackground,
  ],
  'google_connectors': (l10n) => [
    l10n.googleConnectorAccountTitle,
    l10n.googleConnectorAuthFailed,
    l10n.googleConnectorDisconnect,
    l10n.googleConnectorDisconnectTitle,
    l10n.googleConnectorPrivacyTitle,
    l10n.googleConnectorScopeTitle,
    l10n.googleConnectorSettingsTitle,
  ],
  'helperModels': (l10n) => [
    l10n.audioPlayback,
    l10n.audioTranscription,
    l10n.autoGenerateChatTitles,
    l10n.helperModels,
    l10n.selectHelperModel,
  ],
  'sync': (l10n) => [
    l10n.changePassphrase,
    l10n.encryptionConfigured,
    l10n.failed,
    l10n.forceResync,
    l10n.retry,
    l10n.syncAttachments,
    l10n.syncConflicts,
    l10n.syncError,
    l10n.syncSettings,
    l10n.wipeCloudData,
  ],
  'budgetSettings': (l10n) => [l10n.blockOnExceed, l10n.budgetSettings],
};

// The destination uses the shipped section, including its live state, platform
// guards, permissions and confirmation flows. Search never copies those actions.
List<SettingsItem> _sectionEntries(
  String Function(AppLocalizations) category,
  Widget section,
  Map<String, String Function(AppLocalizations)> titles,
) => [
  for (final entry in titles.entries)
    SettingsItem(
      id: entry.key,
      icon: AppIcons.settingsOutlined,
      titleBuilder: entry.value,
      subtitleBuilder: category,
      keywordsBuilder: (l10n) => [entry.value(AppLocalizationsEn())],
      screenBuilder: () => Builder(
        builder: (context) => SettingsScaffold(
          title: category(AppLocalizations.of(context)!),
          child: SingleChildScrollView(child: section),
        ),
      ),
    ),
];

/// Matches the current locale, English titles and the curated search aliases.
bool matchesSettingsQuery(
  SettingsItem setting,
  AppLocalizations l10n,
  String query,
) {
  final needle = query.trim().toLowerCase();
  return [
    setting.title(l10n),
    setting.title(AppLocalizationsEn()),
    ...setting.keywords(l10n),
    ...setting.keywords(AppLocalizationsEn()),
  ].any((value) {
    final haystack = value.toLowerCase();
    if (haystack.contains(needle)) return true;
    // Russian case endings change whole-word searches. Keep this deliberately
    // small: no roots shorter than four letters and no changes in other locales.
    if (l10n.localeName != 'ru') return false;
    final words = haystack.split(_settingsWordBoundary);
    final queryWords = needle
        .split(_settingsWordBoundary)
        .where((w) => w.isNotEmpty);
    return queryWords.isNotEmpty &&
        queryWords.every(
          (queryWord) => words.any(
            (word) =>
                word.startsWith(queryWord) ||
                _russianSearchRoot(word) == _russianSearchRoot(queryWord),
          ),
        );
  });
}

final _settingsWordBoundary = RegExp(r'[^a-zа-яё0-9]+');

String _russianSearchRoot(String word) {
  if (word.length < 5) return word;
  for (final ending in const [
    'ого',
    'ому',
    'ие',
    'ия',
    'ый',
    'ий',
    'ая',
    'ое',
    'ые',
    'ой',
  ]) {
    if (word.endsWith(ending) && word.length - ending.length >= 4) {
      return word.substring(0, word.length - ending.length);
    }
  }
  return word;
}

/// Search delegate for settings
class SettingsSearchDelegate extends SearchDelegate<SettingsItem?> {
  final AppLocalizations l10n;

  SettingsSearchDelegate({required this.l10n});

  @override
  String get searchFieldLabel => l10n.searchSettings;

  @override
  List<Widget> buildActions(BuildContext context) {
    return [
      if (query.isNotEmpty)
        IconButton(
          icon: const Icon(AppIcons.close),
          tooltip: MaterialLocalizations.of(context).deleteButtonTooltip,
          onPressed: () => query = '',
        ),
    ];
  }

  @override
  Widget buildLeading(BuildContext context) {
    return IconButton(
      icon: const Icon(AppIcons.arrowBack),
      tooltip: MaterialLocalizations.of(context).backButtonTooltip,
      onPressed: () => close(context, null),
    );
  }

  @override
  Widget buildResults(BuildContext context) {
    return _buildSearchResults(context);
  }

  @override
  Widget buildSuggestions(BuildContext context) {
    return _buildSearchResults(context);
  }

  Widget _buildSearchResults(BuildContext context) => Consumer(
    builder: (context, ref, _) => _buildVisibleSearchResults(
      context,
      isAuthenticated: ref.watch(isSyncAuthenticatedProvider),
    ),
  );

  Widget _buildVisibleSearchResults(
    BuildContext context, {
    required bool isAuthenticated,
  }) {
    if (query.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(AppIcons.search, size: 64, color: context.chroma.textTertiary),
            const SizedBox(height: 16),
            Text(
              l10n.typeToSearch,
              style: AppTypography.supporting.copyWith(
                color: context.chroma.textTertiary,
              ),
            ),
          ],
        ),
      );
    }

    final results = searchableSettings.where((setting) {
      // Subscription is unreachable on Apple pure BYOK builds.
      if (setting.id == 'subscription' && !AppConfig.kSubscriptionsEnabled) {
        return false;
      }
      if (setting.id == 'devices' && !isAuthenticated) return false;

      return matchesSettingsQuery(setting, l10n, query);
    }).toList();

    if (results.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              AppIcons.searchOff,
              size: 64,
              color: context.chroma.textTertiary,
            ),
            const SizedBox(height: 16),
            Text(
              l10n.noResultsFound,
              style: AppTypography.supporting.copyWith(
                color: context.chroma.textTertiary,
              ),
            ),
          ],
        ),
      );
    }

    return ListView.builder(
      itemCount: results.length,
      itemBuilder: (context, index) {
        final setting = results[index];
        return ListTile(
          leading: Icon(setting.icon, color: context.chroma.textSecondary),
          title: Text(setting.title(l10n)),
          subtitle: setting.subtitleBuilder != null
              ? Text(
                  setting.subtitleBuilder!(l10n).toUpperCase(),
                  style: AppTypography.sectionHeader.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                )
              : null,
          trailing: Icon(
            Directionality.of(context) == TextDirection.rtl
                ? AppIcons.chevronLeft
                : AppIcons.chevronRight,
          ),
          onTap: () {
            close(context, setting);
            Navigator.push(
              context,
              platformPageRoute(builder: (_) => setting.screenBuilder()),
            );
          },
        );
      },
    );
  }
}
