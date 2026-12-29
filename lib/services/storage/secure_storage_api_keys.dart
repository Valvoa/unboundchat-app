// SPDX-License-Identifier: MIT
part of 'secure_storage_service.dart';

// Locks are keyed by local partition, including across service instances.
// The queue tail never carries operation errors to the next caller.
final _apiKeyBoundaries = <String?, _ApiKeyBoundary>{};

class _ApiKeyBoundary {
  Future<void>? _tail;

  Future<T> run<T>(Future<T> Function() action) async {
    final previous = _tail;
    final released = Completer<void>();
    _tail = released.future;
    if (previous != null) await previous;
    try {
      return await action();
    } finally {
      released.complete();
      // Do not retain an idle future (or the zone that created it).
      if (identical(_tail, released.future)) _tail = null;
    }
  }
}

extension _ApiKeyStorage on SecureStorageService {
  _ApiKeyBoundary get _keyBoundary => _apiKeyBoundaries.putIfAbsent(
    localDataIdentity.namespace,
    _ApiKeyBoundary.new,
  );

  // Sanitize before the platform retry helper can report a plugin error.
  Future<T> _keyOperation<T>(Future<T> Function() operation) =>
      SecureStorageService._withRetry(() async {
        try {
          return await operation();
        } catch (error) {
          throw SecureStorageException('API-key storage access failed');
        }
      });

  Future<String?> _keyRead(String key) => _cache.read(
    _physicalKey(key),
    () => _keyOperation(
      () => SecureStorageService._storage.read(key: _physicalKey(key)),
    ),
  );

  Future<void> _keyWrite(String key, String value) => _cache.mutate(
    _physicalKey(key),
    () => _keyOperation(
      () => SecureStorageService._storage.write(
        key: _physicalKey(key),
        value: value,
      ),
    ),
  );

  Future<void> _keyDelete(String key) => _cache.mutate(
    _physicalKey(key),
    () => _keyOperation(
      () => SecureStorageService._storage.delete(key: _physicalKey(key)),
    ),
  );

  // The rollback record is encrypted by the same platform store as the keys.
  // Its presence means no reader may trust the individual slots yet.
  static const _importJournal = 'api_keys_import_rollback_v1';

  Future<T> _withApiKeys<T>(Future<T> Function() action) =>
      _keyBoundary.run(() async {
        try {
          await _recoverKeyImport();
        } catch (error) {
          // Plugin errors may contain credentials. Do not retain their text.
          throw SecureStorageException('API-key storage recovery failed');
        }
        return await action();
      });

  Future<void> _clearKeyImportJournal() async {
    await _keyDelete(_importJournal);
    if (await _keyRead(_importJournal) != null) {
      throw SecureStorageException('API-key import commit was not durable');
    }
  }

  Future<void> _restoreKeySnapshot(Map<String, String?> snapshot) async {
    for (final entry in snapshot.entries) {
      if (entry.value == null) {
        await _keyDelete(entry.key);
      } else {
        await _keyWrite(entry.key, entry.value!);
      }
    }
  }

  Future<void> _recoverKeyImport() async {
    final raw = await _keyRead(_importJournal);
    if (raw == null) return;
    final decoded = jsonDecode(raw);
    final names = {for (final p in ApiProvider.values) _keysGetKeyName(p)};
    if (decoded is! Map<String, dynamic> ||
        decoded['version'] != 1 ||
        decoded['keys'] is! Map<String, dynamic>) {
      throw SecureStorageException('Invalid API-key import journal');
    }
    final keys = decoded['keys'] as Map<String, dynamic>;
    if (!setEquals(keys.keys.toSet(), names) ||
        keys.values.any((value) => value != null && value is! String)) {
      throw SecureStorageException('Invalid API-key import journal');
    }
    await _restoreKeySnapshot(keys.cast<String, String?>());
    await _clearKeyImportJournal();
  }

  /// Save an API key for a specific provider
  Future<void> _keysSaveApiKey(ApiProvider provider, String key) async {
    final normalized = normalizeProviderApiKey(
      key,
      provider: provider.name,
      invalidKey: () => SecureStorageException('Invalid API key'),
    );
    try {
      await _withApiKeys(
        () => _keyWrite(_keysGetKeyName(provider), normalized),
      );

      // A persisted key is usable even when telemetry is unavailable.
      _engagement?.recordApiKeyAddedDetached(provider.name);
    } catch (e) {
      throw SecureStorageException('Failed to save API key', cause: e);
    }
  }

  /// Get an API key for a specific provider
  Future<String?> _keysGetApiKey(ApiProvider provider) async {
    try {
      return await _keyRead(_keysGetKeyName(provider));
    } catch (e) {
      throw SecureStorageException('Failed to read API key', cause: e);
    }
  }

  /// Delete an API key for a specific provider
  Future<void> _keysDeleteApiKey(ApiProvider provider) async {
    try {
      await _keyDelete(_keysGetKeyName(provider));
    } catch (e) {
      throw SecureStorageException('Failed to delete API key', cause: e);
    }
  }

