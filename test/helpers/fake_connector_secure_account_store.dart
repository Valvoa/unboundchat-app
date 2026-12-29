// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/connectors/data/repositories/connector_secure_account_store.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_secret_models.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

class FakeConnectorSecureAccountStore implements ConnectorSecureAccountStore {
  final values = <String, String>{};
  final savedRefs = <ConnectorSecretRef>[];
  final deletedRefs = <ConnectorSecretRef>[];
  final deletedAccounts = <ConnectorSecretAccountRef>[];

  ConnectorSecretAccountRef? failDeleteAccount;

  @override
  Future<void> save(ConnectorSecretRef ref, String value) async {
    values[ref.storageKey] = value;
    savedRefs.add(ref);
  }

  @override
  Future<String?> read(ConnectorSecretRef ref) async {
    return values[ref.storageKey];
  }

  @override
  Future<bool> contains(ConnectorSecretRef ref) async {
    return values.containsKey(ref.storageKey);
  }

  @override
  Future<void> delete(ConnectorSecretRef ref) async {
    values.remove(ref.storageKey);
    deletedRefs.add(ref);
  }

  @override
  Future<int> deleteAccountSecrets({
    required ConnectorProviderType provider,
    required String accountUuid,
  }) async {
    final account = ConnectorSecretAccountRef(
      provider: provider,
      accountUuid: accountUuid,
    );
    deletedAccounts.add(account);
    final failing = failDeleteAccount;
    if (failing != null &&
        failing.provider == account.provider &&
        failing.accountUuid == account.accountUuid) {
      throw StateError('forced connector secret cleanup failure');
    }

    final keys = values.keys
        .where(account.containsStorageKey)
        .toList(growable: false);
    for (final key in keys) {
      values.remove(key);
    }
    return keys.length;
  }
}

class InMemorySecureStorageService extends SecureStorageService {
  final values = <String, String>{};
  final failDeleteKeys = <String>{};

  @override
  Future<String?> read(String key) async {
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    if (failDeleteKeys.contains(key)) {
      throw SecureStorageException('forced delete failure');
    }
    values.remove(key);
  }

  @override
  Future<bool> containsKey(String key) async {
    return values.containsKey(key);
  }
}
