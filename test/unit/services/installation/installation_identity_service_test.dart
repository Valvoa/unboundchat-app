// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/installation/'
    'installation_identity_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const compact = '550e8400e29b41d4a716446655440000';
  const canonical = '550e8400-e29b-41d4-a716-446655440000';

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });

  test('keeps the existing installation identity stable', () async {
    final store = _MemoryInstallationIdentityStore(compact);
    final service = InstallationIdentityService(
      store: store,
      uuidGenerator: () => throw StateError('must not replace a valid marker'),
    );

    final first = await service.getOrCreate();
    final second = await service.getOrCreate();

    expect(first.compactMarker, compact);
    expect(second.compactMarker, compact);
    expect(store.writeCount, 0);
  });

  test('renders the compact marker as a canonical UUID', () async {
    final identity = await InstallationIdentityService(
      store: _MemoryInstallationIdentityStore(compact),
    ).getOrCreate();

    expect(identity.canonicalUuid, canonical);
    expect(identity.compactMarker, canonical.replaceAll('-', ''));
    expect(
      InstallationIdentityService.storageKey,
      'hermes_relay_installation_identity_v1',
    );
  });

  test('default store does not reuse the legacy backup marker', () async {
    const backupMarker = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    SharedPreferences.setMockInitialValues({
      'backup_installation_marker_v1': backupMarker,
    });
    final service = InstallationIdentityService(uuidGenerator: () => canonical);

    final identity = await service.getOrCreate();

    expect(identity.compactMarker, compact);
    expect(identity.compactMarker, isNot(backupMarker));
    expect(
      await const FlutterSecureStorage().read(
        key: InstallationIdentityService.storageKey,
      ),
      compact,
    );
    final preferences = await SharedPreferences.getInstance();
    expect(
      preferences.getString('backup_installation_marker_v1'),
      backupMarker,
    );
    expect(
      preferences.getString(InstallationIdentityService.storageKey),
      isNull,
    );
  });

  test('platform storage policy does not migrate the relay identity', () {
    expect(
      hermesInstallationAndroidStorageOptions.storageNamespace,
      'unboundchat_hermes_relay_installation',
    );
    expect(
      hermesInstallationAndroidStorageOptions.toMap()['resetOnError'],
      'true',
    );
    expect(
      hermesInstallationIosStorageOptions.accessibility,
      KeychainAccessibility.first_unlock_this_device,
    );
    expect(
      hermesInstallationMacOsStorageOptions.accessibility,
      KeychainAccessibility.first_unlock_this_device,
    );

    final manifest = File(
      'android/app/src/main/AndroidManifest.xml',
    ).readAsStringSync();
    expect(manifest, contains('android:fullBackupContent="@xml/backup_rules"'));
    expect(
      manifest,
      contains('android:dataExtractionRules="@xml/data_extraction_rules"'),
    );

    const excludedFiles = [
      'unboundchat_hermes_relay_installation.xml',
      'FlutterSecureKeyStorage:unboundchat_hermes_relay_installation.xml',
      'FlutterSecureStorageConfiguration:'
          'unboundchat_hermes_relay_installation.xml',
    ];
    final legacyRules = File(
      'android/app/src/main/res/xml/backup_rules.xml',
    ).readAsStringSync();
    final extractionRules = File(
      'android/app/src/main/res/xml/data_extraction_rules.xml',
    ).readAsStringSync();
    expect(extractionRules, contains('<cloud-backup>'));
    expect(extractionRules, contains('<device-transfer>'));
    for (final file in excludedFiles) {
      final exclusion = 'domain="sharedpref" path="$file"';
      expect(exclusion.allMatches(legacyRules), hasLength(1));
      expect(exclusion.allMatches(extractionRules), hasLength(2));
    }
  });

  test(
    'concurrent callers share one generated and persisted identity',
    () async {
      final writeBarrier = Completer<void>();
      final store = _MemoryInstallationIdentityStore(
        null,
        beforeWrite: () => writeBarrier.future,
      );
      var generatedCount = 0;
      final service = InstallationIdentityService(
        store: store,
        uuidGenerator: () {
          generatedCount++;
          return canonical;
        },
      );

      final calls = List.generate(12, (_) => service.getOrCreate());
      await Future<void>.delayed(Duration.zero);
      expect(store.writeCount, 1);
      writeBarrier.complete();

      final identities = await Future.wait(calls);
      expect(identities.map((identity) => identity.canonicalUuid).toSet(), {
        canonical,
      });
      expect(generatedCount, 1);
      expect(store.writeCount, 1);
    },
  );

  test('replaces an invalid stored identity with a compact UUID', () async {
    final store = _MemoryInstallationIdentityStore('not-a-valid-marker');
    final identity = await InstallationIdentityService(
      store: store,
      uuidGenerator: () => canonical,
    ).getOrCreate();

    expect(identity.canonicalUuid, canonical);
    expect(store.value, compact);
    expect(store.writeCount, 1);
  });

  test('does not return an identity when persistence fails', () async {
    final store = _MemoryInstallationIdentityStore(null, writeResult: false);
    final service = InstallationIdentityService(
      store: store,
      uuidGenerator: () => canonical,
    );

    await expectLater(
      service.getOrCreate(),
      throwsA(isA<InstallationIdentityPersistenceException>()),
    );
  });

  test(
    'does not return an identity when the persistence write throws',
    () async {
      final store = _MemoryInstallationIdentityStore(
        null,
        writeError: StateError('write failed'),
      );
      final service = InstallationIdentityService(
        store: store,
        uuidGenerator: () => canonical,
      );

      await expectLater(service.getOrCreate(), throwsA(isA<StateError>()));
    },
  );

  test(
    'does not return an identity when persistence reads back differently',
    () async {
      final store = _MemoryInstallationIdentityStore(
        null,
        readBackOverride: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      );
      final service = InstallationIdentityService(
        store: store,
        uuidGenerator: () => canonical,
      );

      await expectLater(
        service.getOrCreate(),
        throwsA(isA<InstallationIdentityPersistenceException>()),
      );
    },
  );
}

final class _MemoryInstallationIdentityStore
    implements InstallationIdentityStore {
  _MemoryInstallationIdentityStore(
    this.value, {
    this.writeResult = true,
    this.readBackOverride,
    this.beforeWrite,
    this.writeError,
  });

  String? value;
  final bool writeResult;
  final String? readBackOverride;
  final Future<void> Function()? beforeWrite;
  final Object? writeError;
  int writeCount = 0;
  bool _writeAttempted = false;

  @override
  Future<String?> read(String key) async {
    expect(key, InstallationIdentityService.storageKey);
    if (_writeAttempted && readBackOverride != null) return readBackOverride;
    return value;
  }

  @override
  Future<bool> write(String key, String newValue) async {
    expect(key, InstallationIdentityService.storageKey);
    writeCount++;
    _writeAttempted = true;
    await beforeWrite?.call();
    if (writeError case final error?) throw error;
    if (writeResult) value = newValue;
    return writeResult;
  }
}
