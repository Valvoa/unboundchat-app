// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('P126 deletes unreachable presentation compatibility', () {
    for (final path in _retiredFiles) {
      expect(File(path).existsSync(), isFalse, reason: '$path returned');
    }

    final sources = _librarySources();
    for (final entry in sources.entries) {
      for (final symbol in _retiredSymbols) {
        expect(
          entry.value,
          isNot(matches(symbol)),
          reason: '${entry.key} restored ${symbol.pattern}',
        );
      }
      expect(
        entry.value,
        isNot(matches(_legacyChromaMember)),
        reason: '${entry.key} uses pre-Phase-5 chroma vocabulary',
      );
      expect(
        entry.value,
        isNot(matches(_obsoleteDesignComment)),
        reason: '${entry.key} restored an obsolete redesign contract',
      );
    }
  });

  test('P126 long-tail destinations keep a Phase 5 page frame', () {
    for (final entry in _longTailFrames.entries) {
      final source = File(entry.key).readAsStringSync();
      for (final frame in entry.value) {
        expect(source, contains(frame), reason: '${entry.key} lost $frame');
      }
    }
  });
}

Map<String, String> _librarySources() {
  final sources = <String, String>{};
  for (final entity in Directory('lib').listSync(recursive: true)) {
    if (entity is! File || !entity.path.endsWith('.dart')) continue;
    sources[entity.path] = entity.readAsStringSync();
  }
  return sources;
}

const _retiredFiles = <String>[
  'lib/core/config/design_tokens.dart',
  'lib/features/chat/presentation/widgets/typing_indicator.dart',
  'lib/features/models/presentation/widgets/model_selector.dart',
  'lib/shared/widgets/animated_empty_state.dart',
  'lib/shared/widgets/loading_indicators.dart',
];

final _retiredSymbols = <RegExp>[
  RegExp(r'\bDesignTokens\b'),
  RegExp(r'\bselectedModelIdProvider\b'),
  RegExp(r'\bAnimatedEmptyState\b'),
  RegExp(r'\bSimpleEmptyState\b'),
  RegExp(r'\bMessageSkeletonLoader\b'),
  RegExp(r'\bStaggeredSkeletonList\b'),
  RegExp(r'\bTypingIndicator\b'),
  RegExp(r'\bModelSelector\b'),
];

final _legacyChromaMember = RegExp(
  r'\.(?:bg[0-4]|hair2?|fg[1-4]|primaryHi|primaryDeep|primarySoft|'
  r'primarySofter|primaryLine|primaryGlow|accentForeground|amberSoft|'
  r'tealSoft|roseSoft)\b|'
  r'(?:context\.chroma|\bchroma|\bpreviewChroma|\bc)\.'
  r'(?:primary|amber|teal|rose)\b',
);

final _obsoleteDesignComment = RegExp(
  r'Visual Overhaul|ChatGO-inspired|redesign README|redesign HTML|'
  r'screens/[A-Za-z0-9_-]+\.html|compatibility aliases while|chroma\.bg\*|'
  r'primaryHi|primaryDeep|primarySoft|primarySofter|primaryLine|primaryGlow|'
  r'accentForeground|amberSoft|tealSoft|roseSoft',
);

const _longTailFrames = <String, List<String>>{
  'lib/features/agent/presentation/hub/runtime_assistant_hub.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/chat/presentation/screens/conversations_list_screen.dart': [
    'AppCanvas(',
  ],
  'lib/features/chat/presentation/screens/image_gallery_screen.dart': [
    'AppCanvas(',
    "ValueKey('gallery-media-well')",
  ],
  'lib/features/chat/presentation/screens/search_screen.dart': ['AppCanvas('],
  'lib/features/projects/presentation/screens/runtime_projects_screen.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/models/presentation/screens/model_selection_screen.dart': [
    'AppCanvas(',
    'SettingsScaffold(',
  ],
  'lib/features/onboarding/presentation/screens/onboarding_screen.dart': [
    'AppCanvas(',
  ],
  'lib/features/self_hosted/presentation/screens/edit_endpoint_screen.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/self_hosted/presentation/screens/self_hosted_endpoints_screen.dart':
      ['SettingsScaffold('],
  'lib/features/settings/presentation/screens/lock_screen.dart': ['AppCanvas('],
  'lib/features/settings/presentation/screens/advanced_settings_screen.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/settings/presentation/screens/anon_account_setup_screen.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/settings/presentation/screens/api_key_setup_screen.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/settings/presentation/screens/app_lock_settings_screen.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/settings/presentation/screens/auth_method_screen.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/settings/presentation/screens/backup_settings_screen.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/settings/presentation/screens/email_auth_screen.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/settings/presentation/screens/google_connector_settings_screen.dart':
      ['SettingsScaffold('],
  'lib/features/settings/presentation/screens/helper_models_screen.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/settings/presentation/screens/log_settings_screen.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/settings/presentation/screens/recovery_phrase_entry_screen.dart':
      ['SettingsScaffold('],
  'lib/features/settings/presentation/screens/restore_screen.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/settings/presentation/screens/settings_screen.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/settings/presentation/screens/stats_screen.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/settings/presentation/screens/sync_conflicts_screen.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/settings/presentation/screens/sync_settings_screen.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/subscription/presentation/screens/device_management_screen.dart':
      ['SettingsScaffold('],
  'lib/features/subscription/presentation/screens/subscription_screen.dart': [
    'AppCanvas(',
  ],
  'lib/features/projects/presentation/widgets/project_editor_dialog.dart': [
    'AppCanvas(',
    'SettingsScaffold(',
  ],
  'lib/features/settings/presentation/widgets/system_prompt_editor_dialog.dart':
      ['AppCanvas(', 'SettingsScaffold('],
  'lib/features/models/presentation/widgets/model_settings_sheet.dart': [
    'SettingsScaffold(',
  ],
  'lib/features/settings/presentation/widgets/budget_settings_sheet.dart': [
    'SettingsScaffold(',
  ],
};