  /// Check if an API key exists for a specific provider
  Future<bool> _keysHasApiKey(ApiProvider provider) async {
    try {
      final key = await _keyRead(_keysGetKeyName(provider));
      // Presence is distinct from validity: an invalid configured credential
      // must never authorize a silent switch to the free tier.
      return key != null;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.storageSecureStorageKeyCheckDegraded,
        fields: {'keyClass': LogValue.token('api')},
      );
      throw ApiKeyConfigurationReadException(cause: e);
    }
  }

  /// Get all configured providers
  Future<List<ApiProvider>> _keysGetConfiguredProviders() async {
    final configured = <ApiProvider>[];
    for (final provider in ApiProvider.values) {
      if (await _keysHasApiKey(provider)) {
        configured.add(provider);
      }
    }
    return configured;
  }

  /// Delete all stored API keys
  Future<void> _keysDeleteAllApiKeys() async {
    try {
      for (final provider in ApiProvider.values) {
        await _keyDelete(_keysGetKeyName(provider));
      }
    } catch (e) {
      throw SecureStorageException('Failed to delete all API keys', cause: e);
    }
  }

  /// Export all API keys as a map for backup
  ///
  /// Returns a map of key names to their values (only non-null keys)
  Future<Map<String, String>> _keysExportAllApiKeys() async {
    final keys = <String, String>{};
    try {
      for (final provider in ApiProvider.values) {
        final keyName = _keysGetKeyName(provider);
        final value = await _keyRead(keyName);
        if (value != null && value.isNotEmpty) {
          keys[keyName] = value;
        }
      }
      return keys;
    } catch (e) {
      throw SecureStorageException('Failed to export API keys', cause: e);
    }
  }

  /// Rejects archive-controlled names outside the provider API-key namespace.
  void _keysValidateApiKeyImport(Map<String, String> keys) {
    final allowedKeys = {
      for (final provider in ApiProvider.values) _keysGetKeyName(provider),
    };
    if (keys.entries.any(
      (entry) => !allowedKeys.contains(entry.key) || entry.value.length > 16384,
    )) {
      throw SecureStorageException(
        'Backup contains an unsupported API key entry',
      );
    }
    for (final provider in ApiProvider.values) {
      final value = keys[_keysGetKeyName(provider)];
      if (value != null && normalizeApiKeyInput(value).isEmpty) {
        normalizeProviderApiKey(
          value,
          provider: provider.name,
          invalidKey: () => SecureStorageException(
            'Backup contains an unsupported API key entry',
          ),
        );
      }
    }
  }

  /// Import API keys from a backup map
  ///
  /// [keys] - Map of key names to their values
  /// [clearExisting] - If true, clears all existing keys before import
  Future<void> _keysImportAllApiKeys(
    Map<String, String> keys, {
    bool clearExisting = true,
  }) async {
    _keysValidateApiKeyImport(keys);

    final allowedKeyNames = [
      for (final provider in ApiProvider.values) _keysGetKeyName(provider),
    ];
    final snapshot = <String, String?>{};
    try {
      for (final keyName in allowedKeyNames) {
        snapshot[keyName] = await _keyRead(keyName);
      }
    } catch (e) {
      throw SecureStorageException(
        'Failed to snapshot API keys before import',
        cause: e,
      );
    }

    // Publish the rollback snapshot before touching any individual key.
    // Removing it is the commit point; recovery always restores the whole old
    // set, including absent keys, before allowing a later user edit.
    final journal = jsonEncode({'version': 1, 'keys': snapshot});
    await _keyWrite(_importJournal, journal);
    if (await _keyRead(_importJournal) != journal) {
      throw SecureStorageException('API-key import journal was not durable');
    }
    try {
      if (clearExisting) {
        for (final keyName in allowedKeyNames) {
          await _keyDelete(keyName);
        }
      }

      for (final entry in keys.entries) {
        await _keyWrite(entry.key, normalizeApiKeyInput(entry.value));
      }
      await _clearKeyImportJournal();
    } catch (originalFailure) {
      try {
        // A failed delete acknowledgement may already have removed the
        // journal. Republish it before rollback starts touching key slots.
        await _keyWrite(_importJournal, journal);
        if (await _keyRead(_importJournal) != journal) {
          throw SecureStorageException('API-key rollback was not durable');
        }
        await _restoreKeySnapshot(snapshot);
        await _clearKeyImportJournal();
      } catch (rollbackFailure) {
        throw SecureStorageException(
          'Failed to import API keys and restore the previous API keys',
          cause: rollbackFailure,
        );
      }

      throw SecureStorageException(
        'Failed to import API keys',
        cause: originalFailure,
      );
    }
  }

  String _keysGetKeyName(ApiProvider provider) {
    switch (provider) {
      case ApiProvider.openRouter:
        return SecureStorageService._openRouterKeyKey;
      case ApiProvider.openAi:
        return SecureStorageService._openAiKeyKey;
      case ApiProvider.google:
        return SecureStorageService._googleKeyKey;
    }
  }
}
