// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';

import '../../helpers/public_copy.dart';

/// The store safety note is shown in one place only. Chat and agent-chat
/// screens must never carry it, so no other presentation file may read the
/// instruction text, the note's website sentence or the website address.
void main() {
  const allowed =
      'lib/features/agent/presentation/hub/runtime_hub_identity_tab.dart';
  const providerFile =
      'lib/features/chat/presentation/providers/ai_safety_policy_provider.dart';
  const guarded = [
    'aiSafetySystemPrompt',
    'RuntimeHubKeys.safetyInstruction',
    'aiSafetyNoteWebsite',
    'AppConfig.websiteUrl',
    'aiSafetyNoteBody',
    'aiSafetyNoteTitle',
    'aiSafetyNoteReadFullText',
    'aiSafetyNoteSentAsShown',
    'includeAiSafetyPolicyProvider',
  ];

  Iterable<File> dartFiles(String root) => Directory(root)
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.dart'));

  test('only the identity tab references the store safety note', () {
    final referencing = <String, Set<String>>{};
    for (final file in dartFiles('lib/features')) {
      final path = file.path.replaceAll(r'\', '/');
      if (!path.contains('/presentation/')) continue;
      if (path == providerFile) continue;
      final source = file.readAsStringSync();
      for (final token in guarded) {
        if (source.contains(token)) {
          referencing.putIfAbsent(path, () => {}).add(token);
        }
      }
    }
    expect(referencing.keys.toList(), [allowed]);
    expect(referencing[allowed], guarded.toSet());
  });

  test('the note texts and provider are referenced nowhere else in lib', () {
    // Wider than the presentation scan: services, domain and core code must
    // not carry the note either. Generated l10n and the provider's own file
    // are the only other places that name these symbols.
    const noteSymbols = [
      'aiSafetyNoteBody',
      'aiSafetyNoteTitle',
      'aiSafetyNoteReadFullText',
      'aiSafetyNoteSentAsShown',
      'includeAiSafetyPolicyProvider',
    ];
    final offenders = <String>[];
    for (final file in dartFiles('lib')) {
      final path = file.path.replaceAll(r'\', '/');
      if (path.startsWith('lib/l10n/') ||
          path == allowed ||
          path == providerFile) {
        continue;
      }
      final source = file.readAsStringSync();
      for (final token in noteSymbols) {
        if (source.contains(token)) offenders.add('$path: $token');
      }
    }
    expect(offenders, isEmpty);
  });

  test('the website address is the bare home page, never a file path', () {
    // Holds under the production profile the gate runs with.
    final url = AppConfig.websiteUrl;
    expect(url, 'https://unboundchat.net');
    final uri = Uri.parse(url!);
    expect(uri.scheme, 'https');
    expect(uri.host, 'unboundchat.net');
    expect(uri.path, isEmpty);
    expect(uri.hasQuery, isFalse);
    expect(uri.hasFragment, isFalse);
  });

  group('website address follows the build profile', () {
    tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

    test('every config with a download page resolves to the website', () {
      if (skipInPublicCopy('config/production.json')) return;
      final files = Directory('config')
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.json'))
          .toList();
      expect(files, isNotEmpty);
      var checked = 0;
      for (final file in files) {
        final values = Map<String, Object?>.from(
          jsonDecode(file.readAsStringSync()) as Map,
        );
        final download = values['UNBOUND_DOWNLOAD_PAGE_URL'] as String? ?? '';
        if (download.isEmpty) continue;
        checked++;
        expect(Uri.parse(download).host, 'unboundchat.net', reason: file.path);
        BackendBuildProfile.debugSelectedOverride =
            BackendBuildProfile.fromValues(values);
        expect(
          AppConfig.websiteUrl,
          'https://unboundchat.net',
          reason: file.path,
        );
      }
      expect(checked, greaterThan(0));
    });

    test('an unconfigured profile has no website address and never throws', () {
      BackendBuildProfile.debugSelectedOverride =
          BackendBuildProfile.unconfigured;
      expect(AppConfig.websiteUrl, isNull);
    });
  });
}
