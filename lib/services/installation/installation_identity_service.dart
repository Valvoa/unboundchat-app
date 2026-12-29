// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:uuid/uuid.dart';

import '../../core/storage/shared_secure_storage.dart';

/// Android storage policy for the relay-only installation identity.
///
/// The namespace isolates recovery from every other secure value. Its three
/// SharedPreferences files are excluded from Android backup resources.
@visibleForTesting
const hermesInstallationAndroidStorageOptions = AndroidOptions(
  storageNamespace: 'unboundchat_hermes_relay_installation',
  resetOnError: true,
);

/// Non-migrating iOS storage policy for the relay installation identity.
@visibleForTesting
const hermesInstallationIosStorageOptions = IOSOptions(
  accessibility: KeychainAccessibility.first_unlock_this_device,
);

/// Non-migrating macOS storage policy for the relay installation identity.
@visibleForTesting
const hermesInstallationMacOsStorageOptions = MacOsOptions(
  accessibility: KeychainAccessibility.first_unlock_this_device,
);

/// A stable, device-local identity for this app installation.
///
/// [compactMarker] and [canonicalUuid] are the same 128 bits rendered in the
/// compact and canonical UUID forms required by local and relay protocols.
final class InstallationIdentity {
  const InstallationIdentity._({
    required this.canonicalUuid,
    required this.compactMarker,
  });

  final String canonicalUuid;
  final String compactMarker;

  static final RegExp _compactPattern = RegExp(r'^[0-9a-f]{32}$');

  static bool isCompactMarker(String? value) =>
      value != null && _compactPattern.hasMatch(value);

  static InstallationIdentity? fromCompactMarker(String? marker) {
    if (!isCompactMarker(marker)) return null;
    final compact = marker!;
    return InstallationIdentity._(
      canonicalUuid:
          '${compact.substring(0, 8)}-'
          '${compact.substring(8, 12)}-'
          '${compact.substring(12, 16)}-'
          '${compact.substring(16, 20)}-'
          '${compact.substring(20)}',
      compactMarker: compact,
    );
  }
}

/// Minimal persistence seam for deterministic identity tests.
abstract interface class InstallationIdentityStore {
  Future<String?> read(String key);

  Future<bool> write(String key, String value);
}

/// The identity was generated but could not be durably verified.
final class InstallationIdentityPersistenceException implements Exception {
  const InstallationIdentityPersistenceException();

  @override
  String toString() => 'Installation identity could not be persisted';
}

/// Owns the device-global installation identity used by the Hermes relay.
final class InstallationIdentityService {
  InstallationIdentityService({
    InstallationIdentityStore? store,
    String Function()? uuidGenerator,
  }) : _store = store ?? const _SecureInstallationIdentityStore(),
       _uuidGenerator = uuidGenerator ?? const Uuid().v4;

  /// The secure-storage key for the relay-only installation identity.
  ///
  /// It intentionally differs from the legacy backup ownership marker. A
  /// restored backup must not clone the relay device identity.
  static const String storageKey = 'hermes_relay_installation_identity_v1';

  static final InstallationIdentityService shared =
      InstallationIdentityService();

  final InstallationIdentityStore _store;
  final String Function() _uuidGenerator;
  Future<InstallationIdentity>? _creation;

  Future<InstallationIdentity> getOrCreate() async {
    final inProgress = _creation;
    if (inProgress != null) return inProgress;

    final creation = _loadOrCreate();
    _creation = creation;
    try {
      return await creation;
    } finally {
      if (identical(_creation, creation)) _creation = null;
    }
  }

  Future<InstallationIdentity> _loadOrCreate() async {
    final existing = InstallationIdentity.fromCompactMarker(
      await _store.read(storageKey),
    );
    if (existing != null) return existing;

    final generated = _identityFromGeneratedUuid(_uuidGenerator());
    final persisted = await _store.write(storageKey, generated.compactMarker);
    if (!persisted) {
      throw const InstallationIdentityPersistenceException();
    }
    final readBack = await _store.read(storageKey);
    if (readBack != generated.compactMarker) {
      throw const InstallationIdentityPersistenceException();
    }
    return generated;
  }

  static InstallationIdentity _identityFromGeneratedUuid(String value) {
    final compact = value.toLowerCase().replaceAll('-', '');
    final identity = InstallationIdentity.fromCompactMarker(compact);
    if (identity == null || identity.canonicalUuid != value.toLowerCase()) {
      throw StateError(
        'Installation identity generator returned an invalid UUID',
      );
    }
    return identity;
  }
}

final class _SecureInstallationIdentityStore
    implements InstallationIdentityStore {
  const _SecureInstallationIdentityStore({
    FlutterSecureStorage storage = const FlutterSecureStorage(
      aOptions: hermesInstallationAndroidStorageOptions,
      iOptions: hermesInstallationIosStorageOptions,
      mOptions: hermesInstallationMacOsStorageOptions,
      wOptions: WindowsOptions(useBackwardCompatibility: true),
    ),
  }) : _storage = storage;

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) =>
      SharedSecureStorage.serializeWindowsOperation(
        () => _storage.read(key: key),
      );

  @override
  Future<bool> write(String key, String value) async {
    await SharedSecureStorage.serializeWindowsOperation(
      () => _storage.write(key: key, value: value),
    );
    return true;
  }
}
