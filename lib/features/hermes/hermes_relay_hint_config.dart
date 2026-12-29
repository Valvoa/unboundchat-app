// SPDX-License-Identifier: MIT
import '../chat/domain/ui_blocks/ui_block_catalog.g.dart';
import '../chat/domain/ui_blocks/ui_block_guidance.dart';
import '../chat/domain/ui_blocks/ui_block_hint_text.dart';

/// The newest relay guide, ready to add to a Hermes profile's config.yaml.
String hermesRelayHintConfigSnippet() {
  final hint =
      uiRelayPlatformHint + uiBlockGuidance(uiBlockCatalog, relay: true);
  final body = hint
      .split('\n')
      .map((line) => line.isEmpty ? '' : '      $line');
  return 'platform_hints:\n  relay:\n    append: |-\n${body.join('\n')}';
}
