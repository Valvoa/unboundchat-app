// SPDX-License-Identifier: MIT
import 'ui_block_catalog_entry.dart';
import 'ui_block_hint_text.dart';
import 'ui_block_limits.dart';

/// Both the native prompt and generated Hermes hint use this catalog renderer.
String uiBlockGuidance(
  List<UiBlockCatalogEntry> catalog, {
  UiBlockVisuals visuals = UiBlockVisuals.normal,
  UiBlockCapability? capability,
  bool relay = false,
}) {
  if (visuals == UiBlockVisuals.off) return '';
  final generation = capability ?? UiBlockCapability.current;
  final entries = catalog.where(
    (entry) => entry.introducedIn.index <= generation.index,
  );
  if (generation == UiBlockCapability.v1) {
    final limit = visuals == UiBlockVisuals.normal
        ? 'Use at most 3 visuals in one answer.'
        : 'Prefer plain text. Add at most one visual, and only when the answer would be much harder to follow without it.';
    final intro = relay
        ? uiV1RelayIntro
        : uiV1AppIntro.replaceAll(r'${limit}', limit);
    return intro +
        entries
            .map(
              (entry) =>
                  '- ${entry.type}: ${relay ? entry.legacyRelayLine : entry.legacyAppLine}',
            )
            .join('\n') +
        (relay ? '\n' : '');
  }
  final limit = visuals == UiBlockVisuals.normal
      ? 'Prefer fewer, richer blocks. Use at most 4 blocks per answer.'
      : 'Prefer plain text. Use at most one block when it genuinely fits.';
  final transport = relay
      ? 'Keep EACH complete fenced block below 4096 characters and within ONE message, including its prose and any buttons fence; shorten or split the answer between blocks, never inside a fence. Put choices at the end of the answer, before any trailing buttons fence. Choices and form replies return as user replies to the offering message.'
      : 'Each block must fit within ${UiBlockLimits.maxSourceBytes} bytes (512 KiB) of UTF-8 JSON.';
  return '''${relay ? '\n' : ''}$uiBlockSharedRules${generation.index >= UiBlockCapability.v3.index ? '\n$uiBlockV3Rules' : ''}
$limit $transport

Fence example:
```ui
{"type":"recipe","title":"Eggs","servings":1,"ingredients":[{"qty":1,"name":"egg"}],"steps":["Cook."]}
```

Types (examples show optional fields too; omit unknowns):
${entries.map((entry) => '- "${entry.type}": ${entry.whenToUse}\n  ${entry.example}\n  ${entry.schema}.\n  ${entry.limits}').join('\n')}${relay ? '\n' : ''}''';
}
