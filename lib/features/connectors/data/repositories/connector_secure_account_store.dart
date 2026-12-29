// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/storage/secure_storage_provider.dart';
import '../../../../services/storage/secure_storage_service.dart';
import '../../domain/models/connector_models.dart';
import '../../domain/models/connector_secret_models.dart';

final connectorSecureAccountStoreProvider =
    Provider<ConnectorSecureAccountStore>((ref) {
      return SecureStorageConnectorSecureAccountStore(
        ref.watch(secureStorageProvider),
      );
    });

/// Defines secure persistence operations for connector account secrets.
abstract class ConnectorSecureAccountStore {
  Future<void> save(ConnectorSecretRef ref, String value);

  Future<String?> read(ConnectorSecretRef ref);

  Future<bool> contains(ConnectorSecretRef ref);

  Future<void> delete(ConnectorSecretRef ref);

  Future<int> deleteAccountSecrets({
    required ConnectorProviderType provider,
    required String accountUuid,
  });
}

/// Stores connector secrets in platform secure storage with per-account indexes.
class SecureStorageConnectorSecureAccountStore
    implements ConnectorSecureAccountStore {
  SecureStorageConnectorSecureAccountStore(this._secureStorage);

  final SecureStorageService _secureStorage;

  // Shared across facades so a provider rebuild cannot race an older writer.
  static final _accountMutations = <String, Completer<void>>{};

  Future<T> _mutate<T>(
    ConnectorSecretAccountRef account,
    Future<T> Function() action,
  ) async {
    final previous = _accountMutations[account.indexKey];
    final completed = Completer<void>();
    _accountMutations[account.indexKey] = completed;
    if (previous != null) await previous.future;
    try {
      return await action();
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.authConnectorActionFailed,
        fields: {
          'phase': LogValue.token('secure_account_mutation'),
          'provider': LogValue.name(account.provider),
          'errorCode': LogValue.errorCode(
            AppErrorCode.secureStorageFailureUnclassified,
          ),
        },
        error: error,
      );
      rethrow;
    } finally {
      completed.complete();
      if (identical(_accountMutations[account.indexKey], completed)) {
        _accountMutations.remove(account.indexKey);
      }
    }
  }

  @override
  Future<void> save(ConnectorSecretRef ref, String value) async {
    if (value.isEmpty) {
      throw ArgumentError('connector secret value is required');
    }
    await _mutate(ref.account, () async {
      final keys = await _readIndex(ref.account);
      keys.add(ref.storageKey);
      // Publish deletion intent first. A crash may leave a harmless missing
      // value in the index, but can never leave an undiscoverable secret.
      // Index failures also leave any previously valid value untouched.
      await _writeIndex(ref.account, keys);
      await _secureStorage.write(ref.storageKey, value);
    });
  }

  @override
  Future<String?> read(ConnectorSecretRef ref) {
    return _secureStorage.read(ref.storageKey);
  }

  @override
  Future<bool> contains(ConnectorSecretRef ref) {
    return _secureStorage.containsKey(ref.storageKey);
  }

  @override
  Future<void> delete(ConnectorSecretRef ref) async {
    await _mutate(ref.account, () async {
      await _secureStorage.delete(ref.storageKey);
      final keys = await _readIndex(ref.account);
      keys.remove(ref.storageKey);
      await _writeIndex(ref.account, keys);
    });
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
    return _mutate(account, () async {
      final keys = await _readIndex(account);
      for (final key in keys) {
        if (!account.containsStorageKey(key)) {
          throw StateError('Connector secret index contains an unsafe key');
        }
      }
      for (final key in keys) {
        await _secureStorage.delete(key);
      }
      await _secureStorage.delete(account.indexKey);
      return keys.length;
    });
  }

  Future<Set<String>> _readIndex(ConnectorSecretAccountRef account) async {
    final encoded = await _secureStorage.read(account.indexKey);
    if (encoded == null || encoded.isEmpty) {
      return <String>{};
    }

    Object? decoded;
    try {
      decoded = jsonDecode(encoded);
    } on FormatException catch (e) {
      throw SecureStorageException(
        'Failed to read connector secret index: ${e.message}',
      );
    }

    if (decoded is! List) {
      throw SecureStorageException('Connector secret index is malformed');
    }

    final keys = <String>{};
    for (final item in decoded) {
      if (item is! String || !account.containsStorageKey(item)) {
        throw SecureStorageException('Connector secret index is malformed');
      }
      keys.add(item);
    }
    return keys;
  }

  Future<void> _writeIndex(
    ConnectorSecretAccountRef account,
    Set<String> keys,
  ) {
    if (keys.isEmpty) {
      return _secureStorage.delete(account.indexKey);
    }
    final sorted = keys.toList()..sort();
    return _secureStorage.write(account.indexKey, jsonEncode(sorted));
  }
}
