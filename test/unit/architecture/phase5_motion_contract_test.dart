// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/motion.dart';

void main() {
  test('P127 has one canonical motion system', () {
    expect(File('lib/core/config/animation_tokens.dart').existsSync(), isFalse);

    final sources = _librarySources();
    for (final entry in sources.entries) {
      expect(
        entry.value,
        isNot(contains('AnimationTokens')),
        reason: '${entry.key} restored retired motion compatibility',
      );
      if (entry.key != 'lib/core/config/motion.dart') {
        expect(
          entry.value,
          isNot(matches(RegExp(r'\.repeat\s*\('))),
          reason: '${entry.key} bypasses AppMotion.syncRepeating',
        );
      }
    }

    final platformUi = sources['lib/core/config/platform_ui.dart']!;
    for (final symbol in const [
      'animationDuration',
      'longAnimationDuration',
      'interactionDuration',
    ]) {
      expect(platformUi, isNot(contains(symbol)));
    }
  });

  test('P127 nonrepeating motion is bounded to 480ms', () {
    expect(AppMotion.instant, Duration.zero);
    expect(AppMotion.fast < AppMotion.med, isTrue);
    expect(AppMotion.med < AppMotion.slow, isTrue);
    expect(AppMotion.slow < AppMotion.deliberate, isTrue);
    expect(AppMotion.deliberate <= const Duration(milliseconds: 480), isTrue);

    final longestListReveal = AppMotion.med + (AppMotion.stagger * 8);
    expect(longestListReveal <= AppMotion.deliberate, isTrue);
  });

  test('ambient decorations share a clock that respects reduced motion', () {
    const rail = 'lib/shared/widgets/open_rail';
    final clock = File('$rail/ambient_motion.dart').readAsStringSync();
    expect(clock, contains('AppMotion.reduce(context)'));
    expect(clock, contains('TickerMode.valuesOf(context).enabled'));
    for (final name in ['animated_ub_logo', 'open_corner', 'pixel_field']) {
      final source = File('$rail/$name.dart').readAsStringSync();
      expect(source, contains('syncAmbientMotion('), reason: name);
      expect(source, isNot(contains('createTicker(')), reason: name);
      expect(source, isNot(contains('AppMotion.syncRepeating(')), reason: name);
    }
  });

  test('P127 controller owners declare their reduced-motion contract', () {
    final sources = _librarySources();
    final controllerOwners = sources.entries
        .where(
          (entry) =>
              entry.key != 'lib/core/config/motion.dart' &&
              entry.value.contains('AnimationController'),
        )
        .map((entry) => entry.key)
        .toSet();

    expect(
      controllerOwners,
      _controllerContracts.keys.toSet(),
      reason: 'Every controller owner must declare how reduced motion settles',
    );

    for (final entry in _controllerContracts.entries) {
      final source = sources[entry.key]!;
      expect(source, contains('AnimationController'));
      for (final marker in entry.value) {
        expect(source, contains(marker), reason: '${entry.key} lost $marker');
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

const _controllerContracts = <String, List<String>>{
  'lib/shared/widgets/upgrade_nudge_banner.dart': ['AppMotion.syncToggle('],
  'lib/features/chat/presentation/widgets/_pulse_halo.dart': [
    'AppMotion.syncRepeating(',
  ],
  'lib/features/chat/presentation/widgets/animated_message_bubble.dart': [
    'AppMotion.syncRepeating(',
  ],
  'lib/features/chat/presentation/widgets/chat_agent_run_card.dart': [
    'AppMotion.syncRepeating(',
  ],
  'lib/features/agent/presentation/widgets/agent_run_progress_bar.dart': [
    'AppMotion.syncRepeating(',
    'AppMotion.reduce(context)',
  ],
  'lib/features/agent/presentation/widgets/browser_live/agent_browser_live_dot.dart':
      ['AppMotion.syncRepeating(', 'AppMotion.reduce(context)'],
  'lib/features/chat/presentation/widgets/hermes_typing_indicator.dart': [
    'AppMotion.syncRepeating(',
    'AppMotion.reduce(context)',
  ],
  'lib/shared/widgets/composer/recording_indicators.dart': [
    'AppMotion.syncRepeating(',
  ],
  'lib/features/chat/presentation/widgets/research_progress_section.dart': [
    'AppMotion.syncToggle(',
  ],
  'lib/features/chat/presentation/widgets/thinking_section.dart': [
    'AppMotion.syncToggle(',
  ],
  'lib/features/chat/presentation/widgets/markdown_details_section.dart': [
    'AppMotion.syncToggle(',
  ],
  'lib/features/settings/presentation/widgets/sync_status_indicator.dart': [
    'AppMotion.syncRepeating(',
  ],
  'lib/shared/widgets/open_rail/animated_ub_logo.dart': [
    'syncAmbientMotion(',
    'AppMotion.reduce(context)',
  ],
  'lib/shared/widgets/open_rail/rail_indicator.dart': [
    'AppMotion.syncToggle(',
    'AppMotion.reduce(context)',
  ],
  'lib/shared/widgets/open_rail/theme_reveal.dart': [
    'AppMotion.reduce(context)',
  ],
  'lib/shared/widgets/open_rail/wait_indicator.dart': [
    'AppMotion.syncRepeating(',
    'AppMotion.reduce(context)',
  ],
  'lib/shared/widgets/open_rail/sync_dot.dart': [
    'AppMotion.syncRepeating(',
    'AppMotion.reduce(context)',
  ],

  // >>> lane F2
  // <<< lane F2

  // >>> lane F3
  'lib/shared/widgets/open_rail/kit/cta_button.dart': [
    'AppMotion.reduce(context)',
  ],
  'lib/shared/widgets/open_rail/kit/key_field.dart': [
    'AppMotion.syncRepeating(',
    'AppMotion.reduce(context)',
  ],
  'lib/shared/widgets/open_rail/kit/shake.dart': ['AppMotion.reduce(context)'],
  'lib/shared/widgets/open_rail/kit/big_code.dart': [
    'AppMotion.reduce(context)',
  ],
  'lib/shared/widgets/open_rail/kit/swipe_row.dart': [
    'AppMotion.reduce(context)',
  ],
  'lib/shared/widgets/open_rail/kit/list_stagger.dart': [
    'AppMotion.reduce(context)',
  ],
  // <<< lane F3

  // >>> lane L1
  // <<< lane L1

  // >>> lane L2
  'lib/features/chat/presentation/widgets/animated_greeting.dart': [
    'AppMotion.syncToggle(',
    'AppMotion.reduce(context)',
  ],
  'lib/features/chat/presentation/widgets/streaming/pixel_cursor.dart': [
    'AppMotion.syncRepeating(',
    'AppMotion.reduce(context)',
  ],
  'lib/features/chat/presentation/widgets/bubbles/pixel_dissolve.dart': [
    'AppMotion.syncToggle(',
    'AppMotion.reduce(context)',
  ],
  'lib/features/chat/presentation/widgets/bubbles/read_aloud_equalizer.dart': [
    'AppMotion.syncRepeating(',
    'AppMotion.reduce(context)',
  ],
  // <<< lane L2

  // >>> lane L3
  'lib/features/chat/presentation/widgets/chat_app_bar.dart': [
    'AppMotion.reduce(context)',
    // The retired empty-state arrow repeated forever. Only the bounded pill
    // morph remains, and reduced motion settles both of its controllers.
    'duration: AppMotionFx.pillWipe',
    'duration: AppMotionFx.pillFlash',
    '_wipe.value = 1',
    '_flash.value = 0',
  ],
  'lib/features/chat/presentation/widgets/chat_input/composer_pills.dart': [
    'AppMotion.syncToggle(',
    'AppMotion.syncRepeating(',
    'AppMotion.reduce(context)',
  ],
  // <<< lane L3

  // >>> lane L4
  'lib/features/onboarding/presentation/screens/onboarding_screen.dart': [
    'AppMotion.reduce(context)',
  ],
  // The looping key-flow illustration left with the API-key page (M4); the
  // pages keep only bounded entrances.
  'lib/features/onboarding/presentation/widgets/onboarding_pages.dart': [
    'AppMotion.reduce(context)',
  ],
  'lib/features/models/presentation/widgets/model_row.dart': [
    'AppMotion.reduce(context)',
  ],
  // <<< lane L4

  // >>> lane L5
  // <<< lane L5

  // >>> lane L6
  'lib/features/settings/presentation/widgets/recovery_phrase_display.dart': [
    'AppMotion.reduce(context)',
  ],
  // <<< lane L6

  // >>> lane L7
  'lib/features/settings/presentation/widgets/stats_charts.dart': [
    'AppMotion.reduce(context)',
  ],
  // <<< lane L7

  // >>> lane L8
  'lib/features/settings/presentation/widgets/sync_hero.dart': [
    'AppMotion.syncRepeating(',
    'AppMotion.reduce(context)',
  ],
  // <<< lane L8

  // >>> lane L9
  'lib/features/agent/presentation/widgets/agent_timeline_node.dart': [
    'AppMotion.syncRepeating(',
    'AppMotion.reduce(context)',
  ],
  // <<< lane L9

  // >>> lane L10
  'lib/shared/widgets/full_screen_image_view.dart': [
    'AppMotion.reduce(context)',
  ],
  // <<< lane L10

  // >>> lane L11
  'lib/features/chat/presentation/widgets/hermes_status_pulse.dart': [
    'AppMotion.syncRepeating(',
    'AppMotion.reduce(context)',
  ],
  // <<< lane L11

  // >>> lane L12
  // <<< lane L12
};
