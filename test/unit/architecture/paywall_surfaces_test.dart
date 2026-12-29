// SPDX-License-Identifier: MIT
/// One-paywall assertion (P116).
///
/// The app has exactly ONE paywall pitch surface: [UpgradePromptSheet],
/// opened exclusively through [UpgradeGate]. This test greps lib/ so the
/// deleted legacy surfaces cannot silently return and no new call site
/// starts showing the sheet directly.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _bannedIdentifiers = [
  // Deleted in P116 — one contextual sheet replaces them all.
  'LastMomentPaywallSheet',
  'PaywallInterceptor',
  'PremiumFeatureGate',
  'PremiumLockBadge',
  'withPremiumLock',
  'PremiumListTile',
  'PremiumSwitchListTile',
  'TrialCalloutBanner',
];

/// Files allowed to construct UpgradePromptSheet directly.
const _sheetOwners = {
  'lib/shared/widgets/upgrade_prompt_sheet.dart',
  'lib/shared/widgets/upgrade_gate.dart',
};

/// Gating must ride the effective entitlement composition, never the raw
/// store flag (PR #87 trial-merge invariant).
const _rawProAllowed = {
  // The provider graph itself.
  'lib/services/subscription/subscription_providers.dart',
  'lib/shared/providers/subscription_presentation_provider.dart',
};

Iterable<File> _libDartFiles() sync* {
  for (final entity in Directory('lib').listSync(recursive: true)) {
    if (entity is File && entity.path.endsWith('.dart')) yield entity;
  }
}

String _posix(String p) => p.replaceAll('\\', '/');

void main() {
  test('legacy paywall surfaces stay deleted', () {
    final hits = <String>[];
    for (final file in _libDartFiles()) {
      final content = file.readAsStringSync();
      for (final banned in _bannedIdentifiers) {
        if (content.contains(banned)) {
          hits.add('${_posix(file.path)} → $banned');
        }
      }
    }
    expect(
      hits,
      isEmpty,
      reason: 'Legacy paywall surface reappeared:\n${hits.join('\n')}',
    );
  });

  test('only UpgradeGate constructs the paywall sheet', () {
    final offenders = <String>[];
    for (final file in _libDartFiles()) {
      final path = _posix(file.path);
      if (_sheetOwners.contains(path)) continue;
      if (file.readAsStringSync().contains('UpgradePromptSheet(')) {
        offenders.add(path);
      }
    }
    expect(
      offenders,
      isEmpty,
      reason:
          'Show the paywall via UpgradeGate.show/check, not directly:\n'
          '${offenders.join('\n')}',
    );
  });

  test('no gating on raw isProProvider outside the provider graph', () {
    final offenders = <String>[];
    for (final file in _libDartFiles()) {
      final path = _posix(file.path);
      if (_rawProAllowed.contains(path)) continue;
      final content = file.readAsStringSync();
      if (RegExp(r'\bisProProvider\b').hasMatch(content)) {
        offenders.add(path);
      }
    }
    expect(
      offenders,
      isEmpty,
      reason:
          'Gate on effectiveProProvider/featureUnlockedProvider, never raw '
          'isProProvider:\n${offenders.join('\n')}',
    );
  });
}
