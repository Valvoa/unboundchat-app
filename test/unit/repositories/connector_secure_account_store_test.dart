// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_secure_account_store.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_secret_models.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/fake_connector_secure_account_store.dart';

void main() {
  group('SecureStorageConnectorSecureAccountStore', () {
    late InMemorySecureStorageService secureStorage;
    late SecureStorageConnectorSecureAccountStore store;

    setUp(() {
      secureStorage = InMemorySecureStorageService();
      store = SecureStorageConnectorSecureAccountStore(secureStorage);
    });

    test('concurrent account mutations retain every indexed secret', () async {
      final first = _secret(ConnectorSecretKind.session);
      final second = _secret(ConnectorSecretKind.oauthAccessToken);
      // Separate facades share the same storage backend in provider rebuilds.
      final otherStore = SecureStorageConnectorSecureAccountStore(
        secureStorage,
      );
      await Future.wait([
        store.save(first, 'first'),
        otherStore.save(second, 'second'),
      ]);
      await store.deleteAccountSecrets(
        provider: first.account.provider,
        accountUuid: first.account.accountUuid,
      );
      expect(secureStorage.values, isEmpty);
    });

    test('secret publication is indexed before an interrupted write', () async {
      final storage = _InterruptedStorage();
      final ref = _secret(ConnectorSecretKind.session);
      final pending = SecureStorageConnectorSecureAccountStore(
        storage,
      ).save(ref, 'new-value');
      await storage.secretWritten.future;
      // This persisted snapshot is all a fresh process can recover.
      final recoveredStorage = InMemorySecureStorageService();
      recoveredStorage.values.addAll(storage.values);
      storage.resume.complete();
      await pending;
      await SecureStorageConnectorSecureAccountStore(
        recoveredStorage,
      ).deleteAccountSecrets(
        provider: ref.account.provider,
        accountUuid: ref.account.accountUuid,
      );
      expect(recoveredStorage.values, isEmpty);
    });

    test(
      'disconnect waits for publication and keeps other accounts independent',
      () async {
        final storage = _InterruptedStorage();
        final isolatedStore = SecureStorageConnectorSecureAccountStore(storage);
        final ref = _secret(ConnectorSecretKind.session);
        final pending = isolatedStore.save(ref, 'value');
        await storage.secretWritten.future;
        final other = ConnectorSecretRef.forScopes(
          provider: ConnectorProviderType.gmail,
          accountUuid: 'other-account',
          kind: ConnectorSecretKind.session,
        );
        await isolatedStore.save(other, 'other-value');
        final cleanup = isolatedStore.deleteAccountSecrets(
          provider: ref.account.provider,
          accountUuid: ref.account.accountUuid,
        );
        storage.resume.complete();
        await pending;
        await cleanup;
        expect(storage.values[ref.storageKey], isNull);
        expect(await isolatedStore.read(other), 'other-value');
      },
    );

    for (final failRead in [false, true]) {
      test('index failure preserves replacement (read=$failRead)', () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final storage = _FailingIndexStorage();
        final isolatedStore = SecureStorageConnectorSecureAccountStore(storage);
        final ref = _secret(ConnectorSecretKind.session);
        await isolatedStore.save(ref, 'valid-value');
        storage.failRead = failRead;
        storage.failWrite = !failRead;
        await expectLater(
          isolatedStore.save(ref, 'replacement'),
          throwsA(isA<SecureStorageException>()),
        );
        expect(storage.values[ref.storageKey], 'valid-value');
        expect(logs.join(), contains('event=auth.connector_action.failed'));
        expect(
          logs.join(),
          contains('errorCode=secure_storage_failure_unclassified'),
        );
        expect(logs.join(), isNot(contains('valid-value')));
      });
    }

    test('index failure never publishes a new secret', () async {
      final storage = _FailingIndexStorage()..failWrite = true;
      final ref = _secret(ConnectorSecretKind.session);
      await expectLater(
        SecureStorageConnectorSecureAccountStore(storage).save(ref, 'new'),
        throwsA(isA<SecureStorageException>()),
      );
      expect(storage.values[ref.storageKey], isNull);
    });

    test(
      'saves, reads, contains, and deletes account-scoped secrets',
      () async {
        final ref = ConnectorSecretRef.forScopes(
          provider: ConnectorProviderType.gmail,
          accountUuid: 'Account-Local-1',
          kind: ConnectorSecretKind.oauthAccessToken,
          scopeNames: const [
            'https://www.googleapis.com/auth/gmail.readonly',
            'profile',
          ],
        );

        await store.save(ref, 'oauth-token-placeholder');

        expect(await store.read(ref), 'oauth-token-placeholder');
        expect(await store.contains(ref), isTrue);
        expect(secureStorage.values[ref.storageKey], 'oauth-token-placeholder');
        expect(
          ref.storageKey,
          startsWith(
            'uc_connector_secret_v1_gmail_account-local-1_'
            'oauth_access_token_sh_',
          ),
        );
        expect(ref.storageKey, isNot(contains('https')));
        expect(ref.storageKey, isNot(contains('googleapis')));
        expect(ref.storageKey, isNot(contains('gmail.readonly')));
        expect(ref.storageKey, isNot(contains('@')));
        expect(ref.storageKey, isNot(contains('?')));
        expect(ref.pointer, startsWith('secure-storage://connectors/v1/'));

        final indexedKeys =
            jsonDecode(secureStorage.values[ref.account.indexKey]!) as List;
        expect(indexedKeys, [ref.storageKey]);

        await store.delete(ref);

        expect(await store.read(ref), isNull);
        expect(await store.contains(ref), isFalse);
        expect(secureStorage.values.containsKey(ref.account.indexKey), isFalse);
      },
    );

    test(
      'deleteAccountSecrets removes only keys for one connector account',
      () async {
        final gmailToken = ConnectorSecretRef.forScopes(
          provider: ConnectorProviderType.gmail,
          accountUuid: 'account-local-1',
          kind: ConnectorSecretKind.oauthAccessToken,
        );
        final gmailCursor = ConnectorSecretRef.cursorToken(
          provider: ConnectorProviderType.gmail,
          accountUuid: 'account-local-1',
          itemKind: ConnectorItemKind.message,
          cursorKind: 'history',
        );
        final driveToken = ConnectorSecretRef.forScopes(
          provider: ConnectorProviderType.googleDrive,
          accountUuid: 'account-local-2',
          kind: ConnectorSecretKind.oauthAccessToken,
        );

        await store.save(gmailToken, 'gmail-token-placeholder');
        await store.save(gmailCursor, 'gmail-cursor-placeholder');
        await store.save(driveToken, 'drive-token-placeholder');

        final deleted = await store.deleteAccountSecrets(
          provider: ConnectorProviderType.gmail,
          accountUuid: 'account-local-1',
        );

        expect(deleted, 2);
        expect(await store.contains(gmailToken), isFalse);
        expect(await store.contains(gmailCursor), isFalse);
        expect(await store.contains(driveToken), isTrue);
        expect(
          secureStorage.values.containsKey(gmailToken.account.indexKey),
          isFalse,
        );
        expect(
          secureStorage.values.containsKey(driveToken.account.indexKey),
          isTrue,
        );
      },
    );

    test('deleteAccountSecrets propagates secure delete failures', () async {
      final ref = ConnectorSecretRef.forScopes(
        provider: ConnectorProviderType.gmail,
        accountUuid: 'account-local-1',
        kind: ConnectorSecretKind.session,
      );
      await store.save(ref, 'session-placeholder');
      secureStorage.failDeleteKeys.add(ref.storageKey);

      await expectLater(
        store.deleteAccountSecrets(
          provider: ConnectorProviderType.gmail,
          accountUuid: 'account-local-1',
        ),
        throwsA(isA<SecureStorageException>()),
      );

      expect(secureStorage.values[ref.storageKey], 'session-placeholder');
      expect(secureStorage.values.containsKey(ref.account.indexKey), isTrue);
    });

    test('rejects unsafe key dimensions before key creation', () {
      expect(
        () => ConnectorSecretRef.forScopes(
          provider: ConnectorProviderType.unknown,
          accountUuid: 'account-local-1',
          kind: ConnectorSecretKind.session,
        ),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => ConnectorSecretRef.forScopes(
          provider: ConnectorProviderType.gmail,
          accountUuid: 'person@example.com',
          kind: ConnectorSecretKind.session,
        ),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => ConnectorSecretRef.forScopes(
          provider: ConnectorProviderType.gmail,
          accountUuid: 'account-local-1',
          kind: ConnectorSecretKind.session,
          scopeNames: const ['https://example.com/scope?token=value'],
        ),
        throwsA(isA<ArgumentError>()),
      );
    });
  });
}

ConnectorSecretRef _secret(ConnectorSecretKind kind) =>
    ConnectorSecretRef.forScopes(
      provider: ConnectorProviderType.gmail,
      accountUuid: 'account-local-1',
      kind: kind,
    );

class _InterruptedStorage extends InMemorySecureStorageService {
  final secretWritten = Completer<void>();
  final resume = Completer<void>();

  @override
  Future<void> write(String key, String value) async {
    await super.write(key, value);
    if (key == _secret(ConnectorSecretKind.session).storageKey) {
      secretWritten.complete();
      await resume.future;
    }
  }
}

class _FailingIndexStorage extends InMemorySecureStorageService {
  bool failRead = false;
  bool failWrite = false;

  @override
  Future<String?> read(String key) async {
    if (failRead &&
        key == _secret(ConnectorSecretKind.session).account.indexKey) {
      throw SecureStorageException('forced index read failure');
    }
    return super.read(key);
  }

  @override
  Future<void> write(String key, String value) async {
    if (failWrite &&
        key == _secret(ConnectorSecretKind.session).account.indexKey) {
      throw SecureStorageException('forced index write failure');
    }
    return super.write(key, value);
  }
}
