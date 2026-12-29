// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../support/private_file_io_scan.dart';

void main() {
  if (Platform.environment[privateFileInventoryUpdateEnv] == '1') {
    // Runs before every check so the tests below judge the rewritten file.
    setUpAll(() {
      final file = File(privateFileInventoryPath);
      final update = updatePrivateFileInventory(
        sourceRoot: Directory.current,
        inventory: loadPrivateFileInventory(file),
      );
      file.writeAsStringSync(encodePrivateFileInventory(update.inventory));
      stdout.writeln(update.summary);
    });
  }
  inventoryCoverageTests();
  test('the checked-in inventory is present and pins every source site', () {
    final file = File(privateFileInventoryPath);
    expect(file.existsSync(), isTrue, reason: 'Missing private-file inventory');
    final errors = checkPrivateFileIo(
      sourceRoot: Directory.current,
      inventory: loadPrivateFileInventory(file),
    );
    if (errors.isNotEmpty) fail(privateFileInventoryFailure(errors));
  });
}

// This is a coverage assertion, not another source-site permission list.
const _requiredClasses = {
  'sqlcipher',
  'database-control',
  'portable-database',
  'attachments',
  'generated-images',
  'thumbnails',
  'sync-parts',
  'project-files',
  'workspace-files',
  'private-file-plaintext-leases',
  'tts-cache',
  'tts-staging',
  'diagram-cache',
  'media-scratch',
  'external-exports',
  'export-staging',
  'backup-library',
  'backup-transport',
  'restore-assets',
  'guest-adoption',
  'hermes-encrypted',
  'hermes-leases',
  'hermes-control',
  'drafts',
  'private-preferences',
  'telemetry-preferences',
  'preference-transfer',
  'safe-preferences',
  'secure-storage',
  'app-logs',
  'log-exports',
  'debug-sessions',
  'inline-image-cache',
  'browser-state',
  'crash-spool',
  'native-fcm',
  'native-apns',
  'public-installers',
  'public-cues',
  'public-catalog',
};

void inventoryCoverageTests() {
  test('all durable classes and five unverified platforms remain explicit', () {
    final inventory = loadPrivateFileInventory(File(privateFileInventoryPath));
    final invalid = validatePrivateFileInventory(inventory);
    if (invalid.isNotEmpty) fail(privateFileInventoryFailure(invalid));
    for (final row in [
      ...(inventory['entries'] as List),
      ...(inventory['evidence'] as List),
    ]) {
      expect((row as Map).containsKey('line'), isFalse);
      expect(row.containsKey('column'), isFalse);
    }
    final classes = (inventory['classes'] as List).cast<Map>();
    expect(
      classes.map((row) => row['id']).toSet(),
      containsAll(_requiredClasses),
    );
    expect(inventory['platformQualification'], {
      'Windows': 'unverified',
      'Android': 'unverified',
      'iOS': 'unverified',
      'macOS': 'unverified',
      'Linux': 'unverified',
    });
    final evidence = (inventory['evidence'] as List).cast<Map>();
    expect(evidence.where((e) => e['kind'] == 'native'), isNotEmpty);
    for (final row in evidence) {
      if (row['kind'] == 'native' || row['kind'] == 'plugin') {
        expect(row['status'], 'unverified', reason: row['id'].toString());
      }
    }
    final represented = <Object?>{
      for (final row in [...(inventory['entries'] as List), ...evidence])
        ...(row as Map)['classes'] as List,
    };
    expect(represented, containsAll(_requiredClasses));
  });

  test('preferences pin callers and key definitions, not only wrappers', () {
    final inventory = loadPrivateFileInventory(File(privateFileInventoryPath));
    final preferences = (inventory['entries'] as List)
        .cast<Map>()
        .where((row) => row['kind'] == 'preference')
        .toList();
    for (final fragment in [
      'draft_provider.dart',
      'model_presets_provider.dart',
      'model_settings_provider.dart',
      'agent_chat_settings_provider.dart',
      'self_hosted_endpoint_repository.dart',
      'system_prompt_repository.dart',
      'budget_provider.dart',
      'telemetry_buffer_store.dart',
      'helper_model_notifier.dart',
      'chat_retention_provider.dart',
      'backup_scheduler.dart',
      'backup_service.dart',
      'legacy_guest_workspace_service.dart',
    ]) {
      expect(
        preferences.any((row) => row['file'].toString().endsWith(fragment)),
        isTrue,
        reason: 'Missing preference caller: $fragment',
      );
    }
    for (final row in preferences) {
      final key = row['preference'] as Map;
      expect(key['keys'], isNotEmpty, reason: row['file'].toString());
      expect(key['definitions'], isNotEmpty);
      expect(row['keyExpression'], isNotEmpty);
    }
    final drafts = preferences.where(
      (row) => row['file'].toString().endsWith('draft_provider.dart'),
    );
    for (final row in drafts) {
      expect((row['preference'] as Map)['classification'], 'content');
      expect(row['phases'], [10]);
    }
    final mainDb = (inventory['entries'] as List).cast<Map>().where(
      (row) =>
          (row['classes'] as List).contains('sqlcipher') &&
          !(row['classes'] as List).contains('portable-database'),
    );
    expect(mainDb, isNotEmpty);
    expect(mainDb.every((row) => row['disposition'] == 'retained'), isTrue);
  });
}
