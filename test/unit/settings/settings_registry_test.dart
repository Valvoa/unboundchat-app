// SPDX-License-Identifier: MIT
/// Settings-registry manifest test (P115).
///
/// The Basic/Advanced split must never silently strand a setting: every
/// searchable settings item (the de-facto registry in settings_search.dart)
/// must have an explicit home in the new IA, and the manifest below must
/// not drift from the registry in either direction.
///
/// When adding a settings item: add it to `searchableSettings` AND place it
/// in exactly one bucket here. The test fails loudly on any mismatch.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_search.dart';

/// Where each setting lives after the P115 split.
const Map<String, String> _manifest = {
  // Basic — everyday sections on SettingsScreen.
  'subscription': 'basic:account',
  'devices': 'basic:account',
  'system_prompts': 'hub:personas',
  'skills': 'hub:skills',
  'agent_memories': 'hub:memories',
  'agentic_chats': 'basic:chat',
  'web_search_sources': 'basic:chat',
  'web_search_images': 'basic:chat',
  'projects': 'basic:chat',
  'model_defaults': 'basic:chat',
  'notification_content_visibility': 'basic:notifications',

  'openrouter_api': 'basic:api-keys',
  'openai_api': 'basic:api-keys',
  'google_api': 'basic:api-keys',
  'hermes': 'basic:api-keys',

  'themeMode': 'section:appearance',
  'accentColor': 'section:appearance',
  'soundEffects': 'section:appearance',
  'language': 'section:appearance',
  'minimizeToTray': 'section:appearance',
  'sshTargets': 'section:chat',
  'assistantHub': 'section:chat',
  'settingsVisualsTitle': 'section:chat',
  'chatGptSubscriptionTitle': 'section:api_keys',
  'selfHostedModels': 'section:api_keys',
  'agentRunNotifications': 'section:notifications',
  'contactDeveloper': 'section:about',
  'helpImproveApp': 'section:about',
  'checkForUpdates': 'section:about',
  'version': 'section:about',
  'termsOfService': 'section:about',
  'privacyPolicy': 'section:about',
  'sourceCode': 'section:about',
  'anonymousAccount': 'section:account',
  'mcpServers': 'section:connectors',
  'helperModels': 'section:model_routing',
  'legacyGuestWorkspaceTitle': 'section:data',
  'autoDeleteEmptyChats': 'section:data',
  'retentionPeriod': 'section:data',
  'excludeBookmarked': 'section:data',
  'cleanUpNow': 'section:data',
  'budgetSettings': 'section:data',
  'downloadLocationTitle': 'section:data',
  'downloadAskEveryTime': 'section:data',
  'zeroDataRetention': 'section:security_privacy',
  'aiSharingSettingsTitle': 'section:security_privacy',
  'deleteAllConversations': 'section:danger_zone',
  'deleteAccount': 'section:danger_zone',
  'tipJarTitle': 'section:support',
  'advanced_settings': 'basic:advanced',
  // Advanced — AdvancedSettingsScreen.
  'model_routing': 'advanced:model-routing',
  'google_connectors': 'advanced:connectors',
  'stats': 'advanced:data',
  'backup': 'advanced:data',
  'sync': 'advanced:data',
  'app_lock': 'advanced:security',
  'logs': 'advanced:data',
};

void main() {
  group('settings registry manifest (P115)', () {
    test('every searchable setting has exactly one home in the manifest', () {
      final registryIds = searchableSettings.map((item) => item.id).toSet();
      final manifestIds = _manifest.keys.toSet();

      final unplaced = registryIds.difference(manifestIds);
      expect(
        unplaced,
        isEmpty,
        reason:
            'Settings without a home after the Basic/Advanced split — add '
            'them to the manifest in this test: $unplaced',
      );

      final stale = manifestIds.difference(registryIds);
      expect(
        stale,
        isEmpty,
        reason:
            'Manifest entries with no matching searchable setting — the '
            'registry (settings_search.dart) and manifest drifted: $stale',
      );
    });

    test('registry ids are unique', () {
      final ids = searchableSettings.map((item) => item.id).toList();
      expect(
        ids.toSet().length,
        ids.length,
        reason: 'duplicate settings ids in searchableSettings',
      );
    });

    test('every searchable setting still builds a screen', () {
      for (final item in searchableSettings) {
        expect(
          item.screenBuilder(),
          isNotNull,
          reason: '${item.id} must build a destination screen',
        );
      }
    });
  });
}
