// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// All feature status tints now use the semantic, theme-aware containers.
const _legacyHexSites = <String, int>{};

// Direct Material dialogs predate the shared Open Rail frame. Pin each file
// so new bypasses cannot silently join that debt.
const _directDialogSites = <String, int>{
  'lib/features/agent/presentation/widgets/agent_run_controls.dart': 1,
  'lib/features/agent/presentation/widgets/agent_workspace_files_sheet.dart': 1,
  'lib/features/agent/presentation/widgets/artifact_browser/artifact_preview_sheet.dart':
      1,
  'lib/features/agent/presentation/widgets/run_timeline/timeline_audit_details.dart':
      2,
  'lib/features/chat/presentation/screens/chat_screen.dart': 3,
  // The unchanged send-again dialog moved with its outbox action.
  'lib/features/chat/presentation/screens/chat_screen_hermes_send.dart': 1,
  'lib/features/chat/presentation/widgets/bubbles/message_actions.dart': 2,
  'lib/features/chat/presentation/widgets/chat_agent_run_card.dart': 1,
  'lib/features/chat/presentation/widgets/conversation_actions.dart': 1,
  'lib/features/chat/presentation/widgets/hermes_message_buttons_bar.dart': 1,
  'lib/features/chat/presentation/widgets/missing_attachment_recovery_dialog.dart':
      2,
  'lib/features/chat/presentation/widgets/research_progress_section.dart': 2,
  'lib/features/models/presentation/widgets/model_settings_sheet.dart': 4,
  'lib/features/projects/presentation/widgets/project_files_sheet.dart': 1,
  'lib/features/self_hosted/presentation/screens/edit_endpoint_screen.dart': 1,
  'lib/features/self_hosted/presentation/screens/self_hosted_endpoints_screen.dart':
      1,
  'lib/features/settings/presentation/screens/api_key_setup_screen.dart': 1,
  'lib/features/settings/presentation/screens/backup_settings_screen.dart': 1,
  'lib/features/settings/presentation/screens/log_settings_screen.dart': 1,
  // The unchanged export choice moved into its startup-safe shared helper.
  'lib/features/settings/presentation/widgets/diagnostic_log_export_dialog.dart':
      1,
  'lib/features/settings/presentation/screens/restore_screen.dart': 1,
  'lib/features/settings/presentation/screens/sync_conflicts_screen.dart': 1,
  'lib/features/settings/presentation/screens/sync_settings_screen.dart': 3,
  'lib/features/settings/presentation/screens/system_prompts_screen_body.dart':
      2,
  'lib/features/settings/presentation/widgets/dialog_primitives.dart': 1,
  'lib/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart':
      3,
  'lib/features/settings/presentation/widgets/sections/account_section.dart': 1,
  'lib/features/settings/presentation/widgets/sections/danger_zone_section.dart':
      1,
  'lib/features/settings/presentation/widgets/sections/data_section.dart': 1,
  'lib/features/settings/presentation/widgets/sync_sections/device_management_section.dart':
      1,
  'lib/features/settings/presentation/widgets/sync_sections/sync_options_section.dart':
      2,
  'lib/features/settings/presentation/widgets/sync_unlock_prompt_host.dart': 1,
  'lib/features/ssh/presentation/ssh_grant_section.dart': 1,
  'lib/features/ssh/presentation/ssh_targets_screen.dart': 1,
  'lib/shared/widgets/backup_restore_completion_host.dart': 2,
  // Extracted unchanged from conversation_actions; agents share this surface.
  'lib/shared/widgets/rename_dialog.dart': 1,
  'lib/shared/widgets/upgrade_prompt_sheet.dart': 1,
};

const _openCornerSites = <String, String>{
  'lib/features/chat/presentation/widgets/chat_input.dart':
      'ComposerCardFrame(',
  'lib/shared/utils/app_overlays.dart': 'OpenCornerBox(',
  'lib/features/settings/presentation/widgets/settings_profile_card.dart':
      'OpenCornerBox(',
  'lib/shared/widgets/open_rail/kit/state_card.dart': 'OpenCornerBox(',
  'lib/shared/widgets/permission_request_card.dart': 'OpenCornerBox(',
  'lib/features/settings/presentation/widgets/sync_hero.dart': 'OpenCornerBox(',
  'lib/features/hermes/presentation/widgets/hermes_gateway_section.dart':
      'OpenCornerBox(',
  'lib/shared/widgets/upgrade_nudge_banner.dart': 'OpenCornerBox(',
};

const _animatedLogoSites = <String>[
  'lib/features/chat/presentation/widgets/conversations_page_head.dart',
  'lib/features/chat/presentation/desktop/chat_sidebar.dart',
  'lib/features/chat/presentation/desktop/chat_sidebar_rail.dart',
  'lib/features/onboarding/presentation/screens/onboarding_screen.dart',
  'lib/features/settings/presentation/widgets/settings_footer.dart',
  'lib/features/settings/presentation/screens/lock_screen.dart',
];

