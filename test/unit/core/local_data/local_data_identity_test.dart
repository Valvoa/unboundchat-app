// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/app_directories.dart';

import '../../../helpers/test_data_builders.dart';

final class _TestPathProvider extends PathProviderPlatform {
  _TestPathProvider(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;

  @override
  Future<String?> getTemporaryPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late PathProviderPlatform previousPathProvider;
  late Map<String, String> secureStore;
  late int readFailuresRemaining;
  late int writeFailuresRemaining;
  late int deleteFailuresRemaining;
  late int readCalls;
  late int writeCalls;
  late int deleteCalls;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('local-data-identity-test-');
    previousPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPathProvider(root.path);
    AppDirectories.clearCache();
    SharedPreferences.setMockInitialValues({});
    secureStore = <String, String>{};
    readFailuresRemaining = 0;
    writeFailuresRemaining = 0;
    deleteFailuresRemaining = 0;
    readCalls = 0;
    writeCalls = 0;
    deleteCalls = 0;
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          final arguments =
              (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
          switch (call.method) {
            case 'read':
              readCalls++;
              if (readFailuresRemaining > 0) {
                readFailuresRemaining--;
                throw PlatformException(code: 'transient_read');
              }
              return secureStore[arguments['key'] as String?];
            case 'write':
              writeCalls++;
              if (writeFailuresRemaining > 0) {
                writeFailuresRemaining--;
                throw PlatformException(code: 'transient_write');
              }
              secureStore[arguments['key'] as String] =
                  arguments['value'] as String;
              return null;
            case 'delete':
              deleteCalls++;
              if (deleteFailuresRemaining > 0) {
                deleteFailuresRemaining--;
                throw PlatformException(code: 'transient_delete');
              }
              secureStore.remove(arguments['key'] as String);
              return null;
            default:
              return null;
          }
        });
  });

  tearDown(() async {
    AppDirectories.clearCache();
    PathProviderPlatform.instance = previousPathProvider;
    if (await root.exists()) await root.delete(recursive: true);
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test(
    'Guest preserves the legacy database and attachment locations',
    () async {
      const identity = LocalDataIdentity.guest();

      final database = await AppDatabase.getDatabaseFile(identity: identity);
      final attachments = await AppDirectories.getAttachmentsDirectory(
        identity: identity,
      );

      expect(p.basename(database.path), 'chatapp.sqlite');
      expect(p.basename(attachments.path), 'attachments');
      expect(identity.safeLabel, 'guest');
    },
  );

  test(
    'authenticated filenames are deterministic, isolated, and opaque',
    () async {
      const firstRawId = 'supabase-user-alpha@example.test';
      const secondRawId = 'supabase-user-beta@example.test';
      final first = LocalDataIdentity.authenticated(firstRawId);
      final firstAgain = LocalDataIdentity.authenticated(firstRawId);
      final second = LocalDataIdentity.authenticated(secondRawId);

      final firstFile = await AppDatabase.getDatabaseFile(identity: first);
      final firstAgainFile = await AppDatabase.getDatabaseFile(
        identity: firstAgain,
      );
      final secondFile = await AppDatabase.getDatabaseFile(identity: second);
      final attachments = await AppDirectories.getAttachmentsDirectory(
        identity: first,
      );

      expect(first, firstAgain);
      expect(first.namespace, hasLength(64));
      expect(first.namespace, isNot(second.namespace));
      expect(firstFile.path, firstAgainFile.path);
      expect(firstFile.path, isNot(secondFile.path));
      expect(firstFile.path, isNot(contains(firstRawId)));
      expect(secondFile.path, isNot(contains(secondRawId)));
      expect(attachments.path, contains(first.namespace!));
      expect(attachments.path, isNot(contains(firstRawId)));
      final confirmationKey = localDataSyncConfirmationPreferenceKey(first);
      expect(confirmationKey, contains(first.namespace!));
      expect(confirmationKey, isNot(contains(firstRawId)));
    },
  );

  test(
    'database rows and preferences never cross authenticated accounts',
    () async {
      final first = LocalDataIdentity.authenticated('first-account');
      final second = LocalDataIdentity.authenticated('second-account');
      final firstDatabase = AppDatabase.unencryptedForTesting(identity: first);
      await insertTestConversation(firstDatabase, title: 'First account only');
      await firstDatabase.close();

      final secondDatabase = AppDatabase.unencryptedForTesting(
        identity: second,
      );
      expect(
        await secondDatabase.select(secondDatabase.conversations).get(),
        isEmpty,
      );
      await insertTestConversation(
        secondDatabase,
        title: 'Second account only',
      );
      await secondDatabase.close();

      final reopenedFirst = AppDatabase.unencryptedForTesting(identity: first);
      expect(
        (await reopenedFirst.select(reopenedFirst.conversations).get())
            .single
            .title,
        'First account only',
      );
      await reopenedFirst.close();

      final firstPreferences = await LocalDataPreferences.getInstance(first);
      final secondPreferences = await LocalDataPreferences.getInstance(second);
      await firstPreferences.setString('model_settings_v1', 'first-value');
      expect(secondPreferences.getString('model_settings_v1'), isNull);
      await secondPreferences.setString('model_settings_v1', 'second-value');
      expect(firstPreferences.getString('model_settings_v1'), 'first-value');

      final firstStorage = SecureStorageService(localDataIdentity: first);
      final secondStorage = SecureStorageService(localDataIdentity: second);
      expect(
        firstStorage.physicalKeyForTesting('openrouter_api_key'),
        isNot(secondStorage.physicalKeyForTesting('openrouter_api_key')),
      );
      expect(
        firstStorage.physicalKeyForTesting('openrouter_api_key'),
        isNot(contains('first-account')),
      );
    },
  );
  group('secure active-identity persistence', () {
    test('migrates the legacy plaintext only after secure write', () async {
      const rawUserId = 'legacy-user-id';
      SharedPreferences.setMockInitialValues({
        'local_data_authenticated_user_id_v1': rawUserId,
      });
      final persistence = SecureStorageLocalDataIdentityPersistence(
        retryTransientFailures: false,
      );

      final identity = await persistence.read();

      expect(identity, LocalDataIdentity.authenticated(rawUserId));
      expect(secureStore.values, contains(rawUserId));
      expect(secureStore.keys.single, isNot(contains(rawUserId)));
      final preferences = await SharedPreferences.getInstance();
      expect(
        preferences.getString('local_data_authenticated_user_id_v1'),
        isNull,
      );
    });

    test('failed secure migration preserves legacy plaintext', () async {
      const rawUserId = 'legacy-retry-user';
      SharedPreferences.setMockInitialValues({
        'local_data_authenticated_user_id_v1': rawUserId,
      });
      writeFailuresRemaining = 3;
      final persistence = SecureStorageLocalDataIdentityPersistence(
        retryTransientFailures: true,
        retryDelay: (_) => Duration.zero,
      );

      await expectLater(persistence.read(), throwsA(isA<PlatformException>()));

      final preferences = await SharedPreferences.getInstance();
      expect(
        preferences.getString('local_data_authenticated_user_id_v1'),
        rawUserId,
      );
      expect(secureStore, isEmpty);
      expect(writeCalls, 3);
    });

    test('new writes remove any legacy plaintext value', () async {
      SharedPreferences.setMockInitialValues({
        'local_data_authenticated_user_id_v1': 'stale-legacy-user',
      });
      final persistence = SecureStorageLocalDataIdentityPersistence(
        retryTransientFailures: false,
      );
      final identity = LocalDataIdentity.authenticated('current-user');

      await persistence.write(identity);

      expect(await persistence.read(), identity);
      final preferences = await SharedPreferences.getInstance();
      expect(
        preferences.getString('local_data_authenticated_user_id_v1'),
        isNull,
      );
    });

    test('retries transient secure read, write, and delete failures', () async {
      final persistence = SecureStorageLocalDataIdentityPersistence(
        retryTransientFailures: true,
        retryDelay: (_) => Duration.zero,
      );
      final identity = LocalDataIdentity.authenticated('retry-user');

      writeFailuresRemaining = 2;
      await persistence.write(identity);
      expect(writeCalls, 3);

      readFailuresRemaining = 2;
      expect(await persistence.read(), identity);
      expect(readCalls, 3);

      deleteFailuresRemaining = 2;
      await persistence.write(const LocalDataIdentity.guest());
      expect(deleteCalls, 3);
      expect(secureStore, isEmpty);
    });

    test(
      'exhausted secure reads throw instead of falling back Guest',
      () async {
        readFailuresRemaining = 3;
        final persistence = SecureStorageLocalDataIdentityPersistence(
          retryTransientFailures: true,
          retryDelay: (_) => Duration.zero,
        );

        await expectLater(
          persistence.read(),
          throwsA(isA<PlatformException>()),
        );
        expect(readCalls, 3);
      },
    );
    test(
      'plaintext migration fails before publishing when removal fails',
      () async {
        const rawUserId = 'legacy-removal-retry-user';
        SharedPreferences.setMockInitialValues({
          'local_data_authenticated_user_id_v1': rawUserId,
        });
        final persistence = SecureStorageLocalDataIdentityPersistence(
          retryTransientFailures: false,
          legacyPlaintextRemover: (_, _) async => false,
        );

        await expectLater(persistence.read(), throwsA(isA<StateError>()));

        final preferences = await SharedPreferences.getInstance();
        expect(
          preferences.getString('local_data_authenticated_user_id_v1'),
          rawUserId,
        );
        expect(secureStore.values, contains(rawUserId));
      },
    );
    test(
      'authenticated notifier remains Guest when plaintext removal fails',
      () async {
        const rawUserId = 'restored-session-user';
        SharedPreferences.setMockInitialValues({
          'local_data_authenticated_user_id_v1': rawUserId,
        });
        final persistence = SecureStorageLocalDataIdentityPersistence(
          retryTransientFailures: false,
          legacyPlaintextRemover: (_, _) async => false,
        );
        final container = ProviderContainer(
          overrides: [
            localDataIdentityPersistenceProvider.overrideWithValue(persistence),
          ],
        );
        addTearDown(container.dispose);

        await expectLater(
          container
              .read(localDataIdentityProvider.notifier)
              .initializeFromRestoredSession(rawUserId),
          throwsA(isA<StateError>()),
        );

        expect(
          container.read(localDataIdentityProvider),
          const LocalDataIdentity.guest(),
        );
      },
    );
  });

  group('durable local account erasure intent', () {
    test(
      'survives a process restart and clears only the same identity',
      () async {
        final identity = LocalDataIdentity.authenticated('deleted-account');
        final other = LocalDataIdentity.authenticated('other-account');
        final firstProcess =
            SecureStorageLocalDataAccountErasureIntentPersistence(
              retryTransientFailures: false,
            );

        final intent = await firstProcess.create(identity);

        final restartedProcess =
            SecureStorageLocalDataAccountErasureIntentPersistence(
              retryTransientFailures: false,
            );
        expect(await restartedProcess.read(), intent);
        await expectLater(
          restartedProcess.clear(
            LocalDataAccountErasureIntent(
              identity: other,
              capability: intent.capability,
            ),
          ),
          throwsA(isA<StateError>()),
        );
        expect(await restartedProcess.read(), intent);

        await restartedProcess.clear(intent);
        expect(await restartedProcess.read(), isNull);
      },
    );
  });
}
