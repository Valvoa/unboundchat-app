// SPDX-License-Identifier: MIT
import '../../../services/storage/secure_storage_service.dart';
import '../domain/byoc_setup.dart';

/// Device-local account keys use the existing OS-backed secure storage.
/// They are separate from model API keys and are never exported by that API.
class SecureByocTokenStore implements ByocTokenStore {
  const SecureByocTokenStore(this.storage);
  final SecureStorageService storage;

  String _key(CloudChoice provider) => switch (provider) {
    CloudChoice.hetzner => 'byoc_hetzner_token',
    CloudChoice.digitalOcean => 'byoc_digital_ocean_token',
  };

  @override
  Future<String?> read(CloudChoice provider) => storage.read(_key(provider));
  @override
  Future<void> save(CloudChoice provider, String token) =>
      storage.write(_key(provider), token);
  @override
  Future<void> delete(CloudChoice provider) => storage.delete(_key(provider));
}
