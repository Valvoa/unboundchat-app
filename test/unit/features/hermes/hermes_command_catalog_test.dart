// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/hermes_command_catalog.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

/// The recorded upstream registry the catalog is pinned to.
const _fixturePath = 'test/fixtures/hermes_gateway_commands_v2026_8_31.json';

Map<String, Map<String, Object?>> _loadSnapshot() {
  final raw = File(_fixturePath).readAsStringSync();
  final decoded = jsonDecode(raw) as Map<String, Object?>;
  final commands = (decoded['commands']! as List<Object?>)
      .cast<Map<String, Object?>>();
  return {for (final entry in commands) entry['name']! as String: entry};
}

/// The recorded name of [entry] followed by its aliases.
List<String> _spellings(Map<String, Object?> entry) => [
  entry['name']! as String,
  ...(entry['aliases']! as List<Object?>).cast<String>(),
];

void main() {
  final snapshot = _loadSnapshot();
  final bySpelling = {
    for (final entry in snapshot.values)
      for (final spelling in _spellings(entry)) spelling: entry,
  };

  test('every catalog command exists upstream and is chat-usable', () {
    for (final command in hermesCommandCatalog) {
      final entry = bySpelling[command.name];
      expect(
        entry,
        isNotNull,
        reason: '/${command.name} is not in the $_fixturePath snapshot',
      );
      expect(
        entry!['cliOnly'],
        isFalse,
        reason: '/${command.name} is CLI-only upstream',
      );
      expect(
        command.argsHint,
        entry['argsHint'],
        reason: '/${command.name} argsHint drifted from upstream',
      );
    }
  });

  test('catalog names are unique', () {
    final names = hermesCommandCatalog.map((command) => command.name).toList();
    expect(names.toSet().length, names.length);
  });

  test('the menu offers no command that newer Hermes versions do not run', () {
    const retired = {
      'sessions',
      'commands',
      'egress',
      'subgoal',
      'heartbeat',
      'codex-runtime',
      'topup',
      'platform',
      'reload-mcp',
      'reload-skills',
    };
    final names = hermesCommandCatalog.map((command) => command.name).toSet();
    expect(names.intersection({...retired, 'background'}), isEmpty);
    expect(hermesCommandRetired, retired);
  });

  test('catalog ships relay-usable commands in product order', () {
    expect(hermesCommandCatalogUpstream, 'v2026.8.31');
    expect(hermesCommandCatalog.map((command) => command.name), const [
      'new',
      'stop',
      'retry',
      'undo',
      'status',
      'model',
      'reasoning',
      'steer',
      'queue',
      'bg',
      'resume',
      'title',
      'compress',
      'approve',
      'deny',
      'help',
      'save',
      'branch',
      'rollback',
      'context',
      'usage',
      'insights',
      'agents',
      'pause',
      'diff',
      'goal',
      'loop',
      'refine',
      'moa',
      'suggestions',
      'blueprint',
      'learn',
      'memory',
      'bundles',
      'curator',
      'kanban',
      'init',
      'personality',
      'fast',
      'voice',
      'yolo',
      'approvals',
      'footer',
      'whoami',
      'profile',
      'restart',
      'update',
      'version',
      'debug',
    ]);
    expect(hermesCommandCatalog, hasLength(49));
    expect(
      hermesCommandCatalog.take(16).every((command) => command.tier == 1),
      isTrue,
      reason: 'the originally shipped commands stay tier 1',
    );
    expect(
      hermesCommandCatalog.skip(16).every((command) => command.tier == 2),
      isTrue,
      reason: 'the newly localized commands are tier 2',
    );
  });

  test('every snapshot command is catalogued, retired or excluded once', () {
    final placed = [
      ...hermesCommandCatalog.map((command) => command.name),
      ...hermesCommandRetired,
      ...hermesCommandPermanentExclusions,
    ];
    for (final entry in snapshot.values) {
      expect(
        placed.where(_spellings(entry).contains),
        hasLength(1),
        reason: '/${entry['name']} must have exactly one place',
      );
    }
    expect(placed, hasLength(snapshot.length));
  });

  test('requiresEmptyDraft commands are the argument-free ones', () {
    final requiresEmpty = hermesCommandCatalog
        .where((command) => command.requiresEmptyDraft)
        .map((command) => command.name)
        .toSet();
    expect(requiresEmpty, {
      'new',
      'stop',
      'retry',
      'undo',
      'status',
      'compress',
      'approve',
      'deny',
      'help',
      'agents',
      'bundles',
      'yolo',
      'whoami',
      'profile',
      'restart',
      'update',
      'version',
    });
    final stop = hermesCommandCatalog.firstWhere((c) => c.name == 'stop');
    final steer = hermesCommandCatalog.firstWhere((c) => c.name == 'steer');
    expect(stop.literal, '/stop');
    expect(stop.insertionText, '/stop');
    expect(steer.insertionText, '/steer ');
  });

  test('every snapshot command is catalogued or documented as excluded', () {
    // An alias counts as the recorded command it stands for.
    final catalogued = hermesCommandCatalog
        .map((command) => bySpelling[command.name]?['name'] ?? command.name)
        .toSet();
    final accounted = {
      ...catalogued,
      ...hermesCommandPendingLocalization,
      ...hermesCommandRetired,
      ...hermesCommandPermanentExclusions,
    };
    expect(
      snapshot.keys.toSet().difference(accounted),
      isEmpty,
      reason:
          'a new upstream command must be added to hermesCommandCatalog, to '
          'hermesCommandPendingLocalization, to hermesCommandRetired, or to '
          'hermesCommandPermanentExclusions',
    );
    expect(
      accounted.difference(snapshot.keys.toSet()),
      isEmpty,
      reason: 'the catalog and exclusion lists name a command upstream dropped',
    );
    expect(hermesCommandPermanentExclusions, {'start', 'topic', 'sethome'});
    expect(
      hermesCommandPendingLocalization,
      isEmpty,
      reason: 'every chat-usable command now has a localized description',
    );
    expect(
      hermesCommandPendingLocalization.intersection(catalogued),
      isEmpty,
      reason: 'a catalogued command cannot also be pending localization',
    );
  });

  test('localized descriptions exist and are distinct in English', () async {
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));
    final descriptions = <String>[];
    for (final command in hermesCommandCatalog) {
      final description = command.descriptionOf(l10n);
      expect(description, isNotEmpty, reason: '/${command.name}');
      descriptions.add(description);
    }
    expect(descriptions.toSet().length, descriptions.length);
  });

  // English left in an ARB file passes verify_l10n, so the catalog itself has
  // to notice: a script-diverse sample catches a whole locale being copied.
  test('no locale reuses the English description', () async {
    final english = await AppLocalizations.delegate.load(const Locale('en'));
    for (final code in const ['de', 'ja', 'ar']) {
      final l10n = await AppLocalizations.delegate.load(Locale(code));
      for (final command in hermesCommandCatalog) {
        final translated = command.descriptionOf(l10n);
        expect(translated, isNotEmpty, reason: '$code /${command.name}');
        expect(
          translated,
          isNot(command.descriptionOf(english)),
          reason: '$code /${command.name} is still the English string',
        );
      }
    }
  });

  group('hermesCommandMatches', () {
    test('a bare slash offers the whole catalog in order', () {
      expect(hermesCommandMatches('/'), hermesCommandCatalog);
    });

    test('a prefix narrows while preserving catalog order', () {
      expect(hermesCommandMatches('/st').map((c) => c.name), const [
        'stop',
        'status',
        'steer',
      ]);
      expect(hermesCommandMatches('/ST').map((c) => c.name), const [
        'stop',
        'status',
        'steer',
      ]);
    });

    test('relay home targets are never suggested', () {
      expect(hermesCommandMatches('/set'), isEmpty);
      expect(hermesCommandMatches('/sethome'), isEmpty);
      expect(hermesCommandMatches('/SETHOME'), isEmpty);
    });

    test('bg is suggested and retired commands are not', () {
      expect(hermesCommandMatches('/bg').map((c) => c.name), const ['bg']);
      expect(hermesCommandMatches('/sess'), isEmpty);
      expect(hermesCommandMatches('/topup'), isEmpty);
      expect(hermesCommandMatches('/reload'), isEmpty);
    });

    test('an unknown prefix offers nothing', () {
      expect(hermesCommandMatches('/x'), isEmpty);
    });

    test('a slash inside prose never matches', () {
      expect(hermesCommandMatches(' /s'), isEmpty);
      expect(hermesCommandMatches('hello /s'), isEmpty);
      expect(hermesCommandMatches('/steer go'), isEmpty);
      expect(hermesCommandMatches(''), isEmpty);
      expect(hermesCommandMatches('steer'), isEmpty);
    });
  });
}