Iterable<File> _dartFiles(String path) => Directory(path)
    .listSync(recursive: true)
    .whereType<File>()
    .where((file) => file.path.endsWith('.dart'));

bool _hasInlineCompositeGradient(String source) {
  final gradient = RegExp(
    r'LinearGradient\s*\([\s\S]{0,500}?colors\s*:\s*(?:const\s*)?(?:<Color>\s*)?\[([^\]]*)\]',
  );
  final stops = RegExp(
    r'\b(accentHover|accentPressed|accent|bubbleTop|bubbleBottom)\b'
    r'(?:\.\w+\([^)]*\))?',
  );
  for (final match in gradient.allMatches(source)) {
    final names = stops
        .allMatches(match.group(1)!)
        .map((m) => m.group(1)!)
        .toSet();
    if (names.contains('accentHover') &&
        (names.contains('accent') || names.contains('accentPressed'))) {
      return true;
    }
    if (names.contains('bubbleTop') && names.contains('bubbleBottom')) {
      return true;
    }
  }
  return false;
}

void main() {
  test('feature and shared widgets use theme-owned accent gradients', () {
    final offenders = <String>[];
    for (final root in ['lib/features', 'lib/shared']) {
      for (final file in _dartFiles(root)) {
        final source = file.readAsStringSync();
        if (_hasInlineCompositeGradient(source)) {
          offenders.add(file.path);
        }
      }
    }
    expect(offenders, isEmpty);
  });

  test(
    'gradient contract catches typed, const, reversed and modified stops',
    () {
      for (final list in [
        '[c.accentHover, c.accent]',
        '<Color>[c.accentHover, c.accent]',
        'const [c.accentHover, c.accent]',
        '[c.accent, c.accentHover]',
        '[c.accentHover.withValues(alpha: .9), c.accent]',
        '[c.bubbleBottom, c.bubbleTop.withValues(alpha: .5)]',
      ]) {
        expect(
          _hasInlineCompositeGradient('LinearGradient(colors: $list)'),
          isTrue,
          reason: list,
        );
      }
      expect(
        _hasInlineCompositeGradient(
          'LinearGradient(colors: [c.surface, c.accent])',
        ),
        isFalse,
      );
    },
  );

  test('feature hex literals stay within the reviewed ratchet', () {
    final counts = <String, int>{};
    final hex = RegExp(r'\bColor\s*\(\s*0x[0-9a-fA-F]+\s*\)');
    for (final file in _dartFiles('lib/features')) {
      final count = hex.allMatches(file.readAsStringSync()).length;
      if (count > 0) counts[file.path] = count;
    }
    expect(counts, _legacyHexSites);
    // The full-screen viewer uses Colors.black, not a hex literal:
    // image_bubble.dart:715. Logo artwork is the one reviewed hex exception
    // outside this feature scan, pinned separately so it cannot grow.
    expect(
      File(
        'lib/features/chat/presentation/widgets/bubbles/image_bubble.dart',
      ).readAsStringSync(),
      contains('backgroundColor: Colors.black'),
    );
    expect(
      hex
          .allMatches(
            File(
              'lib/shared/widgets/open_rail/ub_logo_geometry.dart',
            ).readAsStringSync(),
          )
          .length,
      18,
    );
  });

  test('direct dialog bypasses stay within the reviewed ratchet', () {
    final counts = <String, int>{};
    final direct = RegExp(r'\b(?:showDialog|AlertDialog)\s*\(');
    for (final root in ['lib/features', 'lib/shared']) {
      for (final file in _dartFiles(root)) {
        final count = direct.allMatches(file.readAsStringSync()).length;
        if (count > 0) counts[file.path] = count;
      }
    }
    expect(counts, _directDialogSites);
  });

  test('all eight signature surfaces keep the open corner', () {
    for (final site in _openCornerSites.entries) {
      expect(
        File(site.key).readAsStringSync(),
        contains(site.value),
        reason: site.key,
      );
    }
    expect(
      File(
        'lib/shared/widgets/open_rail/kit/composer_card_frame.dart',
      ).readAsStringSync(),
      contains('OpenCornerBox('),
    );
  });

  test('all six navigation and entry sites keep the animated logo', () {
    for (final path in _animatedLogoSites) {
      expect(
        File(path).readAsStringSync(),
        contains('AnimatedUbLogo('),
        reason: path,
      );
    }
  });

  test('preview checker pins the four live integrations', () {
    final checker = File('tool/check_design_preview.dart').readAsStringSync();
    for (final marker in <String>[
      'AnimatedUbLogo(',
      'ComposerCardFrame(',
      'OpenCornerBox(',
      'PixelFxHost(',
    ]) {
      expect(checker, contains(marker));
    }
  });
}
